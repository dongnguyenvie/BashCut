- **A missing Vietnamese string or a mismatched format argument fails the checks.**
  `scripts/check-string-catalog.py` reads `Localizable.xcstrings` and fails on a key without a `vi` string (unless
  `shouldTranslate` is false), a Vietnamese string or plural case whose `%@`/`%lld`/`%1$@` arguments differ from
  the English one, an untranslated or stale entry, and `InfoPlist.strings` keys missing from a language. It runs in
  `scripts/verify.sh test` and CI. The docs no longer mention `Localizable.strings` files, which do not exist.
