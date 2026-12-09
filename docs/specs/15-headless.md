# 15 — Headless BashCut (#753)

**Status: In progress (designed 2026-12-09; owner decisions recorded 2026-12-09, §9).** Phases H0–H3 below are
#755–#758. H0 (offline reads, #755) has landed; H1 (#756) is landing in steps: the session, lock, `bashcut-headless
run`, `--offline` forwarding, `"openIn": "app"`, the project reads and the review reads exist (`plan.check` moves
with `+PlanCut` in H2; headless review has no text contrast, proof windows or contact sheets, which need the app's
still renderer), and so do jobs and export with the §5 approval policy (headless exports run no plugin export steps
or loudness normalization until H2 wires plugins; §8). H2 (#757) exists: `bashcut-headless serve`, `bashcut-mcp --headless` and the shutdown rules, the edit handlers, capability jobs with a headless plugin service, and the knowledge and library reads; `skills.list`/`get`, `project.*` edits, plan cuts, images and `media.import` still need the app. H3 (#758) exists: `bashcut-headless batch` (`HeadlessBatch`, `HeadlessBatchHost`) runs `batch.*` with one project session per item, a `Batch/Runs-headless` store and `batch.run`/`batch.retry` approval, `bashcut --offline batch …` and `project create` forward to it, and `media.import`, `project.format` and `export.chapters` moved into the session (`clip.reframe` followed with #785; its preview grid is app only); plugin actions and `template.brand` steps still need the app. [Implementation status](../status/implementation.md) and the [automation
guide](../guides/automation.md) describe what exists.

## 1. Problem

Every command needs the running app today:

- `bashcut` and `bashcut-mcp` are thin socket clients. They link only `BashCutAutomation` and send every request to
  `automation.sock` (`UnixSocket.swift`, `MCPBridgeClient.swift`); with no app, every call fails as `unavailable`.
- `AutomationController` (`Core/Services`) owns the socket, the `CommandRegistry` and the tokens, but it registers no
  handlers. All handlers are `ProjectDocument` extensions on the MainActor in the app target: the
  `startAutomation()` list in `ProjectDocument+Automation.swift` calls about 60 `register…Commands()` functions,
  spread over 60 of the 108 files in `Core/Document/`.
- The [automation guide](../guides/automation.md) (Batch) says: "there are no headless runs without the app".

The engine half is already headless-ready. `ExportPipeline`, `ExportController`, `JobCenter`, `BatchRunner`,
`ProjectStorage` and the render engine live in the `BashCutServices`, `BashCutEngine` and `BashCutStorage`
libraries, consume immutable `Project` snapshots and import no AppKit (only `ModalCenter` does). What is missing is a
host that owns one project and the command handlers without a `ProjectDocument`.

Goals:

- Read, transcript, captions, review, export and batch work from the CLI and MCP with no app running.
- **One handler per command.** The app and the headless host run the same handler code, so results cannot drift.
- Never let the app and a headless host write the same project at once.
- With no user to click Approve, privileged commands are refused unless something the user configured allows them.

Non-goals: a headless preview, UI commands, dialogs, terminals, chat agents, plugin views, Linux or Windows hosts,
and the agent-side "structured chat mode" (that stays in [05](05-agent-integration.md) §6.2).

## 2. `ProjectSession`: one project, one command set

### 2.1 What it owns

`ProjectSession` is a new `@MainActor @Observable` class in a new `BashCutSession` target (`Core/Session/`). It owns
what a command needs that has nothing to do with windows:

| Moves into `ProjectSession` | From |
|---|---|
| `history: ProjectHistory`, `project`, `commit` / `commitEdit` / `commitUndo` / `commitRedo` / `replaceHistory`, `dryRunEdit` | `ProjectDocument.swift` |
| `fileURL`, the disk baseline, `save` / `autosave` through `ProjectStorage` (expected-disk check kept), the project lock (§4) | `ProjectDocument+Persistence.swift`, `FileSyncController` |
| `jobs: JobCenter`, `exports: ExportController`, `proxies: ProxyQueue`, `lastRender`, `deliveredQC` | `ProjectDocument.swift`, `+Export*.swift` |
| Session-scoped review state: `reviewRounds`, `reviewTranscripts`, `reviewLoudness`, `reviewPicture`, `reviewPluginIssues` | `ProjectDocument.swift`, `+Review*.swift` |
| The `CommandRegistry` hooks it sets today: `currentRevision`, `resolveTrack` | `startAutomation()` |

`ProjectDocument` keeps everything a window needs (selection, playhead, `PreviewController`, `EditorUIState`, dock,
dialogs, plugin views, terminals) and holds a `session`. Its `project` becomes `session.project`; because the
session is `@Observable`, SwiftUI views that read `document.project` keep tracking changes through it. The document
listens to `session.onCommit(before:after:author:label:)` for what only the app does after an edit: rebuild the
preview, fix the selection, mark agent-changed items, emit plugin hook events.

Every edit still goes through `EditOperation` and `Project.applying`; the session is the one place that calls them.

### 2.2 What differs per host: `SessionHost`

Handlers that need something only one host can give ask a protocol, not the document:

```swift
@MainActor public protocol SessionHost: AnyObject {
    var kind: SessionHostKind { get }                   // .app or .headless
    var settings: SessionSettings { get }               // agent switches, default folders; both hosts: the app's defaults
    var plugins: PluginService? { get }                 // capability providers; nil until a phase wires them
    var view: SessionViewState? { get }                 // playhead, selection, selected track; nil headless
    func approve(_ request: PrivilegedRequest, action: @escaping @MainActor () throws -> Void) throws -> ApprovalOutcome
    func checkScope(_ change: ScopeCheck) throws        // #356 scope guard; headless: no attached scope, so a no-op
    func notify(_ message: String)                      // status bar in the app; stderr/debug log headless
}
```

`approve` is where the app shows its approval sheet (today's `queuePrivilegedApproval`) and the headless host
applies the export policy (§5). `view == nil` makes `context.get` return `playhead`, `selection`,
`selectedItems` and `selectedTrack` as `null`, and handlers that default to the playhead or selection require the
argument instead (`invalid_arguments`, naming the missing argument).

### 2.3 Avoiding handler drift

The catalog decides where a command runs, and the registry checks it:

1. **`CommandSpec.hosts`.** A new spec field, `.any` or `.app` (the default). Mode does not say it: `ui.frame` and
   `ui.dialog` are `read` but need the app, and `media.transcribe` is a read that starts a job. A spec flips to
   `.any` in the same PR that moves its handler into the session. `schema.get` and `commands.md` show it, and
   agent instructions mark app-only commands.
2. **One registration function per side.** `ProjectSession.registerCommands(on:)` registers every `.any` handler;
   `ProjectDocument.startAutomation()` calls it first and then registers only `.app` handlers. Handlers take
   `(ProjectSession, CommandArguments, Author?)`, the same shape as today with `ProjectDocument` swapped out.
3. **Registry checks.** `register` asserts the method is not registered twice, which catches the app re-registering
   a moved handler. `CommandRegistry(host:)` refuses an `.app` spec on a headless registry, and a headless request
   for one fails as `host_unsupported` (a new `RPCErrorCategory`, not retryable; its message says to use the app).
4. **Tests.** A new `BashCutSessionTests` target builds a headless session on a generated project and asserts its registry
   handles exactly the `.any` specs. The app's existing `unhandledCommands.isEmpty` assertion still covers the rest.
   Each moved handler gets a test that calls it through the headless registry; app-side tests call the same handler,
   so the outputs match by construction.

Handlers move; they are not copied. No `#if HEADLESS`, no second implementation, no "headless variant" functions.

### 2.4 Target layout

`ProjectSession`, `SessionHost` and the moved handlers live in a new library target, `BashCutSession`
(`BashCut/Core/Session/`, product `BashCutSession`), decided by the owner (§9). It depends on `BashCutServices`,
`BashCutEditor` (plan, review and batch edit helpers), `BashCutAgent` (knowledge and skill reads), `BashCutAutomation`,
`BashCutStorage` and `BashCutProject`. Nothing depends on it except the app target and `bashcut-headless`, so
`BashCutServices` keeps its current dependencies and there is no cycle: Editor and Agent depend only on Core
packages, Engine and Automation. `AutomationController` and `AppServices` stay in Services.

## 3. Commands and entry points

### 3.1 Which commands run headless

There are 250 catalogued commands (105 read, 114 edit, 22 ui, 9 privileged by mode). Headless support grows by
phase:

| Group | Headless | Phase |
|---|---|---|
| Project reads: `project.get`, `timeline.get`, `timeline.changes`, `schema.get`, `project.data`, `project.credits`, `media.list`, `captions.find`, `captions.export`, `transcript.words`, `media.transcript`, `selects.list`, `variants.list` / `variants.diff`, `plan.check` (without `save`), `script.check` | Yes | H0 (pure subset), H1 (all) |
| `context.get` | Yes, with `host: "headless"` and null view fields | H1 |
| Review reads: `review.run`, `review.verify`, `review.coverage`, `review.packet`, `review.measure`, `review.picture`, `review.shots`, `review.sync` | Yes | H1 |
| Jobs: `jobs.status`, `jobs.wait`, `jobs.cancel` | Yes | H1 |
| Export: `export.start` (under §5), `export.status`, `export.history`, `export.otio`, `export.fcpxml` | Yes | H1 |
| Timeline, clip, caption, layer, speed, volume, ramp, motion, text, transition, adjustment edits; `project.*` edits other than switching | Yes | H2 |
| Capability-backed work: `media.transcribe`, `media.analyze`, `captions.generate`, `voice.check`, `media.description`, `media.ocr`, `media.subjects`, `beats.grid`, audio and colour measures | Yes, when the plugin service finds a provider | H2 |
| `batch.run`, `batch.status`, `batch.retry`, `batch.cancel`, `batch.presets` | Yes, in a headless batch host | H3 |
| `project.open`, `project.create`, `project.close`, `edl.import` | No: a headless session is bound to one project; `bashcut --offline project create` is a separate one-shot in H3 | — |
| `ui.*`, `review.window`, `ui.frame(s)`, `export.reveal-output`, `export.cover` / `export.chapters` (dialogs), `checkpoint.request`, `workflow.set-gates`, `run.append`, `library.preview` | No, app only | — |
| `agent.*`, `chat.*`, terminals, `plugins.show-view` / `view` / `view-event` / `set-overlays` | No, app only | — |
| `app.update`, `agent.setup`, `agent.kit-update`, `voice.clone-add`, `voice.clone-remove` | No: privileged with app-level effects; never headless | — |
| Knowledge, skills and library reads: `knowledge.get`, `knowledge.lessons`, `knowledge.prefs`, `knowledge.facts`, `knowledge.claims`, `knowledge.proposals`, `knowledge.history`, `knowledge.verdicts`, `skills.list`, `skills.get`, `library.list`, `library.get`, `library.stats` | Yes, read-only (§9 decision 1) | H2 |
| Knowledge, skills and library writes (`knowledge.*`, `skills.*`, `library.*` edits) and plugin management | No, app only: writes stay in the app | — |

### 3.2 `bashcut --offline` (CLI)

```
bashcut --offline [--project PATH] <group> <command> [arguments]
```

- The project is `--project`, else `BASHCUT_PROJECT`, else `project.bashcut.json` in the working directory
  (`ProjectStorage.projectFile(for:)` rules). None found is `invalid_arguments`.
- **H0** runs a pure read subset inside the CLI process with no engine: `project.get`, `timeline.get` (JSON and
  text), `timeline.changes`, `schema.get`, `media.list`, `captions.find`, `transcript.words`. Each is a static
  function of a `Project` (and the project folder for stored transcripts) in `BashCutAutomation`, beside
  `TimelineSummary`. The app's handler calls the same function in the same PR, so H0 cannot drift either. H0 takes no
  lock and reads the saved file; results carry `"source": "saved-file"`, and when §4's lock file names a live app
  session, `"openIn": "app"` warns that unsaved changes may exist.
- **H1+** forwards every other `.any` command to the headless host as a one-shot:
  `bashcut-headless run --project PATH <method> <params-json>`. The host takes the lock, runs the command, waits for
  every job it started (a one-shot cannot outlive its jobs), saves if it edited, releases the lock, prints the result
  and exits with the same exit status rules as today.
- The CLI keeps linking only `BashCutAutomation`; it finds `bashcut-headless` next to its own executable.

### 3.3 `bashcut-mcp --headless <project>`

```
bashcut-mcp --headless PATH [--allow export.start,export.otio] [--author agent]
```

- `bashcut-mcp` spawns `bashcut-headless serve --project PATH --socket DIR/automation.sock`, where `DIR` is a
  fresh 0700 temporary folder, and passes a fresh session token in the child's environment
  (`BASHCUT_SESSION_TOKEN`). The host registers that token for `--author` (default `agent`).
- From then on the bridge works exactly as today, pointed at that socket: `MCPBridgeClient.call(path:)`, the same
  tool list (filtered to `hosts == .any`) and plugin action tools.
- The host serves as long as the bridge. When stdin closes, the bridge sends the host SIGTERM; if the bridge dies
  without that, the host notices that its parent is gone (`getppid` changes). Either way the host stops accepting
  requests (it removes its socket) and then:
  - **running exports finish** (§9 decision 3): the host keeps the project lock until every export job ends, so the
    output file is complete, and records each job (`job`, `preset`, `output`, `state`, `error`, `finished`) in the
    project's export history (`ExportHistoryStore`) and the run log, where `export.history` and the app's export
    report show it later;
  - other running jobs (transcription, analysis) are cancelled, with a run log line each, because their results
    only matter to the session that asked for them;
  - then it saves, releases the lock and exits.
- A new `--headless` host or the app that meets this finishing host sees the lock (§4); the lock file's body says
  `"state": "finishing-exports"` so the message can say why. No new catalog command is needed.
- **Why a separate host process** instead of linking the session into `bashcut-mcp`: the CLI and MCP stay small,
  fast to start and free of AVFoundation; a crash in rendering cannot take the MCP connection down; and the host
  speaks the existing socket protocol, so the tokens, audit, revision gate and `baseRev: "last"` logic in
  `CommandRegistry` are reused unchanged.

### 3.4 `bashcut-headless`

A new executable product linking `BashCutSession` (and so Services, Engine, Storage, Plugins, Editor, Agent). It is the only binary
that hosts a `ProjectSession` without the app. Subcommands: `serve` (§3.3), `run` (§3.2) and, in H3,
`batch run PIPELINE` (§6). It builds `AppServices` with the AVFoundation engine, a `SessionSettings` read from the
app's defaults domain (§3.5), and an `AutomationController` with its own socket and
audit file (`audit-headless.jsonl`) next to the app's. It is bundled in `BashCut.app/Contents/MacOS/` beside
`bashcut` and `bashcut-mcp`.

### 3.5 Agent settings: the app's defaults

Headless reads the same agent settings as the app (§9 decision 4), from the app's defaults domain (the app's
bundle identifier, read with `UserDefaults(suiteName:)`, so it works from `Contents/MacOS/` and from a development
build), read once at start:

- `allowAgentEdits` / `dangerouslyAllowAgents` (`agentsCanEdit`): when off, edit commands fail with `permission`
  exactly as they do in the app;
- `autoApprovePrivileged` / `dangerouslyAllowAgents` (`agentActionsAutoApproved`): counts as an approval source for
  the methods §5 allows headless, with `policy: "app-settings"` in the audit; §5's output confinement still applies;
- the default projects folder and other agent-facing defaults the moved handlers read through `SessionSettings`.

Headless never writes the app's defaults. A launch flag can only narrow them (`--no-edits`), never widen them; the
`--allow` flag and the project policy (§5) are additional approval sources, not overrides of an edit switch that is
off.

## 4. Project locking

The app and a headless host must never both write a project. Today the only guard is the expected-disk check in
`ProjectStorage.save`, which turns a second writer into `file_conflict` after the fact. The lock prevents it.

- **Lock file:** `session.lock` in the project's cache folder (`.bashcut/` for `project.bashcut.json`,
  `.bashcut-<file>/` otherwise, the same rule as `ProjectStorage.cache`). `ProjectStorage` gets
  `lock(_ url:, holder:) throws -> ProjectLock`.
- **Mechanism:** open the file and `flock(LOCK_EX | LOCK_NB)`, held for the session's lifetime. The kernel releases it
  when the process dies, so there are no stale locks after a crash. The file's JSON body
  (`{host, pid, started, socket?, state}`) is for messages only and never trusted for the decision.
- **Who takes it:** the app, when it opens a project (and drops it on close or switch); `bashcut-headless serve` and
  `run`; each item project of a headless batch while it runs. H0 offline reads do not take it.
- **Headless meets a held lock:** it refuses at once with `file_conflict` and exit status 1: "PATH is open in
  BashCut (pid N); run without --offline/--headless to use the app's session". It does not wait.
- **App meets a held lock:** an alert, "This project is open in a headless BashCut session (pid N)" (with "It is
  finishing an export" when the lock's `state` says so), offering **Open when it finishes** (default) and
  **Cancel** (§9 decision 4). Open when it finishes shows the project as waiting in the Welcome screen, polls the lock
  every second and opens the project as soon as the lock is free; Cancel or opening something else stops the wait.
  The app has no read-only mode, so it never opens a locked project.
- **Limits:** `flock` is advisory and does not work on every network volume. Where the lock call fails with
  `ENOTSUP`, the host logs it and continues; the expected-disk check is still the backstop. Two hosts on two machines
  over a network share are not protected beyond that check.

## 5. Export approval without UI

Privileged commands are approved in the app (the approval sheet, or Settings ▸ auto-approve). Headless has no
sheet. **The default is refuse:** a privileged command fails with `permission` and a message naming how to allow it.
Three things can allow it, all written by the user, not by an agent through a command: the app's auto-approve
setting, which headless reads (§3.5), and the two below.

1. **A launch flag:** `--allow METHOD[,METHOD…]` on `bashcut-mcp --headless`, `bashcut-headless`, or
   `bashcut --offline`. Only `export.start`, `export.otio`, `export.fcpxml` and (H3) `batch.run` / `batch.retry` may be listed;
   `app.update`, `agent.*` and `voice.clone-*` cannot be allowed headless at all.
2. **A per-project policy:** `.bashcut/headless-policy.json`, `{"allow": ["export.start"], "outputs": ["exports/"],
   "overwrite": false}`. The app writes it from a new switch in the Export settings ("Allow headless exports for
   this project"); it is plain JSON so it can also be written by hand. No command writes it.

Rules when an export is allowed:

- Outputs must resolve inside the project folder or a folder listed in `outputs` (relative to the project folder);
  anything else is `permission`. The default `outputs` is the project's export folder.
- `overwrite` must be true in the policy (or `--allow-overwrite` passed) for `export.start --overwrite` to replace
  files. Replaced files still go to the Trash, as in the app.
- The audit log records `export.start.auto-approved` with `policy: "flag" | "project" | "app-settings"`, and the result's `approval`
  is `"approved"`. A refused request is audited as `.denied`.
- Export guards (`checkExportGuards`, draft graphics, empty timeline) and plugin export steps run exactly as in the
  app, because they live in the moved handler.

Threat model: anyone who can run `bashcut-headless` can pass `--allow`, and any agent with shell access can edit
the policy file. The policy prevents accidents and makes intent explicit, like the app's auto-approve switch; it is
not a sandbox. It is no weaker than today, where an agent with shell access can already flip `UserDefaults`.

## 6. Headless batch (H3)

`BatchRunner` already runs through the `BatchHost` protocol; the app's `DocumentBatchHost` switches the one open
document between items. `HeadlessBatchHost` instead opens one `ProjectSession` per item (taking that project's
lock), runs the steps through that session's registry with a batch token, saves, closes it and moves on. Item
projects are created with the same `ProjectCreation` code the app uses. The whole batch is approved by `--allow
batch.run`, a policy or the app's auto-approve setting, which covers its export steps, as the app's single approval does today. Runs are stored
in a separate `Batch/Runs-headless` store (one file per run, with a `.lock` while a process runs it and a `.cancel` file that `batch.cancel` writes from another process) so the app never shows another process's run as its own.

## 7. Phases

Sizes: S ≈ a day, M ≈ a few days, L ≈ a week or more, including tests.

| Phase | Scope | Size | Depends on |
|---|---|---|---|
| **H0** Read-only offline CLI (#755) | `bashcut --offline` for the pure read subset (§3.2), shared static read functions used by app and CLI, `"source": "saved-file"` | S | — |
| **H1** `ProjectSession` + read/export handlers (#756) | `BashCutSession` target, `ProjectSession`, `SessionHost`, app agent defaults (§3.5), `CommandSpec.hosts`, registry checks, `host_unsupported`; project lock in storage, app (with Open when it finishes) and host; `bashcut-headless run`; read, review, jobs and export handlers moved; export policy (§5); `bashcut --offline` forwards to the host | L | H0 |
| **H2** `bashcut-mcp --headless` (#757) | `bashcut-headless serve`, the MCP bridge spawning it, shutdown on stdin close or parent death (exports finish and are recorded, other jobs cancel); edit handlers, capability handlers (plugin service in the host) and read-only knowledge/skills/library handlers moved | M | H1 |
| **H3** Headless batch (#758) | `HeadlessBatchHost`, `bashcut-headless batch run`, `bashcut --offline batch …`, separate run store, `project.create` one-shot | M | H2 |

### 7.1 Handler migration order

Each step is one or more PRs that move a file's handlers from a `ProjectDocument` extension to a `ProjectSession`
extension and flip their specs to `.any`. Files are ordered by how little window state they touch.

1. **H1, core (first PR):** `ProjectDocument.swift` history and commit, `+Persistence`, `+Storage`; `FileSyncController`
   save path; the lock. No spec changes yet.
2. **H1, reads:** `registerReadCommands()` in `+Automation` (context, project, timeline, schema), `+Captions`
   (`transcript.words`, captions reads), `+SourceTranscript`, `+Plan`, `+PlanLines`, `+Selects` (list),
   `+Variants`, `+MediaInventory`, `+MediaDigest`, `+Ledger`.
3. **H1, review:** `+Review`, `+ReviewTiming`, `+ReviewMeasurements`, `+ReviewPacket`, `review.run` from
   `+Automation`.
4. **H1, export:** `+Export`, `+ExportCommand`, `+ExportSteps`, `+JobWait`, the jobs part of `+Capabilities`; the
   approval call becomes `host.approve`.
5. **H2, edits:** `registerEditCommands()` in `+Automation`, `+Layers`, `+Speed`, `+Volume`, `+Ramp`, `+Motion`,
   `+CaptionWords`, `+BatchFixes`, `+Adjustments`, `+TextLines`, `+Backdrop`, `+ItemTransitions`, `+Transitions`,
   `+Reframe`, `+ProjectCommands` (non-switching), `+PlanCut`, `+PlanCutSave`, `+Images`, `+Import` (path arguments
   only; panels stay app-side).
6. **H2, capabilities:** the rest of `+Capabilities`, `+CapabilityTurns`, `+CapabilityReads`, `+MediaAnalysis`,
   `+MediaDescription`, `+MediaStills`, `+TimelineStills`, `+ColorMeasure`, `+MixMeasure`, `+BeatGrid`, `+Vision`,
   `+SpeechRate`, `+VoiceCheck`, `+VoiceTakes`, `+Proxies`.
6b. **H2, knowledge reads:** the read handlers only of `+Knowledge`, `+Skills`, `+LibraryCommands`, `+LibraryItems`
   and `+Library` (`knowledge.*` reads, `skills.list`/`get`, `library.list`/`get`/`stats`). Where a file mixes reads
   and writes, the reads move to a `ProjectSession` extension and the writes stay in the `ProjectDocument` file.
7. **H3:** `+Batch`, `+Packaging`, `BatchRunner` host split.
8. **Stay app-side:** `+UIActions`, `+Dialogs`, `+Preview`, `+Selection`, `+StatusBar`, `+Terminals`,
   `+ChatAgents`, `+PluginViews`, `+PluginActions`, `+PluginHooks`, `+PluginRegistry`, `+PluginSkills`,
   the write handlers of `+Library*`, `+Knowledge` and `+Skills`, `+AgentKit`, `+AppUpdates`, `+BatchWindow`, `+Checkpoint`,
   `+ScopeGuard`, `+VoiceCloneAdd`, `+VoiceClones`, `+VoiceList`, `+Fonts`, `+DebugLog`, `+ToolList`, `+Tools`,
   `+ToolTargets`.

## 8. Things to verify on a real machine

- AVFoundation export (`AVAssetWriter`, `AVAssetReader`) from a non-bundled command-line process with no window
  server session, for example over SSH **(to verify)**.
- Bundled fonts and LUTs in `BashCut/Resources` found by `bashcut-headless` from `Contents/MacOS/`, and from a
  `swift build` products folder in development **(to verify)**.
- Plugin discovery and plugin process launch from the host with the app's plugin folders **(to verify)**.
- `flock` on APFS, on external HFS+/exFAT drives and on SMB shares **(to verify)**.

Recorded while H1 landed (#756):

- AVFoundation export from `bashcut-headless run` in a logged-in Terminal session works: `export.start --allow
  export.start` with a quick draft of generated media wrote the file and `jobs.wait` saw it complete (2026-12-09).
  SSH without a window server session is still **(to verify)**.
- Headless has no plugins yet (H2), so `export.start` runs no plugin export steps and refuses `normalizeAudio`; the
  draft-graphics and draft-audit guards run as in the app.
- The Export settings switch of §5 lives in Settings › General next to Default export preset ("Allow headless
  exports for this project"); it writes `allow: ["export.start", "export.otio"]` and `outputs: ["render/"]`. A
  policy `outputs` entry may also be an absolute path.
- The headless output and overwrite rules apply to every policy, `app-settings` included.

## 9. Decisions

Recorded from the owner after PR #754 (2026-12-09); they replace the open questions of the first draft.

1. **Knowledge, skills and library are read-only headless.** Their reads move to the session in H2 (§3.1, §7.1 step
   6b); every write stays in the app and fails headless with `host_unsupported`.
2. **`ProjectSession` lives in a new `BashCutSession` target**, not in `BashCutServices` (§2.4).
3. **An MCP disconnect does not cut a headless export short.** The export finishes, its file is kept and a job record
   is written to the export history and run log; the host holds the lock until then (§3.3).
4. **Headless reads the app's agent defaults** (§3.5), so edit permission and auto-approve match the app, and **the
   app's locked-project alert offers Open when it finishes** (§4).
