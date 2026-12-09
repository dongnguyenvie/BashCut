- **The batch commands' logic is tested directly in BashCutEditor.** The pipeline or preset `batch run` reads, how it
  leaves the open project, the run and retry approval prompts, the items a retry runs, saving and listing presets, and
  the arguments of `captions replace` and `captions style` moved from `ProjectDocument` into `BatchEdit` with Swift
  Testing tests (#695). No behaviour change.
