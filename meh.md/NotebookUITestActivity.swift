import NoteCore
import SwiftUI

#if DEBUG
/// Lets UI tests wait until the notebook has no write, load or sync
/// running, instead of waiting a fixed time. Only preview runs show it.
struct NotebookUITestActivity: ViewModifier {
    let scene: NotebookSceneState
    private static let isShown = ProcessInfo.processInfo.environment["MEH_NOTEBOOK_PREVIEW"] == "1"

    func body(content: Content) -> some View {
        content.overlay(alignment: .topLeading) {
            if Self.isShown {
                Color.clear
                    .frame(width: 1, height: 1)
                    .accessibilityElement()
                    // The Mac reports no value for this element, so the
                    // state goes in the identifier.
                    .accessibilityIdentifier(busyReasons.isEmpty ? "notebook-test-idle" : "notebook-test-busy")
                    // Names what keeps it busy, for a test that times out.
                    .accessibilityLabel(busyReasons.joined(separator: ", "))
                    .allowsHitTesting(false)
            }
        }
    }

    private var busyReasons: [String] {
        [
            scene.busy ? "scene" : nil,
            scene.recentActivityWrites > 0 ? "recents" : nil,
            scene.session?.status == .saving ? "saving" : nil,
            scene.workspace?.isLoading == true ? "loading" : nil,
            scene.workspace?.isSyncing == true ? "syncing" : nil,
        ].compactMap { $0 }
    }
}
#endif
