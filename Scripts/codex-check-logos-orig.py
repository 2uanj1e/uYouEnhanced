#!/usr/bin/env python3
"""Fail fast on %orig uses that the pinned Logos would translate wrongly.

The Logos in the pinned Theos (logos 777925d, bin/logos.pl) first deletes //
and single-line /* */ comments, glues a line whose %orig has no `;` after it to
the following lines until a `{` or `;`, and then replaces everything from %orig
to the end of that line with `<original call>;`. Anything else after %orig or
its argument list on that line is lost: a build error at best, silently
different code at worst (`x = %orig ? a : b;` becomes `x = <call>;`).

Scans Sources/ and the 17 tweak submodules this recipe compiles (the other
subproject, Alderis with its lcpshim, has no Logos files), after
codex-patch-submodules.py has run. Any hit fails the build.
"""
import argparse
import json
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
COMPILED = [
    "Sources",
    "Tweaks/DontEatMyContent", "Tweaks/FLEXing", "Tweaks/Return-YouTube-Dislikes",
    "Tweaks/YTABConfig", "Tweaks/YTClassicVideoQuality", "Tweaks/YTHoldForSpeed",
    "Tweaks/YTIcons", "Tweaks/YTVideoOverlay", "Tweaks/YTweaks",
    "Tweaks/YouGroupSettings", "Tweaks/YouLoop", "Tweaks/YouMute", "Tweaks/YouPiP",
    "Tweaks/YouQuality", "Tweaks/YouSlider", "Tweaks/YouSpeed", "Tweaks/YouTimeStamp",
]
SUFFIXES = {".x", ".xm", ".xi", ".xmi"}
ORIG = re.compile(r"(?<![&\w])%orig\b")


def strip_comments(line):
    out, i, quote = [], 0, None
    while i < len(line):
        c = line[i]
        if quote:
            out.append(c)
            if c == "\\" and i + 1 < len(line):
                out.append(line[i + 1]); i += 2; continue
            if c == quote:
                quote = None
        elif c in "\"'":
            quote = c; out.append(c)
        elif line.startswith("//", i):
            break
        elif line.startswith("/*", i) and "*/" in line[i + 2:]:
            i = line.index("*/", i + 2) + 2; continue
        else:
            out.append(c)
        i += 1
    return "".join(out)


def close_paren(s, i):
    depth = 0
    for j in range(i, len(s)):
        depth += {"(": 1, ")": -1}.get(s[j], 0)
        if depth == 0:
            return j
    return -1


def unsafe_uses(text):
    lines = [strip_comments(x) for x in text.replace("\r\n", "\n").split("\n")]
    i = 0
    while i < len(lines):
        if not ORIG.search(lines[i]):
            i += 1
            continue
        start, glued = i, lines[i]
        if re.search(r"%orig[^;]*$", glued):
            while i + 1 < len(lines):
                i += 1
                glued += " " + lines[i].strip()
                if "{" in lines[i] or ";" in lines[i]:
                    break
        hits = list(ORIG.finditer(glued))
        rest = glued[hits[0].end():]
        ok = len(hits) == 1
        if ok and re.match(r"\s*\(", rest):
            end = close_paren(rest, rest.index("("))
            ok = end >= 0 and re.fullmatch(r"\s*;\s*", rest[end + 1:]) is not None
        elif ok:
            ok = re.fullmatch(r"\s*;\s*", rest) is not None
        if not ok:
            yield start + 1, glued.strip()
        i += 1


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--record", type=Path)
    args = parser.parse_args()
    files, hits = 0, []
    for rel in COMPILED:
        base = ROOT / rel
        assert base.is_dir(), f"missing compiled directory {rel}"
        for f in sorted(base.rglob("*")):
            if f.suffix in SUFFIXES and f.is_file():
                files += 1
                for line, code in unsafe_uses(f.read_text(encoding="utf-8", errors="replace")):
                    hits.append({"file": str(f.relative_to(ROOT)), "line": line, "code": code[:200]})
    record = {"logos": "777925d", "directories": COMPILED, "files_scanned": files, "unsafe_uses": hits}
    if args.record:
        args.record.parent.mkdir(parents=True, exist_ok=True)
        args.record.write_text(json.dumps(record, indent=2) + "\n")
    for h in hits:
        print(f"{h['file']}:{h['line']}: {h['code']}")
    assert not hits, f"{len(hits)} %orig use(s) the pinned Logos would mistranslate"
    print(f"PASS: {files} Logos files, no %orig followed by other code on its line")


if __name__ == "__main__":
    main()
