- **The timeline stills commands' logic is tested directly in BashCutEditor.** The project-only parts of
  `timeline.sheet`, `review.window`, `ui.frames` and `review.layout` contrast (sheet frames, cell index, outputs,
  sheet key and layout, compare rows, the review window, the level per frame, and text plates and outlines) moved from
  `ProjectDocument` into `TimelineStillsEdit` with Swift Testing tests (#695). No behaviour change.
