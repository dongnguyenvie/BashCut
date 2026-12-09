# Contributing to BashCut

Read `AGENTS.md`, `docs/specs/README.md` and `docs/status/implementation.md` first. This file covers the
build layout and how to add the common kinds of extension. Each one is **one file plus a test**: write the
conforming type, add it to its registry, and cover it with a test that needs no network, agent CLI or real
footage.

Not everything lives here:

- **Plugins** (out-of-process tools such as transcription, voice or silence detection) go to
  [bashcut-plugins](https://github.com/dongnguyenvie/bashcut-plugins), which is also the registry BashCut installs
  from. The plugin API and capabilities stay in this repo ([Writing plugins](docs/guides/plugins.md),
  [Add a plugin capability](#add-a-plugin-capability)).
- **Agent skills** (how Claude Code and Codex should edit with BashCut) go to
  [bashcut-agent-kit](https://github.com/dongnguyenvie/bashcut-agent-kit). `scripts/run.sh` bundles a checkout
  placed next to this repo (or `$BASHCUT_AGENT_KIT`), and Settings › Agents can point at a checkout you are
  working on, so skill changes can be tried in BashCut's tabs without a rebuild. Commands that agents call
  belong here ([Add a command](#add-a-command-cli-mcp-and-agent-instructions)).

## Build and verify

`Package.swift` is the single source of targets. `project.yml` (XcodeGen) only declares the app bundle, the
embedded `bashcut` / `bashcut-mcp` tools and one test bundle, and links the package's library products.
A new source file in an existing module needs no build change; a new module is a target (and, if the app
uses it, a library product) in `Package.swift` plus a `package: BashCut` dependency in `project.yml`.
A new or upgraded third-party package also needs `scripts/update-acknowledgements.py`, which regenerates the
license texts in the About panel (see [third-party dependencies](docs/reference/third-party.md)).

```bash
scripts/verify.sh build          # swift build
scripts/verify.sh test           # app module tests, then Packages/BashCutCore tests
scripts/verify.sh lint           # SwiftLint --strict (the lint authority)
scripts/verify.sh xcode build    # regenerate BashCut.xcodeproj and build it (also: xcode test)
scripts/run.sh                   # build, sign and open build/BashCut.app
Fixtures/make-media.sh           # once: generates Fixtures/media/test.mp4 (ffmpeg) for engine tests
scripts/sample-project.py        # sample project with every timeline case, built and checked through the CLI
```

Every pull request and push to `main` runs the cheap Linux checks in `.github/workflows/checks.yml`:
`git diff --check`, `actionlint`, `shellcheck` on `scripts/**/*.sh` (settings in `.shellcheckrc`),
`scripts/check-string-catalog.py` and `scripts/changelog.py check`. Run the same before pushing with
`brew install shellcheck actionlint`. Building and testing stay in `scripts/verify.sh` (the manual
`ci.yml` workflow runs it on macOS).

To try a change by hand, open the [sample project](docs/guides/sample-project.md): it has linked clips, a LUT,
freeze frame, speed, a gap, a transition, picture in picture, captions, locked/hidden/muted layers, voiceover,
music with a beat grid and ducking, SFX and sections. `scripts/sample-project.py` also runs as an end-to-end
check; when you add something the timeline shows, add it there too.

### Logs

Everything logs through `DebugLog` under subsystem `app.bashcut`, in the categories of `LogCategory` (`app`, `ui`,
`project`, `edit`, `import`, `export`, `engine`, `review`, `plugins`, `agent`, `batch`, `automation`, `storage`,
`library`, `cli`, `mcp`). Failures use `DebugLog.error` / `DebugLog.fault`, which stay in the unified log in Release
builds; paths and user text go in `detail:` or the error, which are private. Collect them with:

```bash
log show --last 1h --info --predicate 'subsystem == "app.bashcut"'          # everything
log show --last 1h --predicate 'subsystem == "app.bashcut" AND category == "export" AND messageType >= error'
```

Private values print as `<private>` unless the log is read on the same Mac with
`sudo log config --mode "private_data:on"` while reproducing. The debug-only file log is
`~/Library/Logs/BashCut/debug.log` (`BASHCUT_DEBUG_LOG=1` turns it on in Release).

### Releases

Release scripts read the Apple account from `.env` (git-ignored; copy `.env.example`). Never put the team ID,
Apple ID or passwords in tracked files.

```bash
scripts/deploy-testflight.sh     # archive for the Mac App Store and upload to TestFlight
scripts/build-release.sh         # Developer ID: notarized zip + dmg (--pkg for a pkg) in build/release/
scripts/create-dmg.sh <app>      # one step of build-release.sh, runnable alone (also create-pkg.sh)
```

Before tagging a version, fold the changelog fragments into `CHANGELOG.md` and commit the result, so the tag
points at a changelog that lists the release:

```bash
scripts/changelog.py release 0.0.26   # moves changelog.d/*.md to the top of [Unreleased], deletes them
git add CHANGELOG.md changelog.d && git commit -m "chore: changelog for 0.0.26"
```

`scripts/build-release.sh` warns while fragments are still waiting.

Shared shell helpers live in `scripts/lib/` (sourced, never run); `scripts/ci/test-script-lib.sh` tests them under
the system bash 3.2 and runs in `scripts/verify.sh test`.

Each run writes its full log to `build/logs/` and prints one PASS/FAIL line.

| Module | Sources | Tests |
|---|---|---|
| `BashCutProject`, `BashCutPlugin`, `BashCutImport`, `BashCutInterchange` | `Packages/BashCutCore/Sources/<Module>` | `Packages/BashCutCore/Tests/<Module>Tests` |
| `BashCutEngine`, `BashCutStorage`, `BashCutAgent`, `BashCutAutomation`, `BashCutPlugins`, `BashCutServices`, `BashCutEditor` | `BashCut/Core/<Folder>` | `Tests/<Module>Tests` |
| App (views, `ProjectDocument`) | `BashCut/` | via the library modules it calls |

Module names follow their folders (`BashCut/Core/Services` is `BashCutServices`); a new library changes
`Package.swift` and `project.yml` together.

Where a test goes:

| What the change touches | Put the logic in | Test it in |
|---|---|---|
| Project model, edit operations, validation, review rules | `BashCutProject` | `Packages/BashCutCore/Tests/BashCutProjectTests` |
| Rendering, audio, preview frames | `BashCutEngine` | `Tests/BashCutEngineTests` |
| What a document command does to the project (parsing its arguments, the edit or result it builds) | `BashCutEditor`, as a function of the arguments and the project | `Tests/BashCutEditorTests` |
| Command catalog, wire format, CLI parsing | `BashCutAutomation` | `Tests/BashCutAutomationTests` |
| Jobs, export queue, preview controller, settings | `BashCutServices` | `Tests/BashCutServicesTests` |
| A `ProjectDocument` handler | keep only state, async work and the commit in `BashCut/Core/Document`; move the rest to `BashCutEditor` | the moved part, in `Tests/BashCutEditorTests` |
| A view | `BashCut/Views` | its model's module (UI is checked by hand and `scripts/verify.sh xcode test`) |

Shared fixtures: `Tests/BashCutTestSupport` (`TestFixtures.mediaRoot`, `requireVideo()`,
`temporaryDirectory()`, `writeTone()`) and `Packages/BashCutCore/Tests/BashCutProjectFixtures`
(`ProjectFixtures.twoClips()`, `linkedPair()`, `undoRedo(_:on:)`).

Rules that every change keeps:

- Edits go through `EditOperation` and `Project.applying`; a new operation case also gets a codec sample in
  `EditOperationCodecTests.samples` and a round trip in `UndoRedoRoundTripTests` (a test fails until it has).
- Every UI action and dialog is reachable from the CLI/MCP (see "Add a command" below).
- English code and docs; user-facing strings go in `BashCut/Resources/Localizable.xcstrings` with English and
  Vietnamese (`scripts/check-string-catalog.py` fails on a missing `vi` string or mismatched `%@`/`%lld`
  arguments; `scripts/verify.sh test` and CI run it). Info.plist strings go in both `InfoPlist.strings`.
- Conventional Commits; record a meaningful change as a fragment, `changelog.d/<short-slug>.md`, holding its one
  CHANGELOG bullet (`- **Headline.** Details`, continuation lines indented two spaces). Do not edit `CHANGELOG.md`
  itself: every branch editing its top conflicted with every other. `scripts/changelog.py check` validates the
  fragments (CI and `scripts/verify.sh test` run it).

## Add an agent provider (terminal program)

`BashCut/Core/Agent/<Name>AgentProvider.swift`, registered in `AgentProviders.all`:

```swift
import BashCutProject
import Foundation

/// Example CLI agent; resumes with `--resume <id>`.
public struct ExampleAgentProvider: AgentProvider {
    public init() {}
    public let id: AgentProviderID = "example"
    public let title = "Example"
    public let command = "example"
    public let author = Author.agent
    public let environmentAllowlist = ["EXAMPLE_*"]
    public let sessionFolder: String? = ".example/sessions"

    public func commandLine(for request: AgentLaunchRequest) throws -> AgentCommandLine {
        var arguments = ["--mcp", request.mcpExecutable]
        if !request.resumeID.isEmpty { arguments += ["--resume", request.resumeID] }
        return AgentCommandLine(arguments: arguments)
    }
}
```

Test in `Tests/BashCutAgentTests` with `AgentLaunch.make(provider:…)`: the arguments, that only allowlisted
variables reach the environment, and the session folder.

## Add a command (CLI, MCP and agent instructions)

1. A `CommandSpec` in `BashCut/Core/Automation/CommandCatalog.swift`, in the group that matches its mode.
   The spec drives validation, the CLI parser, the MCP tool and the agent instructions:

   ```swift
   CommandSpec(
       "markers.list", .read, "List section markers with their frames.",
       parameters: [CommandParameter("from", .integer, "First frame", minimum: 0, cli: .option("from"))]),
   ```

2. A handler next to the related ones in `BashCut/Core/Document/ProjectDocument+*.swift`. Use `handle` for
   reads and `handleAuthored` for edits (it requires a session token). Share the code with the UI; never
   duplicate an edit path:

   ```swift
   handle("markers.list") { document, arguments, _ in
       let from = arguments.optionalInt("from") ?? 0
       return .array(document.project.sectionMarkers.filter { $0.at >= from }.map { .object($0.fields) })
   }
   ```

3. Tests: `Tests/BashCutAutomationTests/CommandSpecTests.swift` checks every spec has a valid schema and CLI
   form; add a parsing case if the command has unusual parameters. Debug builds assert every spec has a
   handler at launch.
4. Run `scripts/update-commands.sh` to regenerate `docs/reference/commands.md` (`CommandReferenceTests` fails
   until you do). Explain new concepts in `docs/guides/automation.md`; add the command to the design tables in
   `docs/specs/05-agent-integration.md` only when it is a new area.

A new button, menu item or shortcut is a `UIAction` case (ID, title, shortcuts) in
`BashCut/Core/Automation/UIAction.swift`, handled in `ProjectDocument+UIActions.swift` and bound in the view
with `.action(_:in:)`; `ui action <id>` then runs it with no extra command. A new dialog goes through
`ModalCenter` (alerts and panels) or `ProjectDocument.openSheets()` (sheets) so `ui dialog` / `ui respond`
can answer it.

## Add a plugin capability

`BashCut/Core/Plugins/Capabilities/<Name>Capability.swift`. `CapabilityService.run` resolves the provider,
creates the request folder, calls the transport and attaches provenance; the adapter only builds parameters
and validates the result:

```swift
import BashCutPlugin
import BashCutProject
import Foundation

/// `video.scenes`: cut points detected in a media file.
public struct SceneDetectionCapability: CapabilityAdapter {
    public static let capability = "video.scenes"
    public let mediaURL: URL

    public init(mediaURL: URL) { self.mediaURL = mediaURL }

    public func validate() throws {
        guard FileManager.default.fileExists(atPath: mediaURL.path) else {
            throw PluginError.invalid("Scene detection source is unavailable")
        }
    }

    public func params(outputDirectory: URL?) -> JSONValue { .object(["mediaPath": .string(mediaURL.path)]) }

    public func output(from result: JSONValue, context: CapabilityContext) async throws -> [Double] {
        let values = result.object["cutsSeconds"]?.array ?? []
        let cuts = values.compactMap(\.double)
        guard cuts.count == values.count, cuts.allSatisfy({ $0.isFinite && $0 >= 0 }) else {
            throw PluginError.invalid("Scene plugin returned invalid cutsSeconds")
        }
        return cuts
    }
}
```

Call it from the app with `try await plugins.service.run(SceneDetectionCapability(mediaURL: url),
preferredProvider: nil, projectRoot: root)` (see `ProjectDocument+Capabilities.swift`). Test in `Tests/BashCutPluginsTests/CapabilityServiceTests.swift` with a fake
`PluginTransport` (valid result, invalid result, missing input). If agents should run it, add a `.job`
command as above.

## Add a timeline format

An exporter or importer in `Packages/BashCutCore/Sources/BashCutInterchange` (or `BashCutImport`), listed in
`TimelineFormats.exporters` / `.importers` (`BashCut/Core/Services/TimelineFormats.swift`):

```swift
import BashCutProject
import Foundation

/// Section markers as a CSV chapter list.
public struct ChapterCSVExporter: TimelineExporter {
    public let id = "chapters"
    public let title = "Chapter list"
    public let fileExtension = "csv"

    public init() {}

    public func data(for project: Project) throws -> Data {
        let rows = project.sectionMarkers.map { "\(Double($0.at) / project.fps.value),\($0.label)" }
        return Data((["seconds,label"] + rows).joined(separator: "\n").utf8)
    }
}
```

An importer returns a `TimelineImport` (new project, counts of what the source had next to what was
imported, warnings); the import report sheet and `edl import`-style results come from it. Test in
`Packages/BashCutCore/Tests/BashCutInterchangeTests` with an in-memory project or a small fixture string.
