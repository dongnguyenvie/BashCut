- **Every pull request runs cheap checks on Linux.** `.github/workflows/checks.yml` runs on pull requests and pushes
  to `main` (`ubuntu-latest`, read-only token): `git diff --check`, `actionlint`, `shellcheck` on `scripts/**/*.sh`,
  the string catalog check and the changelog fragment check. `ci.yml` (macOS build and tests) stays manual.
  shellcheck findings fixed: `deploy-testflight.sh` no longer pipes `codesign` into `grep -q` under `pipefail` (a
  SIGPIPE could fail the sandbox check), and `scripts/lib/common.sh` stops if it cannot enter the repository.
