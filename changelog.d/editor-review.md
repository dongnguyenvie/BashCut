- **The review commands' logic is tested directly in BashCutEditor.** The project-only parts of `review.run`,
  `review.verify`, `review.accept`, `review.sync`, `platforms.get`, `review.compare` and `review.packet` (the outputs a
  review uses, issue filtering, rounds, verify rows, the accept edit, platform rows and the packet's files) moved from
  `ProjectDocument` into `ReviewEdit` with Swift Testing tests (#695). No behaviour change.
