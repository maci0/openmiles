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
             belongs under `## [Unreleased]` of the next version

The Unreleased-vs-tagged check needs `git`: the last `v*` tag reachable from
HEAD names the shipped version. Where git reads history and finds no such
tag, only the static checks run, and the script says so. Where git itself
cannot be read (no git, a failed or timed-out `describe`), the check fails
closed like the post-cut check below: unread history is not "no tag", and
passing on it would let a stale `.version` merge green on a shallow or
broken checkout. The post-cut
check is also git-based: it finds the commit that introduced
`## [<version>]` and requires a CHANGELOG.md commit at or after the newest
consumer-facing (driver API/header/bindings) commit past that cut, so a
section cannot be frozen and then quietly outrun by the code it claims to
describe. A section that exists only in the working tree (not yet committed)
has no cut commit and the check passes it by construction.
"""

import argparse
import json
import re
import shutil
import subprocess
import sys

from gate_common import ROOT, main_guard, version_scan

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

# Paths a consumer of a release can observe: the exported driver surface, the
# header games compile against, the C bindings, and the build script that
# decides what a plain `zig build` installs. A change under one of these
# after its release section was cut is a changelog fact, not a detail a
# maintainer can fold in silently.
CONSUMER_PATHS = (
    "build.zig",
    "src/api",
    "src/bindings",
    "src/engine",
    "src/mss.h",
    "src/rib",
    "src/root.zig",
    # Since 0.10.16 `openmiles.speaker` (src/utils/speaker.zig) and the leaf
    # limits it now homes (src/utils/limits.zig) are consumer-facing Zig API,
    # so a post-cut change there is a changelog fact too. Apply the same rule
    # to the rest of src/utils/: missing a future move there would silently
    # re-open the hole this entry closes.
    "src/utils",
)


def parse_version(text: str) -> tuple[int, int, int] | None:
    match = VERSION_RE.match(text)
    if not match:
        return None
    return (int(match.group(1)), int(match.group(2)), int(match.group(3)))


def declared_version() -> str:
    match = ZON_VERSION_RE.search(ZON.read_text(encoding="utf-8"))
    if not match:
        msg = f"no .version in {ZON.relative_to(ROOT)}"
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
    return any(line.strip() and not line.strip().startswith("<!--") for line in body.splitlines())


def last_tagged_version() -> tuple[str | None, bool]:
    """(tagged version, history_read).

    ``history_read`` is False when git itself could not be read (absent,
    exec failure, timeout). A successful `describe` that finds no tag
    returns ``(None, True)``: readable history with no tag is a state the
    static checks may pass on, unreadable history is not.
    """
    git = shutil.which("git")
    if git is None:
        return None, False
    try:
        # S603: a fixed argv list with no shell; `git` is resolved on PATH
        # above, and nothing from file content reaches argv.
        out = subprocess.run(  # noqa: S603
            [git, "describe", "--tags", "--abbrev=0", "--match=v*"],
            cwd=ROOT,
            capture_output=True,
            # UTF-8 whatever the console code page is; a Windows run on a
            # legacy code page would otherwise decode with cp1252.
            encoding="utf-8",
            errors="replace",
            check=False,
            timeout=30,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        # A timeout or exec failure is not "no tag": skipping the tagged
        # check would pass a stale .version on an unreadable tree. Report
        # unread history so the caller fails closed on it.
        print(
            f"note: git describe failed ({exc}); tagged-version history unread",
            file=sys.stderr,
        )
        return None, False
    if out.returncode != 0:
        return None, True
    tag = out.stdout.strip()
    return (tag[1:] if tag.startswith("v") else None), True


def date_order_problem(released) -> list[str]:
    # Sections are newest-first, so dates must not increase down the file:
    # an older release dated after a newer one (a local-timezone date on one
    # entry, UTC on the next) misleads a consumer dating an upgrade or a
    # regression window, and no other check reads the dates at all.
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


def section_problems(secs, version: str) -> list[str]:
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


def link_problems(text: str, secs) -> list[str]:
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
    try:
        sbom = json.loads(SBOM.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        return [f"MISSING    {SBOM.relative_to(ROOT)} unreadable: {exc}"]
    problems = []
    component = sbom.get("metadata", {}).get("component", {})
    sbom_version = component.get("version")
    bom_ref = component.get("bom-ref", "")
    if not sbom_version:
        problems.append(f"MISSING    {SBOM.relative_to(ROOT)} metadata.component.version is absent")
    elif sbom_version != version:
        problems.append(
            f"CONFLICT   {SBOM.relative_to(ROOT)} names {sbom_version}, "
            f"build.zig.zon names {version}; run scripts/gen_sbom.py"
        )
    if bom_ref and version not in bom_ref:
        problems.append(
            f"CONFLICT   {SBOM.relative_to(ROOT)} bom-ref {bom_ref!r} does not name "
            f"{version}; run scripts/gen_sbom.py"
        )
    return problems


def test_version_problems(version: str) -> list[str]:
    try:
        text = TEST_UTILS.read_text(encoding="utf-8")
    except OSError as exc:
        return [f"MISSING    {TEST_UTILS.relative_to(ROOT)} unreadable: {exc}"]
    match = TEST_VERSION_FALLBACK_RE.search(text)
    if match is None:
        return [f"MISSING    {TEST_UTILS.relative_to(ROOT)} fallback TEST_VERSION is absent"]
    fallback = match.group(1)
    if fallback != version:
        return [
            (
                f"CONFLICT   {TEST_UTILS.relative_to(ROOT)} fallback TEST_VERSION names "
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
        out = subprocess.run(  # noqa: S603
            [git, *args],
            cwd=ROOT,
            capture_output=True,
            encoding="utf-8",
            errors="replace",
            check=False,
            timeout=30,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        # Same rule as the tag probe: a timed-out history read must not read
        # as "no commits past the cut" (post_cut_problems already treats
        # None as unread history and fails closed on it).
        print(f"note: git {' '.join(args[:1])} failed ({exc}); history unread", file=sys.stderr)
        return None
    return out.stdout.strip() if out.returncode == 0 else None


def post_cut_problems(version: str) -> list[str]:
    cut = _git("log", "--reverse", "--format=%H", "-S", f"## [{version}]", "--", "CHANGELOG.md")
    if cut is None:
        # Unreadable history (no git, a failed or timed-out call) is not
        # "no cut yet": returning [] here passes a STALE changelog on a
        # checkout whose history simply could not be read, which is the
        # shallow-checkout class ci.yml documents for this gate. Name the
        # likely cause and the fix: on a `--depth 1` clone the cut commit is
        # simply not in the history this reads, whether one was ever made.
        shallow = _git("rev-parse", "--is-shallow-repository") == "true"
        remedy = (
            "this looks like a shallow clone (git fetch --unshallow, or re-clone "
            "with full history); "
            if shallow
            else ""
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
    cut = cut.splitlines()[0]
    latest_consumer = _git("log", "-1", "--format=%H", f"{cut}..HEAD", "--", *CONSUMER_PATHS)
    if not latest_consumer:
        return []
    latest_notes = _git("log", "-1", "--format=%H", f"{cut}..HEAD", "--", "CHANGELOG.md") or cut
    git = shutil.which("git")
    covered = False
    if git is not None:
        try:
            covered = (
                subprocess.run(  # noqa: S603
                    [git, "merge-base", "--is-ancestor", latest_consumer, latest_notes],
                    cwd=ROOT,
                    check=False,
                    timeout=30,
                ).returncode
                == 0
            )
        except (OSError, subprocess.SubprocessError):
            covered = False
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


def tagged_problems(version: str, secs) -> list[str]:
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
        print("note: no v* tag reachable from HEAD; skipped the tagged-version check")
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
    _rc = version_scan(PROG, ROOT, sys.argv[1:])
    if _rc is not None:
        return _rc
    parser = argparse.ArgumentParser(
        prog=PROG,
        allow_abbrev=False,
        formatter_class=argparse.RawDescriptionHelpFormatter,
        description=__doc__,
        epilog="Exit status: 0 version, changelog, and SBOM agree, "
        "1 they do not, 2 bad invocation.",
    )
    parser.add_argument(
        "--version",
        action="store_true",
        help="show this script's version",
    )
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
    problems += tagged_problems(version, secs)
    problems += post_cut_problems(version)

    for problem in problems:
        print(problem)
    if problems:
        print(f"{len(problems)} release-version finding(s); see CHANGELOG.md Release process")
        return 1
    print(f"release version {version}: changelog section, foot links, and SBOM agree")
    return 0


if __name__ == "__main__":
    main_guard(PROG, main)
