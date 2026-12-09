import BashCutAutomation
import BashCutProject
import Foundation

/// Adjustment items, shared by the Filters library and automation.
extension ProjectDocument {
    // MARK: Automation

    /// Projects saved before looks were library items (C8) keep their own looks in `looks`: copies each one into the
    /// project library once (an ID already there is left alone). The project field stays as it was.
    func copyProjectLooksToLibrary() {
        guard case .array(let looks) = project["looks"], !looks.isEmpty, fileURL != nil else { return }
        let catalog = libraryCatalog
        for entry in looks {
            let fields = entry.object
            guard let id = fields["id"]?.string, (try? catalog.item(id, scope: .project)) == nil else { continue }
            let item = LibraryItem(
                id: id, kind: .look, name: fields["title"]?.string ?? id, pack: "Project looks",
                params: FilterStack(color: fields["color"]?.object ?? [:]).params)
            do { try catalog.add(item, into: .project) } catch {
                DebugLog.write(.library, "project look \(id) not copied: \(error.localizedDescription)")
            }
        }
    }
}
