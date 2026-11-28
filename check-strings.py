#!/usr/bin/env python3
"""Checks the translations: every L("…") key in Sources/ needs an entry in each
Localization/<lang>.lproj/Localizable.strings (except en, the development language), with the
same format placeholders (a mismatch would crash String(format:)). Exits 1 on problems."""
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent
KEY = re.compile(r'\bL\(\s*"((?:[^"\\]|\\.)*)"')
ENTRY = re.compile(r'^\s*"((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)"\s*;\s*$')
PLACEHOLDER = re.compile(r"%(?:\d+\$)?[-+ #0]*\d*(?:\.\d+)?(?:hh|h|ll|l|q|z|t|j)?([@dDuUxXoOfeEgGcCsSpaAF%])")


def placeholders(s):
    return sorted(m for m in PLACEHOLDER.findall(s) if m != "%")


keys = set()
for f in sorted((ROOT / "Sources").rglob("*.swift")):
    keys.update(KEY.findall(f.read_text()))

problems = []
for strings in sorted((ROOT / "Localization").glob("*.lproj/Localizable.strings")):
    lang = strings.parent.stem
    if lang == "en":
        continue
    table = {}
    for n, line in enumerate(strings.read_text().splitlines(), 1):
        m = ENTRY.match(line)
        if m:
            if m.group(1) in table:
                problems.append(f"{lang}: line {n}: duplicate key {m.group(1)!r}")
            table[m.group(1)] = m.group(2)
    for k in sorted(keys - table.keys()):
        problems.append(f"{lang}: missing {k!r}")
    for k in sorted(table.keys() - keys):
        problems.append(f"{lang}: unused {k!r}")
    for k in sorted(keys & table.keys()):
        if placeholders(k) != placeholders(table[k]):
            problems.append(f"{lang}: placeholders differ in {k!r}")

for p in problems:
    print(p)
print(f"check-strings: {len(keys)} keys, {len(problems)} problem(s)")
sys.exit(1 if problems else 0)
