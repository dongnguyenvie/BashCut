- **Tool calls no longer hang on a full error stream or a lingering background process.** Agent-kit setup and
  updates, plugin archive installs, library pack imports, the login-shell lookup and Homebrew updates now run
  through one shared runner (`ToolRunner` in BashCutProject) that writes both streams to files, waits without
  holding a Swift concurrency thread, stops the tool's whole process group on a time limit and reports the
  tool's real error.
