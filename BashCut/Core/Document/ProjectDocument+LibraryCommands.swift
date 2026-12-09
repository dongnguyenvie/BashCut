import BashCutAutomation
import BashCutEditor
import BashCutProject
import Foundation

/// `library list` (with paging), `library save-selection` and `library update`: saving what is selected (a trimmed
/// audio clip saves only the part it plays) and improving an item (a new file is measured again like `library add`).
extension ProjectDocument {
    /// The matching items with their usage: all of them as an array, or with `offset`/`limit` one page as
    /// `{items, total, offset, limit, next}` (`next` is the offset of the following page, null after the last).
    func listLibraryCommand(_ arguments: CommandArguments) throws -> JSONValue {
        let catalog = libraryCatalog
        let usage = try catalog.usage()
        return LibraryEdit.list(
            try catalog.items(matching: LibraryEdit.filter(arguments)), arguments: arguments, usage: usage,
            favorites: Set(try catalog.favorites()), recent: arguments.bool("recent") ? try catalog.recent() : [])
    }

    func saveSelectionCommand(_ arguments: CommandArguments, author: Author) async throws -> JSONValue {
        let kind = LibraryKind(rawValue: try arguments.string("kind")) ?? .look
        var changes = LibraryEdit.itemChanges(arguments)
        let selection = try selectionParams(
            kind, itemID: arguments.optionalString("item"), mediaID: arguments.optionalString("media"))
        changes["params"] = .object(selection.params)
        let drawn = kind == .effectPreset ? await effectPreview(itemID: arguments.optionalString("item")) : nil
        let preview = drawn?.url
        let trimmed = try await trimmedSelectionFile(selection.params, file: selection.file)
        var waiting = false
        // A save waiting for approval copies the trimmed file later; the system's temporary folder cleans it.
        defer { if !waiting { Self.removeTrimmedSelection(trimmed) } }
        let saved = try await addLibraryItem(
            kind: kind, name: try arguments.string("name"), id: arguments.optionalString("id"),
            scope: LibraryScope(rawValue: try arguments.string("scope")) ?? .project, changes: changes,
            file: trimmed ?? selection.file, preview: preview, author: author, method: "library.save-selection")
        waiting = saved.object["approval"] != nil
        // The preview was drawn without a layer: say so, so the saved preview is not taken for the preset's look.
        guard let warnings = drawn?.warnings, !warnings.isEmpty, case .object(var result) = saved else { return saved }
        result["warnings"] = .array(warnings.map(JSONValue.string))
        return .object(result)
    }

    func updateLibraryItemCommand(_ arguments: CommandArguments, author: Author) async throws -> JSONValue {
        let catalog = libraryCatalog
        let item = try catalog.item(
            try arguments.string("id"), scope: LibraryEdit.scope(arguments))
        var changes = LibraryEdit.itemChanges(arguments)
        let file = LibraryEdit.url(arguments, "file")
        let preview = LibraryEdit.url(arguments, "preview")
        // A new file is measured like library add, and values measured from the old one are dropped.
        var remeasured: [String: JSONValue] = [:]
        if let file {
            let fresh = item.paramsForNewFile(given: changes["params"]?.object)
            if let measured = try await measuredItemParams(item.kind ?? .sticker, fresh.params, file: file) {
                changes["params"] = .object(measured)
                remeasured = LibraryEdit.remeasured(item.kind, measured: measured, dropped: fresh.dropped)
            }
        }
        let finalChanges = changes
        if let newID = arguments.optionalString("as") {
            let scope = arguments.optionalString("into").flatMap(LibraryScope.init(rawValue:)) ?? .project
            _ = try catalog.store(scope)
            let createdBy = LibraryItem.creator(author: author)
            let saved = try await libraryChange(
                "library.update", scope: scope, author: author, arguments: ["id": item.reference, "as": newID]
            ) {
                try catalog.copy(
                    item, as: newID, into: scope, changes: finalChanges, createdBy: createdBy, file: file, preview: preview
                ).json()
            }
            return LibraryEdit.merged(saved, remeasured)
        }
        guard item.scope.isWritable else {
            throw RPCFailure(-32602, "\(item.reference) is read-only; pass --as <new-id> to save an improved copy")
        }
        let store = try catalog.store(item.scope)
        let saved = try await libraryChange(
            "library.update", scope: item.scope, author: author, arguments: ["id": item.reference]
        ) {
            try store.update(item.id, changes: finalChanges, file: file, preview: preview).json()
        }
        return LibraryEdit.merged(saved, remeasured)
    }
}
