- **`bashcut --offline` reads a saved project without the app (#755, headless H0).** `bashcut --offline
  [--project PATH] <group> <command>` answers `project get`, `timeline get`, `timeline changes`, `schema get`,
  `media list`, `captions find` and `transcript words` from the saved file, its undo journal and stored transcripts,
  with `"source": "saved-file"` and no lock; the app runs the same `ProjectReads` functions, and other commands fail
  with a clear message.
