#!/usr/bin/env python3
"""Checks the app's string catalog and InfoPlist strings, stdlib only (runs on Linux CI without Xcode).

    scripts/check-string-catalog.py [catalog.xcstrings ...]

Fails when, in BashCut/Resources/Localizable.xcstrings (or the catalogs given):
- a key has no Vietnamese (`vi`) localization, unless the entry says `shouldTranslate: false`;
- a Vietnamese string, or any of its plural/device variations, takes different format arguments than the English
  string (`%@`, `%lld`, `%1$@`, ... compared per argument position, so reordering with `%2$@ %1$@` is fine);
- a localization is not `translated` (`new`, `needs_review`) or is empty;
- an entry is `extractionState: stale` (the source no longer uses it: remove the entry).
Also checks that every `<lang>.lproj/InfoPlist.strings` next to the catalog has the same keys and format arguments as
the English one.
"""

import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DEFAULT_CATALOG = ROOT / "BashCut/Resources/Localizable.xcstrings"
TRANSLATION = "vi"

# printf-style specifiers as Foundation reads them: optional position, flags, width, precision, length, conversion.
SPECIFIER = re.compile(r"%(?:(\d+)\$)?[-+ #0']*(?:\d+|\*)?(?:\.(?:\d+|\*))?(hh|h|ll|l|q|z|t|j|L)?([@dDiuUxXoOfFeEgGaAcCsSp%])")


def arguments(text):
    """The format arguments of `text`: {position: length+conversion}. `%%` is not an argument."""
    found, next_position = {}, 1
    for match in SPECIFIER.finditer(text):
        position, length, conversion = match.groups()
        if conversion == "%":
            continue
        if conversion == "i":
            conversion = "d"
        if position is None:
            index, next_position = next_position, next_position + 1
        else:
            index = int(position)
        found[index] = (length or "") + conversion
    return found


def describe(args):
    return " ".join(f"%{index}${conversion}" for index, conversion in sorted(args.items())) or "none"


def units(localization, path=()):
    """Every (variation path, stringUnit) of one localization, plural and device variations included."""
    if "stringUnit" in localization:
        yield path, localization["stringUnit"]
    for kind, cases in localization.get("variations", {}).items():
        for case, nested in cases.items():
            yield from units(nested, path + (f"{kind}.{case}",))
    # Substitutions (multiple plural arguments) carry their own variations.
    for name, substitution in localization.get("substitutions", {}).items():
        yield from units(substitution, path + (f"substitution.{name}",))


def check_catalog(path):
    problems = []
    catalog = json.loads(path.read_text(encoding="utf-8"))
    source = catalog.get("sourceLanguage", "en")
    for key, entry in catalog.get("strings", {}).items():
        label = f"{path.name}: {key!r}"
        if entry.get("extractionState") == "stale":
            problems.append(f"{label}: stale (no longer used in code); remove the entry")
            continue
        if entry.get("shouldTranslate") is False:
            continue
        localizations = entry.get("localizations", {})
        english = localizations.get(source)
        # A key without an English localization is its own English text.
        expected_units = list(units(english)) if english else [((), {"value": key, "state": "translated"})]
        # Plural "one"/"zero" cases may spell the number out ("1 change" -> "one change"); the arguments of the
        # main string (or of its "other" case) are the ones every translation must take.
        main = [unit for case, unit in expected_units if not case or case[-1].endswith(".other")]
        expected = arguments((main or [u for _, u in expected_units])[0].get("value", ""))
        for case, unit in expected_units:
            if unit.get("state", "translated") != "translated" or not unit.get("value"):
                problems.append(f"{label} [{source} {'/'.join(case) or 'string'}]: not translated or empty")
        translation = localizations.get(TRANSLATION)
        if translation is None:
            problems.append(f"{label}: no {TRANSLATION} localization")
            continue
        translated = list(units(translation))
        if not translated:
            problems.append(f"{label}: {TRANSLATION} localization has no string")
        for case, unit in translated:
            where = f"{label} [{TRANSLATION} {'/'.join(case) or 'string'}]"
            value = unit.get("value", "")
            if unit.get("state", "translated") != "translated" or not value:
                problems.append(f"{where}: state {unit.get('state')!r}, not translated or empty")
                continue
            found = arguments(value)
            plural_case = case and case[-1].split(".")[-1] in ("zero", "one", "two")
            if found != expected and not (plural_case and set(found.items()) <= set(expected.items())):
                problems.append(f"{where}: format arguments {describe(found)}, English has {describe(expected)}")
    return problems


STRINGS_LINE = re.compile(r'^\s*"((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)"\s*;\s*$')


def read_strings(path):
    entries = {}
    text = re.sub(r"/\*.*?\*/", "", path.read_text(encoding="utf-8"), flags=re.S)
    for number, line in enumerate(text.splitlines(), 1):
        if not line.strip() or line.strip().startswith("//"):
            continue
        match = STRINGS_LINE.match(line)
        if not match:
            raise ValueError(f"{path}:{number}: cannot read line: {line.strip()}")
        entries[match.group(1)] = match.group(2)
    return entries


def check_strings(resources):
    problems = []
    english_path = resources / "en.lproj/InfoPlist.strings"
    if not english_path.exists():
        return problems
    english = read_strings(english_path)
    for path in sorted(resources.glob("*.lproj/InfoPlist.strings")):
        if path == english_path:
            continue
        label = path.relative_to(ROOT) if path.is_relative_to(ROOT) else path
        other = read_strings(path)
        for key in sorted(english.keys() - other.keys()):
            problems.append(f"{label}: missing {key!r}")
        for key in sorted(other.keys() - english.keys()):
            problems.append(f"{label}: {key!r} is not in the English InfoPlist.strings")
        for key in sorted(english.keys() & other.keys()):
            if not other[key]:
                problems.append(f"{label}: {key!r} is empty")
            elif arguments(other[key]) != arguments(english[key]):
                problems.append(f"{label}: {key!r} format arguments differ from English")
    return problems


def main(argv):
    catalogs = [Path(arg) for arg in argv] or [DEFAULT_CATALOG]
    problems, total = [], 0
    for catalog in catalogs:
        problems += check_catalog(catalog)
        total += len(json.loads(catalog.read_text(encoding="utf-8")).get("strings", {}))
        problems += check_strings(catalog.parent)
    for problem in problems:
        print(f"error: {problem}", file=sys.stderr)
    if problems:
        print(f"{len(problems)} string catalog problem(s)", file=sys.stderr)
        return 1
    print(f"String catalog OK: {total} keys, every one in English and Vietnamese with matching format arguments")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
