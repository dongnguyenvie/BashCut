# 07 — Folder structure

This is the `bash-cut/` repository as it stands at HEAD. `Package.swift` declares every target; `project.yml`
(XcodeGen) only wraps the app bundle around them. Items marked *(planned)* do not exist yet. Do not create empty
folders to match a plan; add a folder when the first file needs it.

## Repository tree

```text
bash-cut/
├── AGENTS.md                      # instructions for agents developing the app
├── CLAUDE.md                      # @AGENTS.md
├── CONTRIBUTING.md                # build layout and one-file extension templates
├── README.md
├── CHANGELOG.md                   # [Unreleased] section, one line per meaningful change
├── changelog.d/                   # one fragment per unreleased change, folded in by scripts/changelog.py
├── Package.swift                  # single source of targets (app, CLI, MCP, libraries, tests, bench)
├── Package.resolved               # committed lockfile
├── project.yml                    # XcodeGen; BashCut.xcodeproj is generated and not committed
├── .swiftlint.yml  .swift-format  .editorconfig  .gitignore
│
├── .claude/  .agents/            # local agent rules and skills, gitignored (not in the repository)
│
├── Configs/
│   ├── Base.xcconfig  Debug.xcconfig  Release.xcconfig
│   └── Version.xcconfig           # MARKETING_VERSION, CURRENT_PROJECT_VERSION
│                                  # Secrets.xcconfig is optional and gitignored
│
├── BashCut/                       # app executable (product BashCutApp)
│   ├── main.swift  AppDelegate.swift  Info.plist  BashCut.entitlements
│   ├── Core/
│   │   ├── Engine/                # library BashCutEngine: CompositionBuilder (+ Audio/VideoCompositionLanes,
│   │   │                          # IntervalSweep, AssetCache, FileSignature, LUTCache), BashCutCompositor,
│   │   │                          # RenderEngine, Exporter (+ ExportDestination, ExportSampleTransfer),
│   │   │                          # ExportPreset, TextRenderer, TimeMapping, MediaSource, ProxyManager,
│   │   │                          # AudioWaveform, AudioGainPlanner, CubeLUT, SpeedRampPlan,
│   │   │                          # SpeedRampAudioCache/Renderer, SpeedRampTimeStretch
│   │   ├── Storage/               # library BashCutStorage: ProjectStorage, ProjectCreation,
│   │   │                          # ProjectFileMonitor, ExportHistoryStore
│   │   ├── Automation/            # library BashCutAutomation: CommandSpec, CommandCatalog,
│   │   │                          # CommandRegistry, CommandLineParser, UIAction, UnixSocket, Wire,
│   │   │                          # AgentInstructions, MCPBridgeClient, DebugLog (+ DebugLogWriter),
│   │   │                          # ChatCommandSession, TimelineDryRun, AutomationOutputPath
│   │   ├── Agent/                 # library BashCutAgent: AgentProvider (Claude, Codex, Shell),
│   │   │                          # AgentLaunch, AgentEnvironment, AgentSessionStore
│   │   ├── Plugins/               # library BashCutPlugins: CapabilityService, CapabilityAdapter,
│   │   │                          # PluginOptionPolicy, PluginSecretStore
│   │   │   └── Capabilities/      # one adapter per capability (transcription, beats, loudness, voice)
│   │   ├── Services/              # library BashCutServices: AppServices, JobCenter, ExportQueue,
│   │   │                          # ExportPipeline, ProxyQueue, PreviewController (+ PreviewBuildPair,
│   │   │                          # PreviewSeekQueue, PreviewTiming, PlayerItemReadiness), ExportController,
│   │   │                          # FileSyncController, AutomationController, SettingsModel,
│   │   │                          # EditorUIState, ModalCenter, TimelineFormats
│   │   ├── Editor/                # library BashCutEditor: the project-only parts of document command
│   │   │                          # handlers (PlanEdit, PlanVoiceLines, PlanMusicBed), tested directly
│   │   └── Document/              # app target: ProjectDocument, history, `commit`, command handlers
│   │                              # (ProjectDocument+<Area>.swift) calling BashCutEditor
│   ├── Models/                    # small app-only value types
│   ├── ViewModels/                # @Observable models: agent dock, knowledge, Doctor, plugins, voice…
│   ├── Views/                     # SwiftUI/AppKit views, one file per screen or panel
│   └── Resources/
│       ├── Localizable.xcstrings  # English (development language) + Vietnamese
│       └── en.lproj/  vi.lproj/   # InfoPlist.strings
│
├── CLI/BashCutCLI.swift           # executable `bashcut` (swift-argument-parser)
├── MCPBridge/BashCutMCP.swift     # executable `bashcut-mcp` (MCP Swift SDK, stdio)
├── Plugins/                       # core plugins, built with the app and copied into Contents/Resources/Plugins/
│   ├── audio-analysis/            # bashcut.audio-analysis (plugin.json; loudness, beats, sync, energy)
│   │   └── Sources/
│   │       ├── Analysis/          # library BashCutAudioAnalysis
│   │       └── Provider/          # executable `bashcut-audio-analysis`
│   └── vision/                    # bashcut.vision (plugin.json; Apple Vision faces, text, cutout)
│       └── Sources/
│           ├── Analysis/          # library BashCutVisionAnalysis
│           └── Provider/          # executable `bashcut-vision`
├── Tools/Bench/main.swift         # executable `bashcut-bench`: engine benchmark on real footage
├── Tools/Fixtures/main.swift      # executable `bashcut-fixtures`: writes the synthetic sample movie
│
├── Packages/
│   └── BashCutCore/               # pure-logic package; `swift test` runs without Xcode
│       ├── Package.swift  Package.resolved
│       ├── Sources/
│       │   ├── BashCutProject/    # Project, tracks/items, EditOperation + codec, history, validation,
│       │   │                      # layer rules, diff, review rules, SubRip, timeline-format protocols
│       │   ├── BashCutPlugin/     # bashcut.plugin/1 manifest, catalog, provider resolver, transport,
│       │   │                      # process runner
│       │   ├── BashCutImport/     # legacy edl.json importer
│       │   └── BashCutInterchange/  # OpenTimelineIO exporter
│       └── Tests/
│           ├── BashCutProjectTests/  BashCutPluginTests/
│           ├── BashCutImportTests/   BashCutInterchangeTests/
│           └── BashCutProjectFixtures/  # shared projects and the apply→undo→redo helper
│
├── Tests/                         # one test target per app library and core plugin
│   ├── BashCutEngineTests/        # includes __Snapshots__/ golden frames
│   ├── BashCutStorageTests/  BashCutAutomationTests/  BashCutAgentTests/
│   ├── BashCutPluginsTests/  BashCutServicesTests/  BashCutEditorTests/
│   ├── BashCutAudioAnalysisTests/  BashCutVisionAnalysisTests/
│   └── BashCutTestSupport/        # shared fixtures: generated media, scratch folders, synthetic audio
│
├── Fixtures/
│   ├── make-media.sh              # optional native AVFoundation sample in media/test.mp4
│   └── media/                     # generated, gitignored
│
├── scripts/
│   ├── generate-project.sh        # checks for XcodeGen, generates BashCut.xcodeproj
│   ├── verify.sh                  # build | test | lint | xcode [build|test] | perf
│   ├── run.sh                     # builds, signs and opens build/BashCut.app
│   ├── deploy-testflight.sh       # Mac App Store archive, uploaded to TestFlight
│   ├── build-release.sh           # Developer ID: archive, verify, notarize; zip + dmg (+ pkg) in build/release/
│   ├── create-dmg.sh              # dmg from a signed app (a build-release.sh step, also runnable alone)
│   ├── create-pkg.sh              # pkg from a signed app (likewise)
│   ├── render-app-icon.sh         # AppIcon.appiconset and the README logo, rendered from BashCutLogo
│   ├── update-acknowledgements.py # BashCut/Models/Acknowledgements.swift: licenses shown in the About panel
│   ├── lib/                       # sourced helpers: common.sh (.env, version), signing.sh, notarize.sh
│   └── ci/                        # checks of the scripts themselves (test-script-lib.sh)
│
├── mockups/bashcut-ui.html        # interactive UI mockup (reference only)
│
└── docs/
    ├── README.md                  # documentation index
    ├── guides/                    # automation.md (CLI/MCP commands), plugins.md (plugin API)
    ├── reference/                 # commands.md, project-format.md, project.schema.json, third-party.md
    ├── status/                    # implementation.md, mockup-parity.md
    └── specs/                     # these documents, 00–10
```

Generated and ignored: `.build/`, `build/` (app bundle, `build/logs/`, Xcode derived data), `.swiftpm/`,
`BashCut.xcodeproj/`, `Fixtures/media/`.

### Planned

These appear in earlier drafts of this spec and are not in the repository yet:

- `Fixtures/workspace-mini/` (fake workspace with trimmed real `edl.json`) and `Fixtures/projects/` (sample and
  broken project files).
- A UI test target and a dedicated performance test target. Today `scripts/verify.sh perf` runs the engine tests
  with `BASHCUT_PERF=1`, and real-footage numbers come from `bashcut-bench`.
- `scripts/install-cli.sh` (a `bashcut` shim on `PATH`).
- Finer folders inside `Core/Engine` and `Views/` once those areas grow.

## Targets

`Package.swift` is the single source of targets. `project.yml` declares only what Xcode must own and links the
package's library products. `scripts/verify.sh xcode [build|test]` regenerates the project and builds or tests it.

| Target | Kind | Path | Notes |
|---|---|---|---|
| `BashCut` | executable (product `BashCutApp`) | `BashCut/` | The app; excludes `Core/*` library folders. SwiftTerm is linked here only |
| `BashCutEngine` | library | `BashCut/Core/Engine` | AVFoundation compositor, export, proxies, waveforms |
| `BashCutStorage` | library | `BashCut/Core/Storage` | Project files, creation, monitoring, export history |
| `BashCutAutomation` | library | `BashCut/Core/Automation` | Command specs, registry, socket, wire format, UI actions |
| `BashCutAgent` | library | `BashCut/Core/Agent` | Agent providers, model adapters, sessions, credentials |
| `BashCutPlugins` | library | `BashCut/Core/Plugins` | Capability service and adapters |
| `BashCutServices` | library | `BashCut/Core/Services` | Controllers, job center, export and proxy queues |
| `BashCutCLI` | executable (`bashcut`) | `CLI/` | Embedded in the app bundle |
| `BashCutMCP` | executable (`bashcut-mcp`) | `MCPBridge/` | Embedded in the app bundle |
| `BashCutAudioAnalysis` | library | `Plugins/audio-analysis/Sources/Analysis` | Core plugin audio analysis (loudness, beats, sync, energy) |
| `bashcut-audio-analysis` | executable | `Plugins/audio-analysis/Sources/Provider` | Core plugin provider; copied into `Contents/Resources/Plugins/bashcut.audio-analysis/bin/` |
| `BashCutVisionAnalysis` | library | `Plugins/vision/Sources/Analysis` | Core plugin Vision analysis (faces, text, cutout) |
| `bashcut-vision` | executable | `Plugins/vision/Sources/Provider` | Core plugin provider; copied into `Contents/Resources/Plugins/bashcut.vision/bin/` |
| `bashcut-bench` | executable | `Tools/Bench` | Not part of the app |
| `bashcut-fixtures` | executable | `Tools/Fixtures` | Not part of the app; `Fixtures/make-media.sh` runs it |
| `BashCutTestSupport` | library | `Tests/BashCutTestSupport` | Test-only fixtures |
| `BashCut<Module>Tests` | test | `Tests/` | One per app library |
| `BashCutAudioAnalysisTests`, `BashCutVisionAnalysisTests` | test | `Tests/` | Core plugin tests |
| `BashCutProject`, `BashCutPlugin`, `BashCutImport`, `BashCutInterchange` | library | `Packages/BashCutCore/Sources` | Core package products |
| `BashCutProjectFixtures` | library | `Packages/BashCutCore/Tests` | Test-only fixtures |
| `BashCut<Module>Tests` (core) | test | `Packages/BashCutCore/Tests` | One per core module |

In `project.yml`:

| Xcode target | Type | Notes |
|---|---|---|
| `BashCut` | application | macOS 14.0+, bundle ID `app.bashcut`; embeds `bashcut` and `bashcut-mcp` in `Contents/MacOS` and core plugins in `Contents/Resources/Plugins` |
| `BashCutCLI` | tool | Product name `bashcut` |
| `BashCutMCP` | tool | Product name `bashcut-mcp` |
| `AudioAnalysisProvider` | tool | Product name `bashcut-audio-analysis`; copied into `Contents/Resources/Plugins/bashcut.audio-analysis/bin/` |
| `VisionProvider` | tool | Product name `bashcut-vision`; copied into `Contents/Resources/Plugins/bashcut.vision/bin/` |
| `BashCutTests` | unit-test bundle | Compiles every `Tests/*Tests` folder into one bundle; SwiftPM runs them as per-module targets |

## Plugin bundle and catalog layout

Plugins are discovered in three roots, highest priority first:

```text
<project>/.bashcut/plugins/<plugin-id>/            # project override
~/Library/Application Support/BashCut/Plugins/<plugin-id>/
BashCut.app/Contents/Resources/Plugins/<plugin-id>/ # core plugins (bundled providers)
    ├── plugin.json                                # bashcut.plugin/1 manifest
    └── <entrypoint>                               # executable named by the manifest; called with `rpc`
```

Request outputs live in project-scoped, provider-specific request folders and are validated before they become
project media. Plugin and provider IDs are stable; model files, virtual environments and downloaded dependencies
belong to the plugin, never to the timeline schema. See [plugins.md](../guides/plugins.md).
