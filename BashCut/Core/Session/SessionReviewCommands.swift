@preconcurrency import AVFoundation
import BashCutAutomation
import BashCutEditor
import BashCutEngine
import BashCutProject
import Foundation

/// The review reads both hosts run (spec 15 §2.3): `review.run`, `.measure`, `.picture`, `.verify`, `.packet`,
/// `.shots`, `.sync`, `.coverage` and `script.check`. `review.compare`, `review.accept` and `platforms.get` stay
/// in the app for now.
extension ProjectSession {
    func registerReviewCommands(_ commands: inout SessionCommands) {
        commands.handle("review.run") { session, arguments, author in
            try await session.runReview(arguments, author: author ?? .user)
        }
        commands.handle("review.measure") { session, arguments, author in
            guard let author else { throw RPCFailure(-32001, "A live agent session token is required") }
            return try session.startReviewMeasure(
                author: author, picture: arguments.optionalBool("picture") ?? true,
                plugins: arguments.optionalBool("plugins") ?? true)
        }
        commands.handle("review.picture") { session, arguments, _ in
            await session.restoreReviewMeasurements()
            guard let picture = session.reviewPicture else {
                throw RPCFailure(-32602, "No picture measurement yet: run review measure first")
            }
            return picture.json(
                for: session.project, from: arguments.optionalInt("from") ?? 0, to: arguments.optionalInt("to"),
                samples: arguments.optionalBool("samples") ?? true, cuts: arguments.optionalBool("cuts") ?? true)
        }
        commands.handle("review.verify") { session, arguments, _ in try await session.verifyReviewIssue(arguments) }
        commands.handle("review.packet") { session, arguments, _ in try await session.reviewPacket(arguments) }
        commands.handle("review.shots") { session, arguments, _ in try await session.reviewShots(arguments) }
        commands.handle("review.sync") { session, arguments, _ in try await session.reviewSync(arguments) }
        commands.handle("review.coverage") { session, _, _ in PlanCoverage.coverage(session.project) }
        commands.handle("script.check") { session, arguments, _ in try await session.scriptCheck(arguments) }
    }

    /// `review.shots`: the shots and cuts on Main as a sequence, or a source file's measured shots.
    func reviewShots(_ arguments: CommandArguments) async throws -> JSONValue {
        await restoreReviewMeasurements()
        guard let mediaID = arguments.optionalString("media") else {
            return ReviewShots.json(
                project, picture: reviewPicture, summary: arguments.bool("summary"), range: try arguments.frameRange())
        }
        let (_, record) = try storedAnalysis(mediaID)
        guard let record, record.picture != nil, let media = project.media.first(where: { $0.id == mediaID })
        else { throw RPCFailure(-32602, "Media \(mediaID) has no picture measurement: run media analyze first") }
        return ReviewShots.json(media: media, record: record, minScore: arguments.optionalDouble("minScore") ?? 0.1)
    }

    /// `review.sync`: cuts, text and sound effects against the beat grid and the words, and with `rendered` the last
    /// export's sound against the timeline's mix.
    func reviewSync(_ arguments: CommandArguments) async throws -> JSONValue {
        let (kinds, impacts) = try ReviewEdit.syncEvents(arguments.optionalString("events"))
        let (words, source) = await syncWords()
        var result = ReviewSync.json(project, words: words, kinds: kinds, bins: arguments.bool("bins")).object
        result["wordSource"] = .string(source)
        if impacts {
            let window = arguments.optionalInt("impactFrames") ?? 12
            result["impacts"] = ReviewImpacts.impactsJSON(project, window: window, beatStrengths: timelineBeatStrengths())
        }
        if kinds.contains(.sfx) {
            let gap = min(30, max(0.1, arguments.optionalDouble("runGapSeconds") ?? 2))
            result["sfxRuns"] = ReviewImpacts.sfxRunsJSON(project, gapSeconds: gap)
        }
        if arguments.bool("rendered") { result["rendered"] = try await renderDrift() }
        return .object(result)
    }

    /// `script.check`: the script's beats (or one text) against the words heard on the timeline.
    func scriptCheck(_ arguments: CommandArguments) async throws -> JSONValue {
        var beats = try arguments.values["beats"]?.array.map { beat -> [String: JSONValue] in
            guard case .object(let fields) = beat, fields["text"]?.string != nil else {
                throw RPCFailure(-32602, "Each beat is an object with text")
            }
            return fields
        }
        if beats == nil, let text = arguments.optionalString("text") { beats = [["id": .string("script"), "text": .string(text)]] }
        let (words, source) = await syncWords()
        var result = PlanCoverage.scriptCheck(project, words: words, beats: beats).object
        result["wordSource"] = .string(source)
        return .object(result)
    }

    /// The last export's sound against the timeline's mix, as the preview built it (or as built here headless).
    func renderDrift() async throws -> JSONValue {
        guard let render = lastRender, FileManager.default.fileExists(atPath: render.url.path) else {
            throw RPCFailure(-32602, "No export of this session to measure: export first")
        }
        guard render.revision == project.revision else {
            throw RPCFailure(-32602, "The last export shows revision \(render.revision), not \(project.revision): export again")
        }
        let snapshot: CompositionSnapshot
        if let built = try await host?.previewBuild() {
            snapshot = built
        } else {
            guard let root = projectRoot else { throw RPCFailure(-32602, "Open a saved project first") }
            snapshot = try await engine.build(project, root: root, workspace: workspace, purpose: .preview)
        }
        let rendered = AVURLAsset(url: render.url)
        guard let timeline = try await RenderDrift.envelope(snapshot.composition, mix: snapshot.audioMix),
            let file = try await RenderDrift.envelope(rendered, mix: nil)
        else { return .object(["sound": .bool(false)]) }
        var result = RenderDrift.json(
            RenderDrift.windows(reference: timeline, rendered: file), renderedSeconds: Double(file.count) / 100,
            timelineSeconds: Double(timeline.count) / 100
        ).object
        result["path"] = .string(render.url.path)
        return .object(result)
    }
}
