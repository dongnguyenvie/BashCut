import Dispatch

/// Heavy engine work (decoding, analysis, stills, QC) is `@concurrent` so it never runs on its caller's actor under
/// NonisolatedNonsendingByDefault (#701). Moving it back onto the main actor gives no compiler diagnostic, so these
/// functions check it at run time in debug builds, and the tests call them from the main actor.
enum OffMainActor {
    static func check() {
        #if DEBUG
        dispatchPrecondition(condition: .notOnQueue(.main))
        #endif
    }
}
