- **Timed waits in tests no longer fail under full parallel load.** Export queue, preview and player readiness waits
  end on their event with a shared long bound (`TestWait`), the health-check deadline and large-stderr tests assert
  the outcome instead of wall-clock time, and the MCP process tests wait up to 60 s for each reply (#727).
