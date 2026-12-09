- **Library targets build with Xcode's approachable concurrency features.** `InferIsolatedConformances` and
  `NonisolatedNonsendingByDefault` are now on for every target in both `Package.swift` files, not only the sources
  Xcode compiles itself (#701). Nonisolated async functions that do heavy work (media analysis and capture facts,
  frame and audio decoding, stills and blank movies, render drift and delivered QC, media conversion, export sample
  transfer, proxy probes, plugin and agent kit downloads, process runs and waits through `ToolRunner`) are `@concurrent`, so they no longer run on
  a main-actor caller; the engine's checks trap in debug builds if that work lands on the main actor, and a test
  calls them from the main actor.
