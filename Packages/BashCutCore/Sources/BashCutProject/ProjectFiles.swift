import Foundation

/// The files of a saved project, for every reader of one: the app's storage and `bashcut --offline`.
public enum ProjectFiles {
    public static let projectFileName = "project.bashcut.json"

    /// The project file a path names: the path itself, or `project.bashcut.json` inside a folder.
    /// Nil when nothing usable is there (a folder without a project, or a missing file).
    public static func projectFile(for url: URL) -> URL? {
        var isDirectory: ObjCBool = false
        let url = url.standardizedFileURL
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return nil }
        guard isDirectory.boolValue else { return url }
        let file = url.appendingPathComponent(projectFileName)
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }

    /// The project's own data folder next to `file`: `.bashcut` for the canonical file name, `.bashcut-<name>`
    /// for any other, so two project files in one folder keep apart.
    public static func dataFolder(for file: URL) -> URL {
        let name = file.lastPathComponent == projectFileName ? ".bashcut" : ".bashcut-" + file.lastPathComponent
        return file.deletingLastPathComponent().appendingPathComponent(name)
    }

    /// The undo journal written with each save.
    public static func historyJournal(for file: URL) -> URL {
        dataFolder(for: file).appendingPathComponent("history.jsonl")
    }

    /// The history of `project` as saved in `file`: the journal when it ends at this project, else a fresh one. The
    /// warning says when a journal was there but could not be read.
    public static func savedHistory(of project: Project, file: URL) -> (history: ProjectHistory, warning: String?) {
        let journal = historyJournal(for: file)
        guard FileManager.default.fileExists(atPath: journal.path) else { return (ProjectHistory(project: project), nil) }
        do {
            let restored = try ProjectHistory.decode(Data(contentsOf: journal))
            return (restored.project == project ? restored : ProjectHistory(project: project), nil)
        } catch {
            return (ProjectHistory(project: project), "History could not be restored; the project is intact.")
        }
    }
}
