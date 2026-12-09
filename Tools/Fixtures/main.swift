import BashCutProject
import BashCutTestSupport
import Foundation

/// `bashcut-fixtures OUTPUT.mp4` writes the synthetic movie; `bashcut-fixtures --project FOLDER` writes it as
/// `clip.mp4` into a new project there (`project.bashcut.json`, one second of it on `v1`), for process tests.
@main
enum Fixtures {
    static let usage = "usage: bashcut-fixtures <new-output.mp4> | --project <new-folder>\n"

    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard arguments.count == 1 || (arguments.count == 2 && arguments[0] == "--project") else {
            FileHandle.standardError.write(Data(usage.utf8))
            exit(1)
        }
        do {
            if arguments.count == 2 {
                let folder = URL(fileURLWithPath: arguments[1], isDirectory: true)
                try await writeProject(in: folder)
                print("Generated \(folder.appendingPathComponent(ProjectFiles.projectFileName).path)")
            } else {
                let destination = URL(fileURLWithPath: arguments[0])
                try await SyntheticMovie.write(to: destination)
                print("Generated \(destination.path)")
            }
        } catch {
            FileHandle.standardError.write(Data("error: \(error)\n".utf8))
            exit(1)
        }
    }

    static func writeProject(in folder: URL) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try await SyntheticMovie.write(to: folder.appendingPathComponent("clip.mp4"))
        let media = Media(fields: [
            "id": .string("m"), "kind": .string("video"), "path": .string("clip.mp4"), "fps": FrameRate().json,
            "frames": .integer(59),
        ])
        let project = try Project(name: "Fixture").applying(.group(label: "Fixture", author: .user, ops: [
            .addMedia(media), .insert(track: "v1", item: Item(id: "clip", media: "m", at: 0, duration: 30)),
        ])).project
        try project.data().write(to: folder.appendingPathComponent(ProjectFiles.projectFileName))
    }
}
