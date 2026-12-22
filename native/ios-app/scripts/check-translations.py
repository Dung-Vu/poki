#!/usr/bin/env python3
"""Check that every shipped language translates every string, with the same placeholders as English.

    python3 native/ios-app/scripts/check-translations.py

The shipped languages are CFBundleLocalizations in project-base.yml. A missing translation shows English
in the middle of a translated screen; a lost or reordered placeholder shows the wrong value or crashes.
"""

import json
import re
import sys
from pathlib import Path

APP = Path(__file__).resolve().parent.parent
PLACEHOLDER = re.compile(r"%(?:\d+\$)?(?:\.\d+)?(?:lld|ld|lf|llu|@|d|f|s|%)|\$\{\w+\}")


def placeholders(text):
    """Each argument by position and type: "%@ of %lld" and "%2$lld, %1$@" take the same ones."""
    found, position = [], 0
    for mark in PLACEHOLDER.findall(text):
        numbered = re.match(r"%(\d+)\$(.*)", mark)
        if mark == "%%" or mark.startswith("$"):
            found.append(mark)
        elif numbered:
            found.append(f"{numbered[1]}:{numbered[2]}")
        else:
            position += 1
            found.append(f"{position}:{mark[1:]}")
    return sorted(set(found))


def values(localization):
    """Every wording of one localization: the text itself, or each plural form."""
    if "stringUnit" in localization:
        return [localization["stringUnit"]["value"]]
    return [form["stringUnit"]["value"] for forms in localization.get("variations", {}).values() for form in forms.values()]


def problems(catalog, languages):
    for key, entry in catalog["strings"].items():
        if entry.get("shouldTranslate") is False:
            continue
        localizations = entry.get("localizations", {})
        english = values(localizations.get("en", {})) or [key]
        if not re.search(r"[A-Za-z]{2}", PLACEHOLDER.sub("", english[-1])):
            continue
        for language in languages:
            translated = values(localizations.get(language, {}))
            if not translated or not all(text.strip() for text in translated):
                yield f"{language}: missing: {key!r}"
            for text in translated:
                if placeholders(text) != placeholders(english[-1]):
                    yield f"{language}: placeholders differ: {key!r} -> {text!r}"


def main():
    declared = re.findall(r"CFBundleLocalizations: \[(.*?)\]", (APP / "project-base.yml").read_text())
    languages = sorted({name.strip() for names in declared for name in names.split(",")} - {"en"})
    found = [f"{path.relative_to(APP)}: {problem}"
             for path in sorted(APP.glob("Shared/*.xcstrings")) + sorted(APP.glob("Poki/**/*.xcstrings"))
             for problem in problems(json.loads(path.read_text()), languages)]
    print("\n".join(found) if found else f"All strings are translated: {', '.join(languages)}")
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
