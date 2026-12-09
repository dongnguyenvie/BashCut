- **The Linux checks run only when started by hand.** `.github/workflows/checks.yml` no longer runs on pull requests
  or pushes to `main`; start it with `workflow_dispatch` (Actions tab or `gh workflow run checks.yml`), like `ci.yml`.
