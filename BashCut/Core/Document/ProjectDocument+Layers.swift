import BashCutAutomation
import BashCutProject
import Foundation

/// Layer editing shared by the timeline UI and automation. Core `LayerPlanner` applies the layer rules:
/// visual layers above audio, one main layer, and occupied ranges spilling onto free or new layers.
extension ProjectDocument {
    func deleteSelectedTrack(author: Author = .user) throws {
        guard let id = selectedTrackID else { throw ProjectError.invalid("Select a layer first") }
        try commit(.deleteTrack(track: id), label: "Delete layer", author: author)
        if !project.tracks.contains(where: { $0.id == id }) { selectedTrackID = nil }
    }

    /// Moves the selected layer up (`offset` > 0) or down on screen, within its visual or audio band.
    func moveSelectedTrack(by offset: Int, author: Author = .user) throws {
        guard let id = selectedTrackID, let index = project.tracks.firstIndex(where: { $0.id == id }) else {
            throw ProjectError.invalid("Select a layer first")
        }
        let track = project.tracks[index]
        // Visual layers are stored back to front and shown reversed; audio layers are shown in order.
        let band = project.trackBand(kind: track.kind)
        let destination = min(band.upperBound - 1, max(band.lowerBound, index + (track.isVisual ? offset : -offset)))
        DebugLog.write(
            .edit, "reorder \(id) offset=\(offset) index \(index)→\(destination) band=\(band.lowerBound)..<\(band.upperBound)")
        guard destination != index else { return }
        try commit(.moveTrack(track: id, toIndex: destination), label: "Reorder layer", author: author)
    }

    // MARK: Automation
}
