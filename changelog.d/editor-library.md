- **The library commands' logic is tested directly in BashCutEditor.** The argument parsing, listing and paging,
  item IDs, the approval rule, `library update`'s re-measure report, `library export-pack`'s result, the rights a placed
  item carries and the item sheet's look and transition changes moved from `ProjectDocument` into `LibraryEdit` with
  Swift Testing tests (#695). No behaviour change.
