import BashCutAutomation
import BashCutEngine
import BashCutPlugins
import BashCutProject
import BashCutSession
import Foundation

/// Beat grid v2 and music energy (P0-B10): `beats.detect` keeps the provider's whole grid for the file (beats in its
/// own seconds with strengths, downbeats, confidence, fit and half/double alternates) next to the timeline grid;
/// `beats.grid` reads it with the downbeats on the timeline; `audio.energy` gives the energy curve and
/// lift/drop/breath candidates, also at the timeline frames where the media plays.
extension ProjectDocument {
    static func beatKey(_ url: URL) throws -> String { try ProjectSession.beatKey(url) }

    func storeBeatGrid(_ generated: GeneratedBeatGrid, url: URL, root: URL) throws {
        let key = try Self.beatKey(url)
        let record: JSONValue = .object([
            "version": .integer(1), "key": .string(key), "bpm": .number(generated.bpm),
            "beatsSeconds": .array(generated.beatSeconds.map(JSONValue.number)), "grid": .object(generated.grid),
            "provider": .object(generated.provenance.json),
            "measuredAt": .string(ISO8601DateFormatter().string(from: Date())),
        ])
        try ProjectCache.store(record, .beats, key: key, projectRoot: root)
    }

    func storedBeatGrid(_ mediaID: String) throws -> JSONValue? { try session.storedBeatGrid(mediaID) }

    func timelineFrames(of seconds: [Double], media: Media) -> [JSONValue] {
        session.timelineFrames(of: seconds, media: media)
    }

    func timelineBeatStrengths() -> [Int: Double] { session.timelineBeatStrengths() }

    /// Where `media` plays on the timeline, `[{item, at, fromSeconds, toSeconds}]`, to place a source second.
    func mediaPlacements(_ media: Media) -> JSONValue {
        .array(project.tracks.flatMap(\.items).filter { $0.mediaID == media.id }.map { item in
            let start = Double(item.sourceIn) / media.fps.value
            return .object([
                "item": .string(item.id), "at": .integer(item.at), "fromSeconds": .number(start),
                "toSeconds": .number(start + item.sourceSeconds(afterFrames: item.duration, fps: project.fps)),
            ])
        })
    }

    func registerBeatGridCommands() {
        handle("beats.grid") { document, arguments, _ in
            let mediaID = try arguments.string("media")
            guard var record = try document.storedBeatGrid(mediaID)?.object,
                let media = document.project.media.first(where: { $0.id == mediaID })
            else { throw RPCFailure(-32602, "Media \(mediaID) has no stored beat grid: run beats detect first") }
            let downbeats = record["grid"]?.object["downbeats"]?.array.compactMap(\.double) ?? []
            record["downbeatFrames"] = .array(document.timelineFrames(of: downbeats, media: media))
            record["media"] = .string(mediaID)
            return .object(record)
        }
        handleAuthored("audio.energy") { document, arguments, author in
            let mediaID = try arguments.string("media")
            let provider = arguments.optionalString("provider")
            return try await document.startCapabilityJob("audio.energy", author: author, arguments: arguments) { document in
                let (root, media, url) = try document.capabilityMedia(mediaID)
                let generated = try await document.plugins.running("audio.energy") {
                    try await document.plugins.service.analyzeEnergy(
                        mediaURL: url,
                        preferredProvider: provider ?? document.project.preferredProvider(for: "audio.energy"),
                        projectRoot: root)
                }
                var result = generated.result.object
                result["timeline"] = document.mediaPlacements(media)
                result["media"] = .string(mediaID)
                result["provider"] = .object(generated.provenance.json)
                return .object(result)
            }
        }
    }
}
