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
/// full screen and is dark from the start for videos. Pictures open in
/// NotebookPictureViewer instead, which can be swiped away.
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
        } else if let preview = coordinator.preview, preview.presentingViewController != nil,
                  (preview as? NotebookPictureViewer)?.isClosing != true {
            preview.presentingViewController?.dismiss(animated: true)
        }
    }

    final class Coordinator: NSObject, QLPreviewControllerDataSource,
                             QLPreviewControllerDelegate {
        var url: URL?
        var clear: () -> Void = {}
        /// Quick Look or the picture viewer, whichever shows the file.
        weak var preview: UIViewController?

        func present(_ url: URL, from host: UIViewController, quickLook: Bool = false) {
            let picture = !quickLook && NotebookPictureViewer.canShow(url)
            if let viewer = preview as? NotebookPictureViewer, viewer.isClosing,
               viewer.presentingViewController != nil {
                // Its close would clear this file, so this waits until
                // it's gone.
                viewer.handOff = { [weak self, weak host] in
                    guard let self, let host, self.url == url else { return }
                    self.present(url, from: host)
                }
                return
            }
            if let preview, preview.presentingViewController != nil, !preview.isBeingDismissed {
                if let quickLook = preview as? QLPreviewController, !picture {
                    quickLook.reloadData()
                    return
                }
                if let viewer = preview as? NotebookPictureViewer, picture {
                    viewer.load(url)
                    return
                }
                // The other kind shows this file, so this one makes way
                // without clearing it.
                self.preview = nil
                preview.presentingViewController?.dismiss(animated: false)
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
            let preview: UIViewController
            if picture {
                let viewer = NotebookPictureViewer(url: url) { [weak self] viewer in
                    guard viewer === self?.preview else { return }
                    self?.closed()
                }
                viewer.unreadable = { [weak self, weak host] url in
                    guard let self, let host, self.url == url else { return }
                    self.present(url, from: host, quickLook: true)
                }
                preview = viewer
            } else {
                let quickLook = QLPreviewController()
                quickLook.dataSource = self
                quickLook.delegate = self
                quickLook.modalPresentationStyle = .fullScreen
                quickLook.modalTransitionStyle = .crossDissolve
                let type = UTType(filenameExtension: url.pathExtension)
                if type?.conforms(to: .image) == true
                    || type?.conforms(to: .audiovisualContent) == true {
                    quickLook.overrideUserInterfaceStyle = .dark
                }
                preview = quickLook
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
            closed()
        }

        private func closed() {
            url = nil
            clear()
        }
    }
}
#endif
