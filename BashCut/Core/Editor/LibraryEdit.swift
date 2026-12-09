import BashCutAutomation
import BashCutProject
import Foundation

/// The `library` commands' logic that reads only the arguments and the catalog's items (#74, #695): filters, the
/// changes `library add`/`update` make, listing and paging, IDs, the rights a placed item carries and the item sheet's
/// changes. The document keeps the catalog, the worker, approvals, measuring and placing.
public enum LibraryEdit {
    /// `--kind`, `--panel`, `--tag`, `--scope`, `--createdBy`, `--pack` and `--query` as a catalog filter.
    public static func filter(_ arguments: CommandArguments) -> LibraryCatalog.Filter {
        var kinds = arguments.optionalString("kind").flatMap(LibraryKind.init(rawValue:)).map { [$0] }
        if let panel = arguments.optionalString("panel") {
            let inPanel = LibraryKind.kinds(inPanel: panel)
            kinds = kinds.map { $0.filter(inPanel.contains) } ?? inPanel
        }
        return LibraryCatalog.Filter(
            kinds: kinds, tag: arguments.optionalString("tag"), scope: scope(arguments),
            creator: arguments.optionalString("createdBy"), pack: arguments.optionalString("pack"),
            query: arguments.optionalString("query"))
    }

    /// `--scope`, when it names a scope.
    public static func scope(_ arguments: CommandArguments) -> LibraryScope? {
        arguments.optionalString("scope").flatMap(LibraryScope.init(rawValue:))
    }

    /// The item fields `library add` and `library update` take, as changes.
    public static func itemChanges(_ arguments: CommandArguments) -> [String: JSONValue] {
        var changes: [String: JSONValue] = [:]
        if let name = arguments.optionalString("name") { changes["name"] = .string(name) }
        if let tags = arguments.optionalString("tags") {
            let list = tags.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            changes["tags"] = .array(list.map(JSONValue.string))
        }
        for key in ["pack", "source"] { if let value = arguments.optionalString(key) { changes[key] = .string(value) } }
        // Free text, or a JSON object with an open id (P2-H8).
        if let license = arguments.optionalString("license") { changes["license"] = LicenseTerms.argument(license) }
        if let params = arguments["params"] { changes["params"] = params }
        if let profile = arguments["profile"]?.string { changes["profile"] = profile.isEmpty ? .null : .string(profile) }
        return changes
    }

    /// A path argument as a standardized file URL.
    public static func url(_ arguments: CommandArguments, _ key: String) -> URL? {
        arguments.optionalString(key).map { URL(fileURLWithPath: $0).standardizedFileURL }
    }

    /// An item ID from a display name: ASCII lowercase letters and digits joined by hyphens.
    public static func id(from name: String) -> String {
        let folded = name.searchFolded
        let words = folded.split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }
        return String(words.joined(separator: "-").prefix(64)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    /// An ID from `name` (or `fallback`) that is not in `taken`: the slug, then `slug-2`, `slug-3`…
    public static func freeID(for name: String, fallback: String, taken: Set<String>) -> String {
        let slug = id(from: name)
        let base = String((slug.isEmpty ? fallback : slug).prefix(60))
        var id = base
        var number = 2
        while taken.contains(id) {
            id = "\(base)-\(number)"
            number += 1
        }
        return id
    }

    /// Whether a change waits for approval: an agent writing to the user library.
    public static func needsApproval(scope: LibraryScope, author: Author) -> Bool {
        scope == .user && author != .user
    }

    // MARK: Listing

    /// The item as `library list` returns it, with `favorite: true|false`.
    public static func favoriteJSON(_ item: LibraryItem, usage: LibraryUsage?, favorites: Set<String>) -> JSONValue {
        guard case .object(var result) = item.json(usage: usage) else { return .null }
        result["favorite"] = .bool(favorites.contains(item.reference))
        return .object(result)
    }

    /// `library list` over the matching `items`: `--favorites` keeps the favorites, `--recent` the recent ones in
    /// `recent` order; all of them as an array, or with `--offset`/`--limit` one page as
    /// `{items, total, offset, limit, next}`.
    public static func list(
        _ items: [LibraryItem], arguments: CommandArguments, usage: [String: LibraryUsage], favorites: Set<String>,
        recent: [String]
    ) -> JSONValue {
        var items = items
        if arguments.bool("favorites") { items = items.filter { favorites.contains($0.reference) } }
        if arguments.bool("recent") {
            items = items.filter { recent.contains($0.reference) }.sorted {
                (recent.firstIndex(of: $0.reference) ?? 0) < (recent.firstIndex(of: $1.reference) ?? 0)
            }
        }
        let json = { (item: LibraryItem) in favoriteJSON(item, usage: usage[item.reference], favorites: favorites) }
        let offset = arguments.optionalInt("offset"), limit = arguments.optionalInt("limit")
        guard offset != nil || limit != nil else { return .array(items.map(json)) }
        let page = LibraryPage(total: items.count, offset: offset ?? 0, limit: limit)
        return page.json(items: items[page.range].map(json))
    }

    // MARK: Updating

    /// What `library update` with a new file reports: the keys measured from it, the old measured values it cleared
    /// and, for audio, that `library analyze` measures the rest.
    public static func remeasured(
        _ kind: LibraryKind?, measured: [String: JSONValue], dropped: [String]
    ) -> [String: JSONValue] {
        var result: [String: JSONValue] = [
            "measured": .array(LibraryItem.fileMeasuredKeys(kind).filter { measured[$0] != nil }.map(JSONValue.string)),
        ]
        let cleared = dropped.filter { measured[$0] == nil }
        if !cleared.isEmpty {
            result["cleared"] = .array(cleared.map(JSONValue.string))
            if kind == .audio { result["note"] = .string("Run library analyze to measure the new file") }
        }
        return result
    }

    /// An object result with `extra` keys added; an approval or another shape stays as it is.
    public static func merged(_ result: JSONValue, _ extra: [String: JSONValue]) -> JSONValue {
        guard !extra.isEmpty, case .object(var fields) = result, fields["approval"] == nil else { return result }
        fields.merge(extra) { $1 }
        return .object(fields)
    }

    /// The result of `library export-pack`, with the items exported without a known licence (P2-H8).
    public static func exportResult(output: URL, name: String, items: [LibraryItem]) -> JSONValue {
        .object([
            "output": .string(output.path), "name": .string(name), "items": .array(items.map { .string($0.reference) }),
            "unknownLicenses": .array(LibraryPack.unknownLicenses(items).map(JSONValue.string)),
        ])
    }

    // MARK: Placed media

    /// The `label` a library item gives the media placed from it: its name, shown instead of the content-named copy.
    public static func label(_ item: LibraryItem) -> [String: JSONValue] {
        let name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? [:] : ["label": .string(name)]
    }

    /// The `license` and `provenance` a library item gives the media placed from it (P2-H8): its licence, structured,
    /// and its provenance with `libraryItem`, the origin (`built-in` for BashCut's items) and its source when a URL.
    public static func rights(_ item: LibraryItem) -> [String: JSONValue] {
        var fields: [String: JSONValue] = [:]
        if let terms = item.licenseTerms { fields["license"] = terms.json }
        var provenance = item["provenance"]?.object ?? [:]
        provenance["libraryItem"] = .string(item.reference)
        if item.scope == .builtIn, provenance["origin"] == nil { provenance["origin"] = .string("built-in") }
        if provenance["sourceUrl"] == nil, let source = item["source"]?.string, source.hasPrefix("http") {
            provenance["sourceUrl"] = .string(String(source.prefix(2_000)))
        }
        fields["provenance"] = .object(provenance)
        return fields
    }

    // MARK: Item sheet

    /// The sheet's sound choice for a transition preset's own file.
    public static let ownTransitionSound = "file"

    /// The changes that save the sheet's look fields on `item`: its grade and LUT name (keeping other params), and
    /// without its LUT when the sheet dropped it.
    public static func lookChanges(_ edited: FilterStack, keepsLUT: Bool?, item: LibraryItem) -> [String: JSONValue] {
        var stack = edited
        var changes: [String: JSONValue] = [:]
        if keepsLUT == false {
            stack.lutName = nil
            stack.color["lutStrength"] = nil
            changes["file"] = .null
        }
        var params = item.params
        for key in ["color", "lutName"] { params[key] = nil }
        params.merge(stack.params) { $1 }
        changes["params"] = .object(params)
        return changes
    }

    /// The changes that save the sheet's transition fields on `item`: its params (keeping any others) and, when
    /// the preset no longer uses its own sound, no file.
    public static func transitionChanges(_ edited: TransitionPreset, item: LibraryItem) -> [String: JSONValue] {
        var preset = edited
        if preset.sfx == ownTransitionSound { preset.sfx = nil }
        var params = item.params
        for key in ["kind", "duration", "easing", "sfx", "sfxOffset", "sfxVolumeDb"] { params[key] = nil }
        params.merge(preset.params) { $1 }
        var changes: [String: JSONValue] = ["params": .object(params)]
        if item.file != nil, edited.sfx != ownTransitionSound { changes["file"] = .null }
        return changes
    }
}
