import BashCutAutomation
import BashCutProject
import Foundation

/// The item backdrop (P3-J7): Inspector › Video › Backdrop and `clip.backdrop`.
extension ProjectDocument {
    /// `clip.reframe`, `text.line-style`, `clip.backdrop` and `clip.transition`.
    func registerPictureCommands() {
        registerReframeCommands()
    }
}
