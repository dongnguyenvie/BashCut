import BashCutAutomation
import BashCutEngine
import BashCutProject
import Foundation

/// Voiceover lines in `plan.cut` and `voice.lines`: the kept takes of a line (`voiceover/generated/*.json`
/// sidecars), their stored words and checks. File reads only: voicing and transcribing stay with the document.
public enum PlanVoiceLines {
    /// What `voice.lines` voices: the lines to say and how many takes, checks and retries each gets.
    public struct Request: Sendable {
        public var lines: [(id: String, text: String)]
        public var takes: Int
        public var minimum: Double?
        public var retries: Int
        public var force: Bool
        public var provider: String?
        public var cloneConsent: Bool

        /// `lines` [{id, text}] (or bare strings), else `plan.cut.voiceover`; `only` keeps the named lines.
        public init(_ arguments: CommandArguments, project: Project) throws {
            let source = arguments["lines"].flatMap { $0 == .null ? nil : $0 } ?? project["plan"]?.object["cut"]?.object["voiceover"]
            guard case .array(let rows)? = source, !rows.isEmpty else {
                throw RPCFailure(-32602, "No lines: give lines [{id, text}] or set plan.cut.voiceover")
            }
            var lines: [(id: String, text: String)] = []
            for (index, row) in rows.enumerated() {
                let text = (row.string ?? row.object["text"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { throw RPCFailure(-32602, "Line \(index + 1) has no text") }
                lines.append((row.object["id"]?.string ?? "l\(index + 1)", text))
            }
            if let only = arguments.optionalString("only") {
                let wanted = Set(only.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
                let unknown = wanted.subtracting(lines.map(\.id))
                guard unknown.isEmpty else { throw RPCFailure(-32602, "No line \(unknown.sorted().joined(separator: ", "))") }
                lines = lines.filter { wanted.contains($0.id) }
            }
            self.lines = lines
            takes = try arguments.int("takes")
            minimum = arguments.optionalDouble("minSimilarity")
            retries = try arguments.int("retries")
            force = arguments.bool("force")
            provider = arguments.optionalString("provider")
            cloneConsent = arguments.bool("cloneConsent")
        }
    }

    /// The line's text with every run of whitespace made one space, as takes are matched by it.
    public static func normalizedLine(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Kept takes (`voiceover/generated/*.json` sidecars) whose voice text is `text`, best checked first, then newest.
    public static func keptTakes(saying text: String, root: URL) -> [(url: URL, sidecar: JSONValue)] {
        // Takes land in one folder per request under voiceover/generated.
        let folder = root.appendingPathComponent("voiceover/generated", isDirectory: true)
        let files = (FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey])?.allObjects as? [URL]) ?? []
        let wanted = normalizedLine(text)
        var found: [(url: URL, sidecar: JSONValue, similarity: Double, date: Date)] = []
        for sidecar in files where sidecar.pathExtension == "json" {
            let take = sidecar.deletingPathExtension()
            guard FileManager.default.fileExists(atPath: take.path),
                let data = try? Data(contentsOf: sidecar), let value = try? JSONDecoder().decode(JSONValue.self, from: data),
                let said = value.object["voice"]?.object["text"]?.string, normalizedLine(said) == wanted
            else { continue }
            let date = (try? sidecar.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            found.append((take, value, value.object["check"]?.object["similarity"]?.double ?? -1, date))
        }
        return found.sorted { $0.similarity == $1.similarity ? $0.date > $1.date : $0.similarity > $1.similarity }
            .map { ($0.url, $0.sidecar) }
    }

    /// The words of a file's stored transcript (made by `voice.lines`, `voice.check` or `media.transcribe`).
    public static func storedWords(_ url: URL, root: URL) -> [CaptionWords.Timed] {
        guard let key = try? SourceTranscript.cacheKey(for: url),
            let record = ProjectCache.record(SourceTranscript.self, .transcripts, key: key, projectRoot: root),
            record.version == SourceTranscript.version, record.key == key
        else { return [] }
        return record.words.filter { $0.event == nil }
    }

    /// Whether a take's check reached `minimum`; an unchecked take passes only when no minimum is asked for.
    public static func passes(_ sidecar: JSONValue, minimum: Double?) -> Bool {
        guard let similarity = sidecar.object["check"]?.object["similarity"]?.double else { return minimum == nil }
        return similarity >= (minimum ?? 0)
    }

    /// Writes `check` into the take's sidecar, keeping its other fields.
    public static func addCheck(_ check: [String: JSONValue], to sidecar: URL) throws {
        let data = try Data(contentsOf: sidecar)
        guard case .object(var fields) = try JSONDecoder().decode(JSONValue.self, from: data) else { return }
        fields["check"] = .object(check)
        try JSONEncoder().encode(JSONValue.object(fields)).write(to: sidecar, options: .atomic)
    }

    /// The `best` row of `voice.lines`: the take's project path and its check.
    public static func bestJSON(_ url: URL, sidecar: JSONValue, root: URL) -> JSONValue {
        let check = sidecar.object["check"]?.object ?? [:]
        return .object([
            "projectPath": .string(MediaPathResolver.projectPath(for: url, projectRoot: root)),
            "similarity": check["similarity"] ?? .null,
            "seconds": check["seconds"] ?? .null, "unitsPerSecond": check["unitsPerSecond"] ?? .null,
        ])
    }

    /// The voice facts of a take's sidecar for plan check: its similarity, the words it missed and whether it has
    /// stored words.
    public static func takeFacts(_ sidecar: JSONValue, hasWords: Bool) -> [String: JSONValue] {
        var facts: [String: JSONValue] = [:]
        if let check = sidecar.object["check"]?.object {
            facts["similarity"] = check["similarity"] ?? .null
            if let unmatched = check["unmatched"], unmatched != .array([]) { facts["unmatched"] = unmatched }
        }
        if !hasWords { facts["words"] = .bool(false) }
        return facts
    }

    /// A take not yet in the project, as audio media of `frames` frames at the project's rate, with the sidecar's
    /// provenance.
    public static func takeMedia(path: String, frames: Int, sidecar: JSONValue, fps: FrameRate) -> Media {
        var fields: [String: JSONValue] = [
            "id": .string(UUID().uuidString), "path": .string(path), "kind": .string("audio"), "fps": fps.json,
            "frames": .integer(frames),
        ]
        if let generatedBy = sidecar.object["generatedBy"] { fields["generatedBy"] = generatedBy }
        if let provenance = sidecar.object["provenance"], provenance != .null { fields["provenance"] = provenance }
        return Media(fields: fields)
    }
}
