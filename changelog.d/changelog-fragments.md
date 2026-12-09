- **Changelog entries are fragments, so parallel branches no longer conflict on CHANGELOG.md.** A change adds
  `changelog.d/<short-slug>.md` with its one bullet instead of editing `CHANGELOG.md`; `scripts/changelog.py check`
  validates them (in `scripts/verify.sh test` and CI) and `scripts/changelog.py release VERSION` folds them to the top
  of `[Unreleased]` before a release is tagged (`scripts/build-release.sh` warns while any are waiting).
