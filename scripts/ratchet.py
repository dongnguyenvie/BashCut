#!/usr/bin/env python3
"""Count ratchets: counts of things we want fewer of may only go down.

  scripts/ratchet.py          check the counts against scripts/ratchet-baseline.json (fails when one went up)
  scripts/ratchet.py --update lower the baseline to the current counts (refuses to raise any)

Counted in tracked non-test Swift sources (Tests and Packages/*/Tests are left out). Standard library only.
"""
import json
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BASELINE = ROOT / "scripts" / "ratchet-baseline.json"
# name: (what it counts, why it should shrink)
RATCHETS = {
    "try?": "`try?` swallows the error; prefer `try` with handling, or a typed failure",
    "@unchecked Sendable": "an `@unchecked Sendable` opts out of the compiler's data-race check; prefer an actor or a value type",
    "ProjectDocument+ files": "`ProjectDocument+*.swift` extensions; the document is a god object, split by owner not by extension",
}


def swift_files():
    names = subprocess.run(["git", "ls-files", "*.swift"], cwd=ROOT, capture_output=True, text=True, check=True).stdout.split("\n")
    return [n for n in names if n and not re.search(r"(^|/)Tests/", n)]


def strip_comments(text):
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    return re.sub(r"//.*", "", text)


def count():
    counts = {name: 0 for name in RATCHETS}
    for name in swift_files():
        path = ROOT / name
        if not path.exists():
            continue
        if path.name.startswith("ProjectDocument+"):
            counts["ProjectDocument+ files"] += 1
        code = strip_comments(path.read_text(encoding="utf-8", errors="replace"))
        counts["try?"] += len(re.findall(r"\btry\?", code))
        counts["@unchecked Sendable"] += len(re.findall(r"@unchecked\s+Sendable", code))
    return counts


def main():
    counts = count()
    baseline = json.loads(BASELINE.read_text()) if BASELINE.exists() else {}
    if "--update" in sys.argv:
        raised = [n for n in counts if n in baseline and counts[n] > baseline[n]]
        if raised:
            print("error: refusing to raise the baseline for " + ", ".join(raised))
            return 1
        BASELINE.write_text(json.dumps(counts, indent=2) + "\n")
        print("baseline written: " + ", ".join(f"{n} {c}" for n, c in counts.items()))
        return 0
    failed = False
    for name, why in RATCHETS.items():
        have, allowed = counts[name], baseline.get(name)
        if allowed is None:
            print(f"error: no baseline for '{name}'; run scripts/ratchet.py --update")
            failed = True
        elif have > allowed:
            print(f"error: '{name}' went up: {have} > {allowed}. {why}.")
            failed = True
        elif have < allowed:
            print(f"note: '{name}' is {have}, below the baseline {allowed}; run scripts/ratchet.py --update to lock it in")
    return 1 if failed else 0


sys.exit(main())
