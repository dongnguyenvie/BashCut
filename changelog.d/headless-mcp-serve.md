- **`bashcut-mcp --headless PROJECT` serves MCP without the app (#757).** It starts `bashcut-headless serve` on a
  private socket, lists only headless tools and proxies to it; closing the bridge lets running exports finish and
  records them, cancels other jobs, saves and releases the project's lock.
