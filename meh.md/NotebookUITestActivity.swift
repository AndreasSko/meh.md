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
                    .accessibilityIdentifier(isBusy ? "notebook-test-busy" : "notebook-test-idle")
                    .allowsHitTesting(false)
            }
        }
    }

    private var isBusy: Bool {
        scene.busy || scene.recentActivityWrites > 0 || scene.session?.status == .saving
            || scene.workspace?.isLoading == true || scene.workspace?.isSyncing == true
    }
}
#endif
