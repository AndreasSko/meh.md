import QuickLook
import SwiftUI

extension View {
    /// Quick Look for a file, which brings zoom and Share for every kind.
    func notebookQuickLook(_ url: Binding<URL?>) -> some View {
        #if os(iOS)
        background(NotebookQuickLookPresenter(url: url))
        #else
        quickLookPreview(url)
        #endif
    }
}

#if os(iOS)
import UniformTypeIdentifiers

/// SwiftUI's Quick Look slides up a light sheet that then turns black for
/// a picture, which flashes white in front of the note. This one fades in
/// full screen and is dark from the start for pictures and videos.
private struct NotebookQuickLookPresenter: UIViewControllerRepresentable {
    @Binding var url: URL?

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIViewController(context: Context) -> UIViewController { UIViewController() }

    func updateUIViewController(_ host: UIViewController, context: Context) {
        let coordinator = context.coordinator
        coordinator.clear = { url = nil }
        guard url != coordinator.url else { return }
        coordinator.url = url
        if let url {
            coordinator.present(url, from: host)
        } else if let preview = coordinator.preview, preview.presentingViewController != nil {
            preview.dismiss(animated: true)
        }
    }

    final class Coordinator: NSObject, QLPreviewControllerDataSource,
                             QLPreviewControllerDelegate {
        var url: URL?
        var clear: () -> Void = {}
        weak var preview: QLPreviewController?

        func present(_ url: URL, from host: UIViewController) {
            if let preview, preview.presentingViewController != nil, !preview.isBeingDismissed {
                preview.reloadData()
                return
            }
            var presenter = host
            while let next = presenter.presentedViewController, !next.isBeingDismissed {
                presenter = next
            }
            // UIKit ignores a presentation while a sheet is still closing.
            if let transition = presenter.transitionCoordinator {
                transition.animate(alongsideTransition: nil) { [weak self, weak host] _ in
                    guard let self, let host, self.url == url else { return }
                    self.present(url, from: host)
                }
                return
            }
            let preview = QLPreviewController()
            preview.dataSource = self
            preview.delegate = self
            preview.modalPresentationStyle = .fullScreen
            preview.modalTransitionStyle = .crossDissolve
            let type = UTType(filenameExtension: url.pathExtension)
            if type?.conforms(to: .image) == true || type?.conforms(to: .audiovisualContent) == true {
                preview.overrideUserInterfaceStyle = .dark
            }
            self.preview = preview
            presenter.present(preview, animated: true)
            if preview.presentingViewController == nil {
                // Refused, so the same file can be opened again.
                self.url = nil
                DispatchQueue.main.async { [clear] in clear() }
            }
        }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int {
            url == nil ? 0 : 1
        }

        func previewController(_ controller: QLPreviewController,
                               previewItemAt index: Int) -> QLPreviewItem {
            (url ?? URL(fileURLWithPath: "/")) as NSURL
        }

        func previewControllerDidDismiss(_ controller: QLPreviewController) {
            guard controller === preview else { return }
            url = nil
            clear()
        }
    }
}
#endif
