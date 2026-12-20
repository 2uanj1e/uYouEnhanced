#!/usr/bin/env python3
"""Work around a Logos bug in the pinned Theos for one pinned submodule file.

The Logos bundled with the pinned Theos (logos 777925d) mangles a `%orig` that
is an argument of another call: `f(%orig, a, b)` becomes `f(orig(...);`. Upstream
builds with Theos master, where logos 020ae62 and 365a4e7 fix that. Return
YouTube Dislikes a3ef258 uses that form twice in Shorts.x. Store `%orig` in a
local first; both Logos versions handle that, and the call is unchanged (it
still receives the reassigned `data`).

Only the exact pinned commit and exact source lines are accepted.
"""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[1]
SUBMODULE = ROOT / "Tweaks/Return-YouTube-Dislikes"
PINNED_COMMIT = "a3ef258ff144fe1aa29522fd732808dab96a3fda"
FILE = SUBMODULE / "Shorts.x"
OLD = "    return rydFinishRenderNext(%orig, entityId, original);\n"
NEW = "    id cell = %orig;\n    return rydFinishRenderNext(cell, entityId, original);\n"


def sha(data):
    return hashlib.sha256(data).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--record", type=Path, required=True)
    args = parser.parse_args()
    head = subprocess.run(["git", "-C", str(SUBMODULE), "rev-parse", "HEAD"], check=True,
                          capture_output=True, text=True).stdout.strip()
    assert head == PINNED_COMMIT, f"Unexpected Return-YouTube-Dislikes commit {head}"
    before = FILE.read_bytes()
    text = before.decode("utf-8")
    assert "\r\n" not in text, "Unexpected CRLF line endings"
    assert text.count(OLD) == 2, f"Expected the pinned form twice, found {text.count(OLD)}"
    after = text.replace(OLD, NEW).encode("utf-8")
    FILE.write_bytes(after)
    record = {
        "file": str(FILE.relative_to(ROOT)), "submodule_commit": head,
        "before_sha256": sha(before), "after_sha256": sha(after),
        "replaced_occurrences": 2, "old_line": OLD.strip(), "new_lines": NEW.strip().split("\n"),
        "reason": "pinned Theos Logos 777925d drops the rest of a call after an inline %orig",
    }
    args.record.parent.mkdir(parents=True, exist_ok=True)
    args.record.write_text(json.dumps(record, indent=2) + "\n")
    print(f"PASS: patched {record['file']} ({record['before_sha256'][:12]} -> {record['after_sha256'][:12]})")


if __name__ == "__main__":
    main()
