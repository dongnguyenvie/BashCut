import BashCutAutomation
import BashCutProject
import BashCutSession
import Foundation

/// An item's own entrance and exit (`enter`, `exit`): Inspector › In and Out, a transition tile dropped on a text or
/// overlay item, and `clip.transition`.
extension ProjectDocument {
    /// A transition tile dropped on the timeline: on a clip beside a cut it sets that cut's transition; on any other
    /// video or text item under the pointer (on the layer it is over, else any) it sets the item's In.
    func applyDroppedTransition(kind: String, at frame: Int, overTrack trackID: String?) {
        let tracks = project.tracks.filter { $0.kind == TrackKind.video || $0.kind == TrackKind.text }
        let under = tracks.filter { trackID == nil || $0.id == trackID }.flatMap(\.items)
            .first { $0.at <= frame && frame < $0.end }
        guard let item = under else {
            message = String(localized: "Drop a transition on a clip, text or sticker")
            return
        }
        selectedIDs = [item.id]
        if videoCut(at: item.id) != nil {
            setSelectedTransition(kind: kind)
        } else {
            do { try session.setItemTransition("enter", kind: kind, items: [item.id]) } catch {
                message = error.localizedDescription
            }
        }
    }
}
