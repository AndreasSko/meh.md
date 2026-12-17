#if os(iOS)
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// A picture full screen, as in Photos: pinch or double-tap to zoom, tap
/// for the buttons, swipe down to close. Quick Look draws its preview in
/// another process and keeps the touches on it, so it can't be swiped
/// away; files other than still pictures still open there.
final class NotebookPictureViewer: UIViewController, UIScrollViewDelegate,
                                   UIGestureRecognizerDelegate {
    /// A still picture this viewer can show; others open in Quick Look,
    /// such as an animated GIF or an SVG.
    static func canShow(_ url: URL) -> Bool {
        // ImageIO reads a PDF too, which belongs in Quick Look, as does
        // an SVG.
        guard let type = UTType(filenameExtension: url.pathExtension),
              type.conforms(to: .image), !type.conforms(to: .svg),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return false }
        return CGImageSourceGetCount(source) == 1
    }

    private(set) var url: URL
    /// The file of the picture on screen, which Share sends.
    private var shownURL: URL?
    private let closed: (NotebookPictureViewer) -> Void
    /// Set from the moment the viewer starts to close, as a swipe animates
    /// away before UIKit dismisses it.
    private(set) var isClosing = false
    /// Runs once the viewer is gone instead of `closed`, to show a file
    /// opened while it was closing.
    var handOff: (() -> Void)?
    /// Runs when the picture can't be read, so Quick Look can try it.
    var unreadable: ((URL) -> Void)?
    private let backdrop = UIView()
    private let scrollView = UIScrollView()
    private let imageView = UIImageView()
    private let closeButton = UIButton(configuration: .glass())
    private let shareButton = UIButton(configuration: .glass())
    private var showsButtons = true
    private var fittedSize = CGSize.zero
    private var loading: Task<Void, Never>?

    init(url: URL, closed: @escaping (NotebookPictureViewer) -> Void) {
        self.url = url
        self.closed = closed
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overFullScreen
        modalTransitionStyle = .crossDissolve
        overrideUserInterfaceStyle = .dark
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "notebook-picture-viewer"
        view.accessibilityViewIsModal = true
        backdrop.backgroundColor = .black
        backdrop.frame = view.bounds
        backdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(backdrop)

        scrollView.frame = view.bounds
        scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scrollView.delegate = self
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.decelerationRate = .fast
        view.addSubview(scrollView)
        imageView.isAccessibilityElement = true
        imageView.accessibilityTraits = .image
        scrollView.addSubview(imageView)
        shareButton.isEnabled = false

        configure(closeButton, symbol: "xmark", label: String(localized: "Close"), action: #selector(close))
        configure(shareButton, symbol: "square.and.arrow.up", label: String(localized: "Share"),
                  action: #selector(share))
        let guide = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            closeButton.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 16),
            closeButton.topAnchor.constraint(equalTo: guide.topAnchor, constant: 8),
            shareButton.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -16),
            shareButton.topAnchor.constraint(equalTo: guide.topAnchor, constant: 8),
        ])

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)
        let tap = UITapGestureRecognizer(target: self, action: #selector(toggleButtons))
        tap.require(toFail: doubleTap)
        scrollView.addGestureRecognizer(tap)
        let pan = UIPanGestureRecognizer(target: self, action: #selector(pan(_:)))
        // Two fingers pinch.
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        view.addGestureRecognizer(pan)

        load(url)
    }

    private func configure(_ button: UIButton, symbol: String, label: String, action: Selector) {
        button.configuration?.image = UIImage(systemName: symbol)
        button.configuration?.cornerStyle = .capsule
        button.accessibilityLabel = label
        button.addTarget(self, action: action, for: .primaryActionTriggered)
        button.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(button)
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 44),
            button.heightAnchor.constraint(equalToConstant: 44),
        ])
    }

    /// Shows another picture in place, for a file opened while one is up.
    func load(_ url: URL) {
        self.url = url
        loading?.cancel()
        // Twice the screen's pixels leaves room to zoom; a full 48 MP
        // photo would take about 190 MB.
        let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : 3
        let screen = max(view.bounds.width, view.bounds.height) * scale
        let maxPixels = min(4096, max(screen * 2, 2048))
        loading = Task { [weak self] in
            let image = await Task.detached(priority: .userInitiated) {
                Self.decode(url, maxPixels: maxPixels)
            }.value
            guard let self, !Task.isCancelled, self.url == url, !isClosing else { return }
            guard let image else {
                if let unreadable { closeQuietly { unreadable(url) } }
                return
            }
            show(image, of: url)
        }
    }

    private nonisolated static func decode(_ url: URL, maxPixels: CGFloat) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceShouldCacheImmediately: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxPixels,
              ] as CFDictionary)
        else { return nil }
        return UIImage(cgImage: image)
    }

    private func show(_ image: UIImage, of url: URL) {
        shownURL = url
        shareButton.isEnabled = true
        imageView.accessibilityLabel = url.lastPathComponent
        scrollView.zoomScale = 1
        imageView.image = image
        imageView.frame = CGRect(origin: .zero, size: image.size)
        scrollView.contentSize = image.size
        fittedSize = .zero
        view.setNeedsLayout()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard let image = imageView.image, image.size.width > 0, image.size.height > 0,
              fittedSize != scrollView.bounds.size else { return }
        let first = fittedSize == .zero
        fittedSize = scrollView.bounds.size
        let fit = min(fittedSize.width / image.size.width, fittedSize.height / image.size.height)
        // A zoomed-in picture keeps its zoom when the window is resized.
        let refit = first || !zoomedIn
        scrollView.minimumZoomScale = fit
        scrollView.maximumZoomScale = max(fit * 4, 1)
        if refit || scrollView.zoomScale < fit { scrollView.zoomScale = fit }
        center()
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) { center() }

    /// Keeps a picture smaller than the screen in its middle.
    private func center() {
        let size = scrollView.bounds.size
        let content = imageView.frame.size
        scrollView.contentInset = UIEdgeInsets(
            top: max(0, (size.height - content.height) / 2),
            left: max(0, (size.width - content.width) / 2),
            bottom: 0, right: 0)
    }

    private var zoomedIn: Bool {
        scrollView.zoomScale > scrollView.minimumZoomScale + 0.001
    }

    @objc private func doubleTap(_ tap: UITapGestureRecognizer) {
        if zoomedIn {
            scrollView.setZoomScale(scrollView.minimumZoomScale, animated: true)
            return
        }
        let scale = min(scrollView.minimumZoomScale * 2.5, scrollView.maximumZoomScale)
        let point = tap.location(in: imageView)
        let size = CGSize(width: scrollView.bounds.width / scale,
                          height: scrollView.bounds.height / scale)
        scrollView.zoom(to: CGRect(
            x: point.x - size.width / 2, y: point.y - size.height / 2,
            width: size.width, height: size.height), animated: true)
    }

    @objc private func toggleButtons() {
        // VoiceOver can't reach hidden buttons.
        guard !showsButtons || !UIAccessibility.isVoiceOverRunning else { return }
        showsButtons.toggle()
        UIView.animate(withDuration: 0.2) { [self] in
            for button in [closeButton, shareButton] { button.alpha = showsButtons ? 1 : 0 }
            setNeedsStatusBarAppearanceUpdate()
        }
    }

    override var prefersStatusBarHidden: Bool { !showsButtons }

    @objc private func close() {
        guard startClosing() else { return }
        dismissFromPresenter(animated: true)
    }

    /// Closes without animation and runs `next` once gone.
    private func closeQuietly(then next: @escaping () -> Void) {
        guard startClosing() else { return }
        handOff = handOff ?? next
        dismissFromPresenter(animated: false)
    }

    private func startClosing() -> Bool {
        guard !isClosing else { return false }
        isClosing = true
        loading?.cancel()
        return true
    }

    private func dismissFromPresenter(animated: Bool) {
        let done = { [self] in
            if let handOff { handOff() } else { closed(self) }
        }
        // Through the presenter, so an open Share sheet closes as well.
        guard let presenter = presentingViewController else { return done() }
        presenter.dismiss(animated: animated, completion: done)
    }

    @objc private func share() {
        guard let shownURL else { return }
        let activity = UIActivityViewController(
            activityItems: [shownURL], applicationActivities: nil)
        activity.popoverPresentationController?.sourceItem = shareButton
        present(activity, animated: true)
    }

    // MARK: Swipe down to close

    @objc private func pan(_ pan: UIPanGestureRecognizer) {
        let translation = pan.translation(in: view)
        let progress = min(1, max(0, translation.y) / (view.bounds.height / 2))
        switch pan.state {
        case .began:
            if showsButtons { toggleButtons() }
        case .changed:
            // The picture follows the finger and shrinks a little, as in
            // Photos, while the note shows through behind it.
            scrollView.transform = CGAffineTransform(
                translationX: translation.x, y: translation.y
            ).scaledBy(x: 1 - progress * 0.25, y: 1 - progress * 0.25)
            backdrop.alpha = 1 - progress
        case .ended where (pan.velocity(in: view).y > 500 || progress > 0.3) && startClosing():
            let velocity = pan.velocity(in: view)
            UIView.animate(withDuration: 0.25, delay: 0, options: .curveEaseOut) { [self] in
                scrollView.transform = scrollView.transform.translatedBy(
                    x: velocity.x * 0.1, y: view.bounds.height)
                scrollView.alpha = 0
                backdrop.alpha = 0
            } completion: { [self] _ in
                dismissFromPresenter(animated: false)
            }
        case .ended, .cancelled, .failed:
            UIView.animate(
                withDuration: 0.4, delay: 0, usingSpringWithDamping: 0.8,
                initialSpringVelocity: 0
            ) { [self] in
                scrollView.transform = .identity
                backdrop.alpha = 1
            }
        default:
            break
        }
    }

    func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        guard let pan = gesture as? UIPanGestureRecognizer else { return true }
        // A zoomed-in picture pans instead.
        let velocity = pan.velocity(in: view)
        return !zoomedIn && velocity.y > abs(velocity.x)
    }

    // MARK: Keyboard and VoiceOver

    override var canBecomeFirstResponder: Bool { true }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        becomeFirstResponder()
    }

    override var keyCommands: [UIKeyCommand]? {
        [UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(close))]
    }

    override func accessibilityPerformEscape() -> Bool {
        close()
        return true
    }
}
#endif
