#!/usr/bin/env python3
"""Print what generate.ts cannot derive itself, as one JSON object on stdout.

fonts    static TTF instances of the site's variable fonts, base64: opentype.js
         reads neither WOFF2 nor its transformed glyf table.
exports  the export names each swept -Dmss-version emits, read from
         src/main.zig by the parser scripts/check_header.py gates with.
"""

import base64
import io
import json
import sys
from pathlib import Path

from fontTools.ttLib import TTFont
from fontTools.varLib.instancer import instantiateVariableFont

ROOT = Path(__file__).resolve().parents[3]
FONTS = ROOT / "site" / "node_modules" / "@fontsource-variable"
sys.path.insert(0, str(ROOT / "scripts"))

import check_header  # ruff: ignore[module-import-not-at-top-of-file]

ARCHIVO = "archivo/files/archivo-latin-standard-normal.woff2"
INSTANCES = {
    "display": (ARCHIVO, {"wdth": 62, "wght": 900}),
    "wide": (ARCHIVO, {"wdth": 125, "wght": 650}),
    "serif": ("besley/files/besley-latin-wght-normal.woff2", {"wght": 560}),
    "mono": (
        "martian-mono/files/martian-mono-latin-standard-normal.woff2",
        {"wdth": 75, "wght": 500},
    ),
}
SWEPT = (30, 40, 50, 61, 65, 70, 80, 90)


def instance(path: str, axes: dict[str, float]) -> str:
    """Return one static TTF, base64, with no build time in its head table."""
    font = TTFont(FONTS / path, recalcTimestamp=False)
    static = instantiateVariableFont(font, axes)
    static.flavor = None
    out = io.BytesIO()
    static.save(out)
    return base64.b64encode(out.getvalue()).decode("ascii")


def exports() -> dict[str, list[str]]:
    """Return the sorted names each swept version exports."""
    text = check_header.MAIN_ZIG.read_text(encoding="utf-8")
    table = check_header.parse_exports(text)
    never = check_header.parse_never_export(text)
    return {
        str(version): sorted(
            name for name in table if check_header.emitted(table, never, name, version)
        )
        for version in SWEPT
    }


json.dump(
    {
        "fonts": {name: instance(*spec) for name, spec in INSTANCES.items()},
        "exports": exports(),
    },
    sys.stdout,
)
