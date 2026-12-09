import Foundation

/// Where `media.transcribe` keeps a transcript: by the content of the file it was made from.
public extension SourceTranscript {
    /// The transcript cache key of `url`: its content key.
    static func cacheKey(for url: URL) throws -> String {
        try ProjectCache.contentKey(for: url, namespace: "media-transcript-v\(version)")
    }

    /// The stored transcript of `media` (its file at `url`) with the word times as the recognizer gave them, or nil.
    /// A converted media (AV1, VP9 → H.264) keeps the sound and timing of its original, so a transcript made from
    /// the original before the conversion finished still holds.
    static func stored(_ media: Media, url: URL, root: URL, workspace: URL?) throws -> SourceTranscript? {
        var urls = [url]
        if let original = media.fields["originalPath"]?.string,
            let originalURL = try? MediaPathResolver.resolve(original, projectRoot: root, workspaceRoot: workspace),
            originalURL != url, FileManager.default.fileExists(atPath: originalURL.path)
        {
            urls.append(originalURL)
        }
        for url in urls {
            let key = try cacheKey(for: url)
            if let record = ProjectCache.record(SourceTranscript.self, .transcripts, key: key, projectRoot: root),
                record.version == version, record.key == key
            {
                return record
            }
        }
        return nil
    }

    /// The stored transcript of `media` with its words kept out of the silences `media.analyze` measured (B4), and
    /// how many words moved; unclamped when the file was not measured.
    static func storedClamped(_ media: Media, url: URL, root: URL, workspace: URL?) throws
        -> (transcript: SourceTranscript, moved: Int)?
    {
        guard let raw = try stored(media, url: url, root: root, workspace: workspace) else { return nil }
        guard let key = try? MediaAnalysis.cacheKey(for: url),
            let sound = MediaAnalysis.stored(key: key, projectRoot: root)?.sound
        else { return (raw, 0) }
        return raw.clamped(to: sound)
    }
}

/// Where `media.analyze` keeps a measured record: by the content of the measured file.
public extension MediaAnalysis {
    /// A content key: SHA-256 of the size and the first and last mebibyte, with the measurement version. A moved or
    /// renamed file keeps its key; an edited one gets a new key.
    static func cacheKey(for url: URL) throws -> String {
        try ProjectCache.contentKey(for: url, namespace: "media-analysis-v\(version)")
    }

    /// The stored record for `key` in the project's analysis cache, if any and of this version.
    static func stored(key: String, projectRoot: URL) -> MediaAnalysis? {
        guard let record = ProjectCache.record(MediaAnalysis.self, .analysis, key: key, projectRoot: projectRoot),
            record.version == version, record.key == key
        else { return nil }
        return record
    }
}
