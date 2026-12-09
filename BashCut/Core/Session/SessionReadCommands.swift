import BashCutAutomation
import BashCutProject
import Foundation

/// Project reads both hosts run (spec 15 §7.1 step 2): context, project, timeline, schema, media list, captions and
/// transcript reads. The pure ones are `ProjectReads` functions, the same ones `bashcut --offline` runs (#755).
extension ProjectSession {
    func registerReadCommands(_ commands: inout SessionCommands) {
        commands.handle("context.get") { session, _, _ in await session.context() }
        commands.handle("project.get") { session, _, _ in ProjectReads.project(session.project) }
        commands.handle("timeline.get") { session, arguments, _ in ProjectReads.timeline(session.project, arguments) }
        commands.handle("timeline.changes") { session, arguments, _ in
            try ProjectReads.changes(session.history, arguments)
        }
        commands.handle("schema.get") { _, _, _ in ProjectReads.schema }
        commands.handle("media.list") { session, arguments, _ in await session.mediaList(analysis: arguments.bool("analysis")) }
        registerTranscriptReads(&commands)
        registerProjectReads(&commands)
        registerMediaInventoryReads(&commands)
        registerReviewCommands(&commands)
        registerExportCommands(&commands)
    }

    /// `context.get`: where the project stands. The host adds what only it knows (playhead, selection, agent scope);
    /// a headless host reports those as null.
    func context() async -> JSONValue {
        var fields: [String: JSONValue] = [
            "host": .string((host?.kind ?? .headless).rawValue),
            "project": fileURL.map { .string($0.path) } ?? .null,
            "rev": .integer(project.revision), "dirty": .bool(dirty), "conflict": .bool(conflict),
            "saving": .bool(saving), "analysis": await analysisReadiness(),
            "plan": ProjectPlan.summary(project), "contentLanguage": project["contentLanguage"] ?? .null,
            "recentFailures": registry.recentFailures(token: CommandCaller.token),
        ]
        for (key, value) in await host?.contextFields() ?? [:] { fields[key] = value }
        return .object(fields)
    }

    /// `media.list`: each media's row; with `analysis`, what is measured, transcribed and described.
    func mediaList(analysis: Bool) async -> JSONValue {
        guard analysis else { return ProjectReads.mediaList(project) { self.proxyState($0).rawValue } }
        var list: [JSONValue] = []
        for media in project.media {
            var fields = ProjectReads.mediaRow(media, proxy: proxyState(media).rawValue)
            fields["analysis"] = mediaAnalysisOverview(media)
            fields["transcript"] = await mediaTranscriptOverview(media)
            // Shots stay out of the list; media.description reads them.
            if fields["description"] != nil { fields["description"] = mediaDescriptionCoverage(media) }
            list.append(.object(fields))
        }
        return .array(list)
    }

    private func registerTranscriptReads(_ commands: inout SessionCommands) {
        commands.handle("captions.export") { session, arguments, _ in
            switch arguments.optionalString("as") ?? "srt" {
            case "json": return TimelineTranscript.captionsJSON(session.project)
            case "text": return .string(TimelineTranscript.captionsText(session.project))
            default: return .string(try SubRip.encode(session.project))
            }
        }
        commands.handle("transcript.words") { session, arguments, _ in
            let transcripts = arguments.bool("heard")
                ? await session.heardTranscripts(media: arguments.optionalString("media")) : [:]
            return ProjectReads.transcriptWords(session.project, arguments, transcripts: transcripts)
        }
        commands.handle("captions.find") { session, arguments, _ in
            await session.findSpoken(try arguments.string("text"))
        }
        commands.handle("media.resolve-range") { session, arguments, _ in try await session.resolveRange(arguments) }
        commands.handle("media.transcript") { session, arguments, _ in try await session.mediaTranscript(arguments) }
    }

    /// `media.transcript`: one media's stored transcript as phrases, words, text or JSON, whole or in windows.
    func mediaTranscript(_ arguments: CommandArguments) async throws -> JSONValue {
        let mediaID = try arguments.string("media")
        guard let (transcript, moved) = try await clampedTranscript(mediaID) else {
            throw RPCFailure(-32602, "Media \(mediaID) has no transcript: run media transcribe --media \(mediaID) first")
        }
        let format = SourceTranscript.Format(rawValue: arguments.optionalString("as") ?? "phrases") ?? .phrases
        if let ranges = arguments.optionalString("ranges") {
            return try Self.transcriptWindows(transcript, media: mediaID, format: format, ranges: ranges)
        }
        let from = arguments.optionalDouble("from") ?? 0, to = arguments.optionalDouble("to")
        if let to, to <= from { throw RPCFailure(-32602, "to must be after from") }
        guard case .object(var result) = transcript.json(format, from: from, to: to) else {
            return transcript.json(format, from: from, to: to)
        }
        result["media"] = .string(mediaID)
        result["wordsKeptOutOfSilences"] = .integer(moved)
        if format == .phrases {
            // words and phrases above are counts (B8).
            result["wordListHint"] = .string("words and phrases are counts; --as words (or json) lists every word with its times")
        }
        return .object(result)
    }

    /// `media.transcript --ranges A:B,C:D`: several windows of one transcript in one call.
    static func transcriptWindows(
        _ transcript: SourceTranscript, media: String, format: SourceTranscript.Format, ranges: String
    ) throws -> JSONValue {
        let windows = try ranges.split(separator: ",").map { part -> (Double, Double) in
            let bounds = part.split(whereSeparator: { $0 == ":" || $0 == "-" || $0 == "–" })
                .compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            guard bounds.count == 2, bounds[0] >= 0, bounds[1] > bounds[0] else {
                throw RPCFailure(-32602, "ranges must be A:B,C:D with A < B in source seconds; got \(part)")
            }
            return (bounds[0], bounds[1])
        }
        guard !windows.isEmpty, windows.count <= 50 else { throw RPCFailure(-32602, "ranges takes 1 to 50 windows") }
        let label = { (window: (Double, Double)) in String(format: "%g–%g s", window.0, window.1) }
        if format == .text {
            return .string(windows.map { window in
                "== \(label(window))\n" + (transcript.json(.text, from: window.0, to: window.1).string ?? "")
            }.joined(separator: "\n"))
        }
        return .object([
            "media": .string(media),
            "ranges": .array(windows.map { transcript.json(format, from: $0.0, to: $0.1) }),
        ])
    }

    /// `transcript.words --heard`: stored transcripts of the media the timeline plays, mapped through the clips.
    public func heardWords(from: Int, to: Int?, media: String?) async -> JSONValue {
        ProjectReads.heardWords(
            project, transcripts: await heardTranscripts(media: media), from: from, to: to, media: media)
    }

    /// `media.resolve-range` (P1-D7): a quote, word indices or rough times in the media's stored transcript → word
    /// edges with flags and boundaries. Several equal matches: the first, with the others listed in order.
    func resolveRange(_ arguments: CommandArguments) async throws -> JSONValue {
        let mediaID = try arguments.string("media")
        guard let media = project.media.first(where: { $0.id == mediaID }) else { throw RPCFailure(-32602, "Unknown media \(mediaID)") }
        guard let transcript = try await storedTranscript(mediaID) else {
            throw RPCFailure(-32602, "\(mediaID) has no transcript yet: media transcribe first")
        }
        let words = transcript.words.filter { $0.event == nil }
        do {
            if let quote = arguments.optionalString("quote") {
                let found = QuoteRange.find(quote, in: words)
                guard let best = found.first else { throw RPCFailure(-32602, "The quote was not found in \(mediaID)'s transcript") }
                var row = try QuoteRange.json(
                    transcript, media: media, first: best.first, last: best.last, matches: found.count).object
                row["matched"] = .number(Double(best.matched) / Double(max(1, best.last - best.first + 1)))
                row["alternatives"] = .array(found.dropFirst().map { match in
                    .object(["first": .integer(match.first), "last": .integer(match.last), "from": .number(words[match.first].start)])
                })
                return .object(row)
            }
            if let span = arguments.optionalString("words") {
                let parts = span.split(separator: "-").compactMap { Int($0) }
                guard parts.count == 2 else { throw RPCFailure(-32602, "words is FIRST-LAST, such as 12-30") }
                return try QuoteRange.json(transcript, media: media, first: parts[0], last: parts[1])
            }
            return try QuoteRange.json(
                transcript, media: media, from: arguments.optionalDouble("from"), to: arguments.optionalDouble("to"))
        } catch let error as ProjectError {
            throw RPCFailure.invalid(error)
        }
    }

    /// `captions.find`: where words are said on the timeline, in order (heard words, else caption words).
    public func findSpoken(_ text: String) async -> JSONValue {
        ProjectReads.findSpoken(text, in: project, transcripts: await heardTranscripts(media: nil))
    }
}
