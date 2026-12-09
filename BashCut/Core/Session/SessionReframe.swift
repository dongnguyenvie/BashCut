import BashCutAutomation
import BashCutPlugins
import BashCutProject
import Foundation

/// `clip.reframe` (P3-J1, #785), in the app and headless: a crop to the subject from the face boxes stored per source
/// file (measured first with a `vision.faces` provider when missing). `subjectBySpeaker` cuts to whoever speaks,
/// from transcript speaker labels heard on the timeline (the word→frame mapping of `transcript.cut`) or passed spans.
extension ProjectSession {
    func registerReframeCommands(_ commands: inout SessionCommands) {
        commands.handleAuthored("clip.reframe") { session, arguments, author in
            try await session.startReframe(arguments, author: author)
        }
    }

    /// Adds a `media.subjects` result to what is stored for the file; returns the stored whole.
    @discardableResult
    public func storeSubjects(_ generated: GeneratedVision, url: URL, root: URL) throws -> MediaSubjects {
        let key = try Self.subjectsKey(url)
        let measured = MediaSubjects(json: .object([
            "step": .number(generated.step), "frames": .array(generated.frames),
            "provider": .object(generated.provenance.json),
        ]))
        let stored = ProjectCache.record(JSONValue.self, .subjects, key: key, projectRoot: root)
            .flatMap { $0.object["key"]?.string == key ? MediaSubjects(json: $0) : nil }
        let merged = stored?.merging(measured) ?? measured
        var record = merged.json.object
        record["key"] = .string(key)
        record["version"] = .integer(1)
        try ProjectCache.store(JSONValue.object(record), .subjects, key: key, projectRoot: root)
        return merged
    }

    static func reframeOptions(_ arguments: CommandArguments) throws -> SubjectReframe.Options {
        var options = SubjectReframe.Options()
        if let mode = arguments.optionalString("mode").flatMap(SubjectReframe.Mode.init(rawValue:)) { options.mode = mode }
        if let subject = arguments.optionalString("subject").flatMap(SubjectReframe.Subject.init(rawValue:)) {
            options.subject = subject
        }
        if let fallback = arguments.optionalString("fallback").flatMap(SubjectReframe.Fallback.init(rawValue:)) {
            options.fallback = fallback
        }
        let numbers: [(String, WritableKeyPath<SubjectReframe.Options, Double>)] = [
            ("minConfidence", \.minConfidence), ("zoom", \.zoom),
            ("gate", \.gate), ("minSubjectShare", \.minSubjectShare), ("drift", \.drift),
            ("minHold", \.minHoldSeconds), ("smooth", \.smoothSeconds),
        ]
        for (name, path) in numbers { if let value = arguments.optionalDouble(name) { options[keyPath: path] = value } }
        if let anchor = arguments.optionalString("anchor") {
            let parts = anchor.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            guard parts.count == 2, parts.allSatisfy({ (0...1).contains($0) }) else {
                throw RPCFailure(-32602, "anchor must be x,y with each share in 0…1")
            }
            (options.anchorX, options.anchorY) = (parts[0], parts[1])
        }
        return options
    }

    /// `subjectBySpeaker`: the speaker→subject mapping and the turns, passed (`spans`) or from the speaker labels of
    /// heard transcript words (`speakerMedia` keeps one media); nil without it.
    private func speakerCut(_ arguments: CommandArguments) async throws -> SubjectReframe.SpeakerCut? {
        guard arguments.bool("subjectBySpeaker") else { return nil }
        guard let mapping = arguments.optionalString("speakers") else {
            throw RPCFailure(-32602, "subjectBySpeaker needs speakers, the subject of each speaker (A=left,B=right)")
        }
        let subjects = try SubjectReframe.parseSubjects(mapping)
        if let spans = arguments.optionalString("spans") {
            return SubjectReframe.SpeakerCut(spans: try SubjectReframe.parseSpans(spans), subjects: subjects)
        }
        let media = arguments.optionalString("speakerMedia")
        let words = TimelineTranscript.heardWords(project, transcripts: await heardTranscripts(media: media), media: media)
        let spans = SubjectReframe.speakerSpans(words)
        guard !spans.isEmpty else {
            throw RPCFailure(-32602, "No heard transcript word has a speaker label; transcribe with a provider that "
                + "labels speakers, or pass spans")
        }
        return SubjectReframe.SpeakerCut(spans: spans, subjects: subjects)
    }

    private func startReframe(_ arguments: CommandArguments, author: Author) async throws -> JSONValue {
        let base = try arguments.int("baseRev")
        guard let id = arguments.optionalString("item") ?? selectedID,
            let track = project.tracks.first(where: { $0.items.contains { $0.id == id } }), track.kind == TrackKind.video,
            let item = track.items.first(where: { $0.id == id }), let mediaID = item.mediaID,
            let media = project.media.first(where: { $0.id == mediaID })
        else { throw RPCFailure(-32602, "Give a video clip or image to reframe (or select one)") }
        guard media.width != nil, media.height != nil else {
            throw RPCFailure(-32602, "The size of media \(mediaID) is unknown")
        }
        var options = try Self.reframeOptions(arguments)
        let speakers = try await speakerCut(arguments)
        if speakers != nil { options.mode = .cut }
        let step = arguments.optionalDouble("step") ?? 0.5
        let provider = arguments.optionalString("provider")
        let remeasure = arguments.bool("measure")
        let (root, _, url) = try analysisSource(mediaID)
        let range = SubjectReframe.sourceRange(item, media: media, project: project)
        return try await startCapabilityJob("clip.reframe", author: author, arguments: arguments) { session in
            var subjects = remeasure ? nil : session.storedSubjects(mediaID)
            let tolerance = max(step, subjects?.step ?? step)
            let covered = subjects.map { stored in
                let inside = stored.samples(from: range.lowerBound - tolerance, to: range.upperBound + tolerance)
                guard let first = inside.first, let last = inside.last else { return false }
                return media.isImage || (first.seconds <= range.lowerBound + tolerance && last.seconds >= range.upperBound - tolerance)
            } ?? false
            var measured = false
            if !covered {
                let sampling = VisionSampling(
                    mediaURL: url, step: step, fromSeconds: media.isImage ? nil : max(0, range.lowerBound - step / 2),
                    toSeconds: media.isImage ? nil : range.upperBound + step / 2)
                let service = try session.capabilityService()
                let generated = try await session.runningCapability(FacesCapability.capability) {
                    try await service.detectSubjects(
                        sampling, preferredProvider: provider ?? session.project.preferredProvider(for: FacesCapability.capability),
                        projectRoot: root)
                }
                subjects = try session.storeSubjects(generated, url: url, root: root)
                measured = true
            }
            guard let current = session.project.tracks.flatMap(\.items).first(where: { $0.id == id }) else {
                throw RPCFailure(-32602, "Item \(id) is gone")
            }
            let plan: SubjectReframe.Plan
            do {
                plan = try SubjectReframe.plan(
                    current, media: media, project: session.project,
                    subjects: subjects ?? MediaSubjects(samples: [], step: step), options: options, speakers: speakers)
            } catch let refused as SubjectReframe.Refused {
                throw RPCFailure(-32602, refused.reason + " (fallback refuse: nothing changed)",
                                 data: .object(["coverage": refused.coverage.json, "measured": .bool(measured)]))
            }
            let label = plan.applied == "fit" ? "Reframe (fit)" : speakers == nil ? "Reframe" : "Reframe to speaker"
            let revision = try session.commitEdit(
                .setProperties(item: id, patch: plan.patch), label: label, author: author, baseRevision: base)
            var result = plan.json.object
            result["rev"] = .integer(revision.revision)
            result["item"] = .string(id)
            result["measured"] = .bool(measured)
            result["preview"] = await session.host?.reframePreview(item: id, frames: plan.previewFrames) ?? .null
            return .object(result)
        }
    }
}
