import BashCutAutomation
import BashCutProject
import BashCutSession
import Foundation

/// Constant clip speed: Inspector › Speed, the clip menu, Speed up / Slow down and `clip.speed` all end in
/// `setClipSpeed`, one undoable edit.
extension ProjectDocument {
    /// The selected clip when its speed can change (it has media and is not a freeze frame).
    var speedTarget: Item? {
        guard let item = selected, item.mediaID != nil, item.fields["freezeFrame"] == nil else { return nil }
        return item
    }

    /// The length a clip would have at `speed`, before it is shortened to fit its source.
    func duration(of item: Item, at speed: Double, keepDuration: Bool) -> Int {
        keepDuration ? item.duration : max(1, Int((Double(item.duration) * item.speed / speed).rounded()))
    }

    /// The next preset above or below the selected clip's speed (Speed up / Slow down).
    func stepSpeed(up: Bool, author: Author) throws {
        guard let item = speedTarget else { throw ProjectError.invalid("Select a clip to change its speed") }
        let presets = UIAction.speedPresets
        let next = up ? presets.first { $0 > item.speed + 0.001 } : presets.last { $0 < item.speed - 0.001 }
        guard let next else { return }
        try session.setClipSpeed(next, keepDuration: false, author: author)
    }
}
