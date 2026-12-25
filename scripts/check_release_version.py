#!/usr/bin/env python3
"""Check that the declared release version, changelog, and SBOM agree.

`build.zig.zon`'s `.version` is the single source of truth, but three other
places restate it, and each restatement has drifted in the past:

  CHANGELOG.md   a `## [<version>] - <date>` section for a released version,
                 an empty `## [Unreleased]` above it, and one compare link
                 per released version (plus Unreleased) at the foot
  SBOM.cdx.json  `metadata.component.version` and its `bom-ref`
  tests/test_utils.h  the fallback `TEST_VERSION` for a compile that did not
                 go through build.zig (build.zig injects the real one)

A release tagged from a tree where those disagree publishes notes for the
wrong version, or an SBOM naming a version the package does not claim. The
release workflow already refuses a tag that disagrees with `.version` or has
no changelog section; this gate runs in `make lint`, before the tag, so the
mismatch is caught on the commit that introduces it.

Reported per problem:

  MISSING    a version this tree declares has no changelog section, a footer
             compare link is absent, or the SBOM names no version
  EMPTY      an `## [Unreleased]` section carries entries above a released
             section, or a released section carries none
  CONFLICT   the SBOM version differs from `.version`, a changelog section
             is undated, appears twice, or is out of descending order, or a
             footer compare link points past the next release
  STALE      `.version` still names the last tagged release while
             `## [Unreleased]` is non-empty: bump `.version`, move the notes
             under `## [<version>]`, and regenerate the SBOM in one commit;
             or `.version`'s section was cut (the commit that introduced its
             heading) and a consumer-facing change landed after it with no
             later CHANGELOG.md entry: the section is frozen, so the change
             belongs under `## [Unreleased]` of the next version; or a
             consumer-facing change landed after the previous section's cut
             and before `.version`'s cut, with no CHANGELOG.md commit at or
             after it before that cut: folding it into `.version`'s section
             in the cut commit itself would hide it from the post-cut check,
             so the change belongs under `## [Unreleased]` first and is cut
             with the bump

The Unreleased-vs-tagged check needs `git`: the last `v*` tag reachable from
HEAD names the shipped version. Where git reads history and finds no such
tag, only the static checks run, and the script says so. Where git itself
cannot be read (no git, a failed or timed-out `describe`), the check fails
closed like the post-cut check: unread history is not "no tag", and passing
on it would let a stale `.version` merge green on a shallow or broken
checkout. The post-cut check finds the commit that introduced
`## [<version>]` and requires a CHANGELOG.md commit at or after the newest
consumer-facing (driver API/header/bindings) commit past that cut, so a
section cannot be frozen and then quietly outrun by the code it claims to
describe. It also checks the range before that cut (after the previous
section's cut): a range whose cut commit is itself the newest CHANGELOG.md
commit passes the past-cut check by construction, so a consumer-facing
commit just before the cut, with no notes commit between it and the cut,
would ship under `.version` unrecorded. A section that exists only in the
working tree (not yet committed) has no cut commit and the past-cut check
passes it by construction; the before-cut check still runs against the
previous section's cut, so uncommitted consumer-facing work past that cut
needs its notes in the working tree's CHANGELOG.md.
"""

import json
import re
import shutil
import subprocess
import sys

from gate_common import ROOT, deterministic_env, gate_parser, main_guard, rel_display

PROG = "check_release_version.py"


ZON = ROOT / "build.zig.zon"
CHANGELOG = ROOT / "CHANGELOG.md"
SBOM = ROOT / "SBOM.cdx.json"
TEST_UTILS = ROOT / "tests" / "test_utils.h"

ZON_VERSION_RE = re.compile(r'^\s*\.version\s*=\s*"([^"]*)"', re.MULTILINE)
SECTION_RE = re.compile(r"^## \[([^\]]+)\](?: - (\d{4}-\d{2}-\d{2}))?\s*$", re.MULTILINE)
LINK_RE = re.compile(r"^\[([^\]]+)\]:\s*(\S+)\s*$", re.MULTILINE)
VERSION_RE = re.compile(r"^(\d+)\.(\d+)\.(\d+)$")
TEST_VERSION_FALLBACK_RE = re.compile(r'^#define TEST_VERSION "([^"]*)"', re.MULTILINE)

# Paths a release consumer observes: the exported driver surface, the header
# games compile against, the C bindings, and the build script deciding what a
# plain `zig build` installs. A change here after its release section was cut
# must be in the changelog, never folded in silently.
CONSUMER_PATHS = (
    "build.zig",
    "src/api",
    "src/bindings",
    "src/engine",
    "src/mss.h",
    "src/rib",
    "src/root.zig",
    # Since 0.10.16 `openmiles.speaker` (src/utils/speaker.zig) and its leaf
    # limits (src/utils/limits.zig) are consumer-facing Zig API. All of
    # src/utils/ is covered so a future move there cannot silently reopen
    # the hole.
    "src/utils",
)


def parse_version(text: str) -> tuple[int, int, int] | None:
    """Parse `<major>.<minor>.<patch>`, or None when `text` is not one."""
    match = VERSION_RE.match(text)
    if not match:
        return None
    return (int(match.group(1)), int(match.group(2)), int(match.group(3)))


def declared_version() -> str:
    """Return the `.version` build.zig.zon declares.

    Raises:
        ValueError: build.zig.zon declares no `.version`.

    """
    match = ZON_VERSION_RE.search(ZON.read_text(encoding="utf-8"))
    if not match:
        msg = f"no .version in {rel_display(ZON)}"
        raise ValueError(msg)
    return match.group(1)


def sections(text: str) -> list[tuple[str, str | None, str]]:
    """Changelog sections as (name, date, body), in file order."""
    matches = list(SECTION_RE.finditer(text))
    out = []
    for i, match in enumerate(matches):
        end = matches[i + 1].start() if i + 1 < len(matches) else len(text)
        body = text[match.end() : end]
        if i + 1 == len(matches):
            body = LINK_RE.sub("", body)
        out.append((match.group(1), match.group(2), body))
    return out


def body_has_entries(body: str) -> bool:
    """Return True when a section body carries an entry line."""
    return any(line.strip() and not line.strip().startswith("<!--") for line in body.splitlines())


def last_tagged_version() -> tuple[str | None, bool]:
    """(tagged version, history_read).

    ``history_read`` is False when git could not be read (absent, exec
    failure, timeout). A `describe` finding no tag returns ``(None, True)``:
    static checks may pass on readable untagged history, not on unreadable.
    """
    git = shutil.which("git")
    if git is None:
        return None, False
    try:
        # S603: fixed argv, no shell, `git` resolved on PATH above; no file
        # content reaches argv.
        out = subprocess.run(  # ruff: ignore[subprocess-without-shell-equals-true]
            [git, "describe", "--tags", "--abbrev=0", "--match=v*"],
            cwd=ROOT,
            env=deterministic_env(),
            capture_output=True,
            # UTF-8 whatever the console code page; a legacy Windows code
            # page would otherwise decode with cp1252.
            encoding="utf-8",
            errors="replace",
            check=False,
            timeout=30,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        # A timeout or exec failure is not "no tag" (that would pass a stale
        # .version); report unread history so the caller fails closed.
        print(
            f"note: git describe failed ({exc}); tagged-version history unread",
            file=sys.stderr,
        )
        return None, False
    if out.returncode != 0:
        return None, True
    tag = out.stdout.strip()
    return (tag[1:] if tag.startswith("v") else None), True


def date_order_problem(released: list[tuple[str, str | None]]) -> list[str]:
    """Report a release date newer than the section above it."""
    # Sections are newest-first, so dates must not increase down the file. An
    # older release dated after a newer one (local timezone on one entry, UTC
    # on the next) misleads consumers dating an upgrade or regression window;
    # no other check reads the dates.
    dates = [date for _, date in released if date]
    if dates == sorted(dates, reverse=True):
        return []
    return [
        (
            "CONFLICT   CHANGELOG.md release dates are not non-increasing in "
            "descending version order; date every section in the same timezone "
            "convention (the tagged commit's UTC date)"
        )
    ]


def section_problems(secs: list[tuple[str, str | None, str]], version: str) -> list[str]:
    """Report every way the changelog sections disagree with `.version`."""
    problems = []
    names = [name for name, _, _ in secs]
    bodies = {name: body for name, _, body in secs}
    if names.count("Unreleased") != 1 or (names and names[0] != "Unreleased"):
        problems.append(
            "CONFLICT   CHANGELOG.md must open with exactly one ## [Unreleased] section"
        )
    released = [(name, date) for name, date, _ in secs if name != "Unreleased"]
    for name, date in released:
        if parse_version(name) is None:
            problems.append(f"CONFLICT   CHANGELOG.md section [{name}] is not a version")
        if not date:
            problems.append(
                f"CONFLICT   CHANGELOG.md section [{name}] carries no '- YYYY-MM-DD' date"
            )
        if not body_has_entries(bodies[name]):
            problems.append(f"EMPTY      CHANGELOG.md section [{name}] has no entries")
    if len({name for name, _ in released}) != len(released):
        problems.append("CONFLICT   CHANGELOG.md repeats a released-version section")
    keys = [parse_version(name) for name, _ in released]
    if all(key is not None for key in keys) and keys != sorted(keys, reverse=True):
        problems.append(
            "CONFLICT   CHANGELOG.md released sections are not in descending version order"
        )
    problems += date_order_problem(released)
    unreleased_filled = "Unreleased" in bodies and body_has_entries(bodies["Unreleased"])
    if version not in names:
        problems.append(
            f"MISSING    CHANGELOG.md has no ## [{version}] section for build.zig.zon "
            ".version; move the Unreleased notes under it before tagging"
        )
    elif unreleased_filled:
        problems.append(
            f"EMPTY      ## [Unreleased] carries entries while ## [{version}] already "
            "exists; move them under the released heading or bump .version"
        )
    return problems


def link_problems(text: str, secs: list[tuple[str, str | None, str]]) -> list[str]:
    """Report every footer compare link missing or pointing past its release."""
    problems = []
    released = [name for name, _, _ in secs if name != "Unreleased"]
    foot = text[text.rfind("\n## [") :]
    links = dict(LINK_RE.findall(foot))
    expected = {"Unreleased", *released}
    problems.extend(
        f"MISSING    CHANGELOG.md foot has no [{name}] compare link"
        for name in sorted(expected - set(links))
    )
    problems.extend(
        f"CONFLICT   CHANGELOG.md foot links [{name}], which has no section above it"
        for name in sorted(set(links) - expected)
    )
    if released and "Unreleased" in links:
        want = f"/compare/v{released[0]}...HEAD"
        if want not in links["Unreleased"]:
            problems.append(
                f"CONFLICT   [Unreleased] link {links['Unreleased']!r} does not contain "
                f"{want!r}; it must diff HEAD from the newest release"
            )
    for i, name in enumerate(released):
        if name not in links:
            continue
        want = (
            f"/compare/v{released[i + 1]}...v{name}"
            if i + 1 < len(released)
            else f"/releases/tag/v{name}"
        )
        if want not in links[name]:
            problems.append(f"CONFLICT   [{name}] link {links[name]!r} does not contain {want!r}")
    return problems


def sbom_problems(version: str) -> list[str]:
    """Report every way SBOM.cdx.json disagrees with `.version`."""
    try:
        sbom = json.loads(SBOM.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        return [f"MISSING    {rel_display(SBOM)} unreadable: {exc}"]
    problems = []
    component = sbom.get("metadata", {}).get("component", {})
    sbom_version = component.get("version")
    bom_ref = component.get("bom-ref", "")
    if not sbom_version:
        problems.append(f"MISSING    {rel_display(SBOM)} metadata.component.version is absent")
    elif sbom_version != version:
        problems.append(
            f"CONFLICT   {rel_display(SBOM)} names {sbom_version}, "
            f"build.zig.zon names {version}; run scripts/gen_sbom.py"
        )
    if bom_ref and version not in bom_ref:
        problems.append(
            f"CONFLICT   {rel_display(SBOM)} bom-ref {bom_ref!r} does not name "
            f"{version}; run scripts/gen_sbom.py"
        )
    return problems


def test_version_problems(version: str) -> list[str]:
    """Report every way TEST_VERSION disagrees with `.version`."""
    try:
        text = TEST_UTILS.read_text(encoding="utf-8")
    except OSError as exc:
        return [f"MISSING    {rel_display(TEST_UTILS)} unreadable: {exc}"]
    match = TEST_VERSION_FALLBACK_RE.search(text)
    if match is None:
        return [f"MISSING    {rel_display(TEST_UTILS)} fallback TEST_VERSION is absent"]
    fallback = match.group(1)
    if fallback != version:
        return [
            (
                f"CONFLICT   {rel_display(TEST_UTILS)} fallback TEST_VERSION names "
                f"{fallback}, build.zig.zon names {version}; bump the fallback with .version"
            )
        ]
    return []


def _git(*args: str) -> str | None:
    git = shutil.which("git")
    if git is None:
        return None
    try:
        # S603: fixed argv, no shell; nothing from file content reaches it.
        out = subprocess.run(  # ruff: ignore[subprocess-without-shell-equals-true]
            [git, *args],
            cwd=ROOT,
            env=deterministic_env(),
            capture_output=True,
            encoding="utf-8",
            errors="replace",
            check=False,
            timeout=30,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        # As in the tag probe: a failed read is not "no commits past the cut";
        # post_cut_problems fails closed on None.
        print(f"note: git {' '.join(args[:1])} failed ({exc}); history unread", file=sys.stderr)
        return None
    return out.stdout.strip() if out.returncode == 0 else None


def _is_ancestor(ancestor: str, descendant: str) -> bool | None:
    """True/False from merge-base, or None when git could not answer.

    None is not False: an exec failure or timeout leaves the notes
    coverage unread, so callers fail closed with a MISSING line instead
    of reporting a false STALE (or, in the post-cut path, passing on a
    consumer commit whose notes commit never got checked).
    """
    git = shutil.which("git")
    if git is None:
        return None
    try:
        code = subprocess.run(  # ruff: ignore[subprocess-without-shell-equals-true]
            [git, "merge-base", "--is-ancestor", ancestor, descendant],
            cwd=ROOT,
            env=deterministic_env(),
            check=False,
            timeout=30,
        ).returncode
    except (OSError, subprocess.SubprocessError) as exc:
        print(
            f"note: git merge-base failed ({exc}); notes coverage unread",
            file=sys.stderr,
        )
        return None
    # 0 ancestor, 1 not ancestor; any other code is an unread answer.
    return True if code == 0 else False if code == 1 else None


def _cut_commit(section: str) -> str | None:
    """Oldest commit introducing `## [section]`; "" if none, None if unread."""
    out = _git("log", "--reverse", "--format=%H", "-S", f"## [{section}]", "--", "CHANGELOG.md")
    if out is None:
        return None
    return out.splitlines()[0] if out else ""


def _newest_in_range(lo: str, hi: str, *paths: str) -> str | None:
    return _git("log", "-1", "--format=%H", f"{lo}..{hi}", "--", *paths)


def pre_cut_problems(  # ruff: ignore[complex-structure, too-many-return-statements]
    version: str, secs: list[tuple[str, str | None, str]]
) -> list[str]:
    """Consumer-facing commits between the previous cut and this cut.

    The past-cut check cannot see them: when the cut commit is the newest
    CHANGELOG.md commit, it covers itself. Without this range, a commit
    landing just before its section is cut, with no notes commit between
    it and the cut, ships under `version` with no entry anywhere (the
    0.14.0 cut folded three such commits into a section naming only its
    own). The previous cut is the next released section below `version`;
    with none, there is no range to check. Only a committed cut is
    checked: an uncommitted section's notes live in the working tree,
    which the static section checks already hold to `[Unreleased]` being
    empty above it.
    """
    released = [name for name, _, _ in secs if name != "Unreleased"]
    if version not in released:
        return []
    index = released.index(version)
    if index + 1 >= len(released):
        return []
    previous = released[index + 1]
    prev_cut = _cut_commit(previous)
    if prev_cut is None:
        return [
            (
                "MISSING    cannot read git history for the pre-cut check "
                f"(no cut commit found for section [{previous}]); "
                "refusing to pass on unread history"
            )
        ]
    if not prev_cut:
        return []  # previous section uncommitted: no committed range yet
    this_cut = _cut_commit(version)
    if this_cut is None:
        return [
            (
                "MISSING    cannot read git history for the pre-cut check "
                f"(no cut commit found for section [{version}]); "
                "refusing to pass on unread history"
            )
        ]
    if not this_cut:
        return []  # this section uncommitted: working-tree notes, checked above
    # The range ends at the cut's parent, not the cut: including the cut
    # would make its own CHANGELOG.md edit count as the notes commit, which
    # is the self-covering hole this check exists to close.
    hi = f"{this_cut}^"
    consumer = _newest_in_range(prev_cut, hi, *CONSUMER_PATHS)
    if consumer is None:
        return [
            (
                "MISSING    cannot read git history for the pre-cut check "
                f"(consumer range unread for section [{version}]); "
                "refusing to pass on unread history"
            )
        ]
    if not consumer:
        return []
    notes = _newest_in_range(prev_cut, hi, "CHANGELOG.md")
    if notes is None:
        return [
            (
                "MISSING    cannot read git history for the pre-cut check "
                f"(notes range unread for section [{version}]); "
                "refusing to pass on unread history"
            )
        ]
    covered = _is_ancestor(consumer, notes) if notes else False
    if covered is True:
        return []
    if covered is None:
        return [
            (
                "MISSING    cannot read git history for the pre-cut check "
                f"(notes coverage unread for section [{version}]); "
                "refusing to pass on unread history"
            )
        ]
    return [
        (
            f"STALE      CHANGELOG.md section [{version}] was cut in "
            f"{this_cut[:12]} but consumer-facing commit {consumer[:12]} landed "
            f"after section [{previous}] was cut in {prev_cut[:12]} with no "
            "CHANGELOG.md entry at or after it before the cut; record it under "
            "## [Unreleased] first, then cut it with the .version bump, so the "
            "cut commit does not cover itself"
        )
    ]


def post_cut_problems(  # ruff: ignore[too-many-return-statements]
    version: str,
) -> list[str]:
    """Report a cut section outrun by consumer-facing changes with no note."""
    cut = _cut_commit(version)
    if cut is None:
        # Fail closed if git is missing, fails or times out. Returning []
        # could pass a STALE changelog, as ci.yml notes for shallow checkouts.
        # Report the likely cause and fix: `--depth 1` can hide a cut commit.
        # A git-archive / tarball export has no .git at all: rev-parse fails
        # there too, so name that case instead of leaving a remedy-less fail.
        shallow = _git("rev-parse", "--is-shallow-repository") == "true"
        in_git_tree = _git("rev-parse", "--git-dir") is not None
        remedy = (
            "this looks like a shallow clone (git fetch --unshallow, or re-clone "
            "with full history); "
            if shallow
            else ""
            if in_git_tree
            else "no git repository here (git archive or tarball export; clone with "
            "git to run make lint, or run make build / make test without it); "
        )
        return [
            (
                "MISSING    cannot read git history for the post-cut check "
                f"(no cut commit found for section [{version}]); "
                f"{remedy}refusing to pass on unread history"
            )
        ]
    if not cut:
        return []  # section uncommitted or no history: nothing past a cut yet
    latest_consumer = _newest_in_range(cut, "HEAD", *CONSUMER_PATHS)
    if latest_consumer is None:
        return [
            (
                "MISSING    cannot read git history for the post-cut check "
                f"(consumer range unread for section [{version}]); "
                "refusing to pass on unread history"
            )
        ]
    if not latest_consumer:
        return []
    latest_notes = _newest_in_range(cut, "HEAD", "CHANGELOG.md")
    if latest_notes is None:
        return [
            (
                "MISSING    cannot read git history for the post-cut check "
                f"(notes range unread for section [{version}]); "
                "refusing to pass on unread history"
            )
        ]
    covered = _is_ancestor(latest_consumer, latest_notes or cut)
    if covered is None:
        return [
            (
                "MISSING    cannot read git history for the post-cut check "
                f"(notes coverage unread for section [{version}]); "
                "refusing to pass on unread history"
            )
        ]
    if covered:
        return []
    return [
        (
            f"STALE      CHANGELOG.md section [{version}] was cut in {cut[:12]} but "
            f"consumer-facing commit {latest_consumer[:12]} landed after it with no "
            "later CHANGELOG.md entry; record it under ## [Unreleased] of the next "
            "version (and bump .version) instead of extending the cut section"
        )
    ]


def tagged_problems(
    version: str, secs: list[tuple[str, str | None, str]], notes: list[str] | None = None
) -> list[str]:
    """Report a `.version` that is stale against the last tagged release."""
    bodies = {name: body for name, _, body in secs}
    unreleased_filled = "Unreleased" in bodies and body_has_entries(bodies["Unreleased"])
    tagged, history_read = last_tagged_version()
    if not history_read:
        return [
            (
                "MISSING    cannot read git history for the tagged-version check "
                "(git describe unread: no git, a failed or timed-out call); "
                "refusing to pass a stale .version on unread history"
            ),
        ]
    if tagged is None:
        # Buffered, not printed: main routes notes with the verdict, so a
        # note about a skipped check never lands on stdout of a failing run.
        # Without a collector (a direct caller) the note keeps its old
        # stdout line.
        if notes is None:
            print("note: no v* tag reachable from HEAD; skipped the tagged-version check")
        else:
            notes.append("note: no v* tag reachable from HEAD; skipped the tagged-version check")
        return []
    if tagged == version and unreleased_filled:
        return [
            (
                f"STALE      .version is still {version}, the last tagged release, while "
                "## [Unreleased] is non-empty; bump .version, move the notes under "
                "## [<next>] - <date>, and regenerate SBOM.cdx.json in the same commit"
            )
        ]
    parsed = parse_version(version)
    tagged_parsed = parse_version(tagged)
    if (
        parsed is not None
        and tagged_parsed is not None
        and parsed <= tagged_parsed
        and version != tagged
    ):
        return [f"CONFLICT   .version {version} does not advance past tagged {tagged}"]
    return []


def main() -> int:
    """Run every release-version check and report each finding."""
    parser = gate_parser(
        PROG,
        "Exit status: 0 version, changelog, and SBOM agree, 1 they do not, 2 bad invocation.",
        description=__doc__,
    )
    if isinstance(parser, int):
        return parser
    parser.parse_args()

    problems = []
    version = declared_version()
    if parse_version(version) is None:
        problems.append(
            f"CONFLICT   build.zig.zon .version {version!r} is not <major>.<minor>.<patch>"
        )
    text = CHANGELOG.read_text(encoding="utf-8")
    secs = sections(text)
    problems += section_problems(secs, version)
    problems += link_problems(text, secs)
    problems += sbom_problems(version)
    problems += test_version_problems(version)
    notes: list[str] = []
    problems += tagged_problems(version, secs, notes)
    problems += pre_cut_problems(version, secs)
    problems += post_cut_problems(version)

    for problem in problems:
        print(problem, file=sys.stderr)
    if problems:
        for note in notes:
            print(note, file=sys.stderr)
        print(
            f"{len(problems)} release-version finding(s); see CHANGELOG.md Release process",
            file=sys.stderr,
        )
        return 1
    for note in notes:
        print(note)
    print(f"release version {version}: changelog section, foot links, and SBOM agree")
    return 0


if __name__ == "__main__":
    main_guard(PROG, main)
