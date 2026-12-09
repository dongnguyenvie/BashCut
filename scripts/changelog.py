#!/usr/bin/env python3
"""Changelog fragments, stdlib only.

Every change adds one file, changelog.d/<short-slug>.md, holding its single CHANGELOG bullet instead of editing
CHANGELOG.md, so parallel branches never conflict on it:

    - **What changed, as the user sees it.** Why, and what to do differently. Continuation lines are indented
      by two spaces.

    scripts/changelog.py check            # every fragment is one well-formed bullet (CI and verify.sh test)
    scripts/changelog.py release VERSION  # fold the fragments into CHANGELOG.md, then delete them

CHANGELOG.md keeps one running list under `## [Unreleased]`, newest first (releases take their notes from GitHub's
generated notes, not from version sections here), so `release` puts the fragments at the top of that list, newest
fragment first, and leaves every existing line as it is. Run it before tagging a release and commit the result.
"""

import argparse
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
FRAGMENTS = ROOT / "changelog.d"
CHANGELOG = ROOT / "CHANGELOG.md"
UNRELEASED = "## [Unreleased]"
SLUG = re.compile(r"^[a-z0-9]+(?:[-.][a-z0-9]+)*\.md$")
VERSION = re.compile(r"^\d+\.\d+\.\d+$")


def fragments():
    if not FRAGMENTS.is_dir():
        return []
    # Every file but the folder's README is a fragment (and a misnamed one fails the check).
    return sorted(path for path in FRAGMENTS.iterdir() if path.is_file() and path.name != "README")


def problems_in(path):
    """Why `path` is not one well-formed fragment ([] when it is)."""
    if not SLUG.match(path.name):
        return [f"name it <short-slug>.md in lowercase letters, digits and dashes (got {path.name!r})"]
    text = path.read_text(encoding="utf-8")
    lines = text.strip("\n").splitlines()
    if not lines or not text.strip():
        return ["empty"]
    problems = []
    if not lines[0].startswith("- **"):
        problems.append('must start with "- **" (one bullet with a bold headline)')
    elif "**" not in "\n".join(lines)[4:]:  # a long headline may wrap onto the next line
        problems.append("the bold headline is not closed with **")
    for number, line in enumerate(lines[1:], 2):
        if not line.strip():
            problems.append(f"line {number}: blank line; a fragment is a single bullet")
        elif not line.startswith("  ") or line.lstrip().startswith("- "):
            problems.append(f"line {number}: a second bullet or unindented line; indent continuations by two spaces")
    if any(line != line.rstrip() for line in lines):
        problems.append("trailing whitespace")
    return problems


def check():
    paths = fragments()
    failures = 0
    for path in paths:
        for problem in problems_in(path):
            print(f"error: changelog.d/{path.name}: {problem}", file=sys.stderr)
            failures += 1
    if failures:
        return 1
    print(f"Changelog fragments OK: {len(paths)} in changelog.d/")
    return 0


def added_at(path):
    """When the fragment was first committed (newest goes first); uncommitted fragments count as newest."""
    try:
        out = subprocess.run(["git", "log", "--diff-filter=A", "--format=%ct", "--", str(path)], cwd=ROOT,
                             capture_output=True, text=True, check=True).stdout.split()
    except (OSError, subprocess.CalledProcessError):
        out = []
    return int(out[-1]) if out else float("inf")


def release(version):
    if not VERSION.match(version):
        print(f"error: VERSION must look like 1.2.3 (got {version!r})", file=sys.stderr)
        return 2
    if check():
        return 1
    paths = sorted(fragments(), key=lambda path: (-added_at(path), path.name))
    if not paths:
        print(f"No fragments in changelog.d/; CHANGELOG.md is already current for {version}.")
        return 0
    lines = CHANGELOG.read_text(encoding="utf-8").splitlines(keepends=True)
    try:
        heading = next(index for index, line in enumerate(lines) if line.rstrip() == UNRELEASED)
    except StopIteration:
        print(f"error: CHANGELOG.md has no {UNRELEASED!r} heading", file=sys.stderr)
        return 1
    # Entries start after the heading's blank line.
    insert = heading + 1
    while insert < len(lines) and not lines[insert].strip():
        insert += 1
    entries = "".join(path.read_text(encoding="utf-8").strip("\n") + "\n" for path in paths)
    lines[insert:insert] = [entries]
    if insert == heading + 1:
        lines.insert(insert, "\n")
    CHANGELOG.write_text("".join(lines), encoding="utf-8")
    for path in paths:
        path.unlink()
    print(f"Folded {len(paths)} fragment(s) into CHANGELOG.md [Unreleased] for {version}; commit CHANGELOG.md and "
          "the deleted fragments before tagging.")
    return 0


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("check", help="check that every fragment is one well-formed bullet")
    folding = commands.add_parser("release", help="fold the fragments into CHANGELOG.md and delete them")
    folding.add_argument("version")
    arguments = parser.parse_args(argv)
    return check() if arguments.command == "check" else release(arguments.version)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
