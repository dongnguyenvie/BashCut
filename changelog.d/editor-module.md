- **The plan commands' logic is tested directly in a new BashCutEditor library.** The project-only parts of
  `plan.check`, `plan.apply`, `plan check --save`, `project.set-data` and `voice.lines` (reading the edit list, the
  style, font and review checks, kept voiceover takes and the music bed level) moved out of `ProjectDocument` into
  `BashCut/Core/Editor` with Swift Testing tests in `Tests/BashCutEditorTests`; `BashCutDocument` is renamed
  `BashCutServices` to match its folder, and CONTRIBUTING says where a test goes. No behaviour change.
