- **Agent reads now say when a frame was drawn without a layer.** `timeline sheet`, `compare`, `color.measure` and
  the preview of `library save-selection` for an effect preset return `warnings` (the same text as `ui frame`) when a
  frame they grabbed lacks a layer whose source picture is missing, so an agent does not judge or measure it as complete.
