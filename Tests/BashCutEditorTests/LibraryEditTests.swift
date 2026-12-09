import BashCutAutomation
import BashCutEditor
import BashCutProject
import Foundation
import Testing

/// The `library` commands' argument parsing, listing, IDs, placed media's rights and the item sheet's changes (#695).
struct LibraryEditTests {
    func arguments(_ text: String) throws -> CommandArguments {
        CommandArguments(try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)).object)
    }

    func item(_ id: String, kind: LibraryKind = .sticker, scope: LibraryScope = .project) -> LibraryItem {
        LibraryItem(id: id, kind: kind, name: id.capitalized, scope: scope)
    }

    @Test("Filter reads kind, panel and the other fields; a panel narrows a kind to the kinds it shows")
    func filter() throws {
        let filter = LibraryEdit.filter(try arguments(
            #"{"panel":"audio","tag":"calm","scope":"user","createdBy":"agent","pack":"p","query":"rain"}"#))
        #expect(filter.kinds == [.audio])
        #expect(filter.tag == "calm" && filter.scope == .user && filter.creator == "agent")
        #expect(filter.pack == "p" && filter.query == "rain")
        #expect(LibraryEdit.filter(try arguments(#"{"kind":"look","panel":"audio"}"#)).kinds == [])
        #expect(LibraryEdit.filter(try arguments(#"{"kind":"look"}"#)).kinds == [.look])
        #expect(LibraryEdit.filter(try arguments(#"{"scope":"nowhere"}"#)).scope == nil)
        #expect(LibraryEdit.filter(try arguments("{}")).kinds == nil)
    }

    @Test("Item changes split tags, keep pack, source, params and profile, and clear an empty profile")
    func itemChanges() throws {
        let changes = LibraryEdit.itemChanges(try arguments(
            #"{"name":"Rain","tags":" calm , ,night","pack":"p","source":"s","params":{"a":1},"profile":""}"#))
        #expect(changes["name"] == .string("Rain"))
        #expect(changes["tags"] == .array([.string("calm"), .string("night")]))
        #expect(changes["pack"] == .string("p") && changes["source"] == .string("s"))
        #expect(changes["params"] == .object(["a": .integer(1)]))
        #expect(changes["profile"] == .null)
        #expect(LibraryEdit.itemChanges(try arguments(#"{"profile":"warm"}"#))["profile"] == .string("warm"))
        #expect(LibraryEdit.itemChanges(try arguments(#"{"license":"CC0"}"#))["license"] != nil)
        #expect(LibraryEdit.itemChanges(try arguments("{}")).isEmpty)
        let url = LibraryEdit.url(try arguments(#"{"file":"/tmp/a/../b.wav"}"#), "file")
        #expect(url?.path == "/tmp/b.wav")
        #expect(LibraryEdit.url(try arguments("{}"), "file") == nil)
    }

    @Test("IDs fold a name to ASCII words joined by hyphens, and a free ID numbers a taken one")
    func ids() {
        #expect(LibraryEdit.id(from: "Mưa đêm — Calm!") == "mua-dem-calm")
        #expect(LibraryEdit.id(from: "  ---  ") == "")
        #expect(LibraryEdit.id(from: String(repeating: "a", count: 80)).count == 64)
        #expect(LibraryEdit.freeID(for: "Rain", fallback: "x", taken: []) == "rain")
        #expect(LibraryEdit.freeID(for: "Rain", fallback: "x", taken: ["rain", "rain-2"]) == "rain-3")
        #expect(LibraryEdit.freeID(for: "!!", fallback: "sound", taken: ["sound"]) == "sound-2")
    }

    @Test("Only an agent writing to the user library waits for approval")
    func approval() {
        #expect(LibraryEdit.needsApproval(scope: .user, author: .claude))
        #expect(!LibraryEdit.needsApproval(scope: .user, author: .user))
        #expect(!LibraryEdit.needsApproval(scope: .project, author: .claude))
    }

    @Test("List marks favorites, keeps favorites or recent ones in recent order, and pages with offset and limit")
    func list() throws {
        let items = ["a", "b", "c"].map { item($0) }
        let favorites: Set = ["project:b"]
        let usage = ["project:a": LibraryUsage(count: 3)]
        func ids(_ value: JSONValue) -> [String] { (value.object["items"]?.array ?? value.array).compactMap { $0.object["id"]?.string } }

        let all = LibraryEdit.list(items, arguments: try arguments("{}"), usage: usage, favorites: favorites, recent: [])
        #expect(ids(all) == ["a", "b", "c"])
        #expect(all.array[1].object["favorite"] == .bool(true))
        #expect(all.array[0].object["favorite"] == .bool(false))
        let favorite = LibraryEdit.list(
            items, arguments: try arguments(#"{"favorites":true}"#), usage: usage, favorites: favorites, recent: [])
        #expect(ids(favorite) == ["b"])
        let recent = LibraryEdit.list(
            items, arguments: try arguments(#"{"recent":true}"#), usage: usage, favorites: favorites,
            recent: ["project:c", "project:a"])
        #expect(ids(recent) == ["c", "a"])
        let page = LibraryEdit.list(
            items, arguments: try arguments(#"{"offset":1,"limit":1}"#), usage: usage, favorites: favorites, recent: [])
        #expect(ids(page) == ["b"])
        #expect(page.object["total"] == .integer(3) && page.object["next"] == .integer(2))
    }

    @Test("A new file reports the keys measured, the stale ones cleared and, for audio, to analyze again")
    func remeasured() {
        let audio = LibraryEdit.remeasured(
            .audio, measured: ["seconds": .number(2), "other": .bool(true)], dropped: ["bpm", "seconds"])
        #expect(audio["measured"] == .array([.string("seconds")]))
        #expect(audio["cleared"] == .array([.string("bpm")]))
        #expect(audio["note"] != nil)
        let sticker = LibraryEdit.remeasured(.sticker, measured: ["width": .integer(4)], dropped: ["frames"])
        #expect(sticker["cleared"] == .array([.string("frames")]) && sticker["note"] == nil)
        #expect(LibraryEdit.remeasured(.clip, measured: [:], dropped: [])["cleared"] == nil)

        let extra: [String: JSONValue] = ["measured": .array([])]
        #expect(LibraryEdit.merged(.object(["id": .string("a")]), extra).object["measured"] != nil)
        #expect(LibraryEdit.merged(.object(["approval": .string("pending")]), extra).object["measured"] == nil)
        #expect(LibraryEdit.merged(.string("x"), extra) == .string("x"))
    }

    @Test("Export lists the items and those whose licence is unknown")
    func export() {
        var licensed = item("a")
        licensed["license"] = .object(["id": .string("cc0"), "redistribute": .bool(true)])
        let result = LibraryEdit.exportResult(
            output: URL(fileURLWithPath: "/tmp/pack.zip"), name: "Pack", items: [licensed, item("b"), item("c", scope: .builtIn)])
        #expect(result.object["output"] == .string("/tmp/pack.zip") && result.object["name"] == .string("Pack"))
        #expect(result.object["items"]?.array.count == 3)
        #expect(result.object["unknownLicenses"] == .array([.string("b")]))
    }

    @Test("Placed media take the item's name as label and its rights with provenance")
    func rights() {
        var source = item("rain", kind: .audio, scope: .builtIn)
        source["name"] = .string("  Rain  ")
        source["source"] = .string("https://example.com/rain")
        #expect(LibraryEdit.label(source) == ["label": .string("Rain")])
        source["name"] = .string(" ")
        #expect(LibraryEdit.label(source).isEmpty)
        let provenance = LibraryEdit.rights(source)["provenance"]?.object ?? [:]
        #expect(provenance["libraryItem"] == .string("built-in:rain"))
        #expect(provenance["origin"] == .string("built-in"))
        #expect(provenance["sourceUrl"] == .string("https://example.com/rain"))
        #expect(LibraryEdit.rights(source)["license"] == nil)
        var own = item("mine")
        own["provenance"] = .object(["origin": .string("ai")])
        own["source"] = .string("local")
        let mine = LibraryEdit.rights(own)["provenance"]?.object ?? [:]
        #expect(mine["origin"] == .string("ai") && mine["sourceUrl"] == nil)
    }

    @Test("The sheet's look and transition changes keep other params and drop a file no longer used")
    func sheet() {
        var look = LibraryItem(
            id: "warm", kind: .look, name: "Warm",
            params: ["color": .object(["exposure": .number(0.5)]), "lutName": .string("Old"), "note": .string("keep")])
        look["file"] = .string("warm.cube")
        let kept = LibraryEdit.lookChanges(
            FilterStack(color: ["contrast": .number(1.2), "lutStrength": .number(0.4)], lutName: "New"), keepsLUT: true,
            item: look)
        #expect(kept["file"] == nil)
        #expect(kept["params"]?.object["lutName"] == .string("New"))
        #expect(kept["params"]?.object["note"] == .string("keep"))
        let dropped = LibraryEdit.lookChanges(
            FilterStack(color: ["lutStrength": .number(0.4)], lutName: "New"), keepsLUT: false, item: look)
        #expect(dropped["file"] == .null)
        #expect(dropped["params"]?.object["lutName"] == nil)
        #expect(dropped["params"]?.object["color"] == .object([:]))

        var transition = LibraryItem(
            id: "whoosh", kind: .transitionPreset, name: "Whoosh",
            params: ["kind": .string("dissolve"), "sfx": .string("user:old"), "extra": .integer(1)])
        transition["file"] = .string("whoosh.wav")
        let own = LibraryEdit.transitionChanges(
            TransitionPreset(kind: "slide", sfx: LibraryEdit.ownTransitionSound), item: transition)
        #expect(own["file"] == nil)
        #expect(own["params"]?.object["sfx"] == nil && own["params"]?.object["kind"] == .string("slide"))
        #expect(own["params"]?.object["extra"] == .integer(1))
        let other = LibraryEdit.transitionChanges(TransitionPreset(kind: "slide", sfx: "user:boom"), item: transition)
        #expect(other["file"] == .null && other["params"]?.object["sfx"] == .string("user:boom"))
    }
}
