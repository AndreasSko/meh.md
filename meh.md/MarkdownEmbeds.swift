import Foundation
import ImageIO
import NoteCore
import ObjectiveC
import SwiftUI

#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// What an embed such as `![](tram.jpg)` shows in Live Preview. The
/// scene decides, since only it knows the notebook's files.
enum MarkdownEmbedContent: Equatable {
    /// A file on this device whose bytes ImageIO can read.
    case image(url: URL, pixelSize: CGSize, name: String)
    /// Any other file, or an image not downloaded yet.
    case file(name: String, detail: String, symbol: String)
    /// A path that reaches no file, or a file in the Trash.
    case missing(name: String, reason: String)
}

/// An embed alone on its line. The source stays in the text; Live Preview
/// collapses it while the caret is elsewhere, and the image or card sits in
/// the space the line keeps below itself.
struct MarkdownEmbedBlock: Equatable {
    /// The line without its line break.
    let line: NSRange
    let occurrence: NotebookLinkOccurrence
    /// The link around the image, as in `[![](tram.jpg)](https://…)`,
    /// which a tap opens instead of the file.
    let link: NotebookLinkOccurrence?
    let content: MarkdownEmbedContent
    let size: CGSize
    /// Space between the line and the block, and below the block.
    let gap: CGFloat

    /// Beside "Open Link" for an embed inside a link.
    var openFileTitle: String {
        if case .image = content { return String(localized: "Open Image") }
        return String(localized: "Open File")
    }

    var accessibilityLabel: String {
        let alt = occurrence.kind == .markdown ? occurrence.label ?? "" : ""
        switch content {
        case .image(_, _, let name): return alt.isEmpty ? name : alt
        case .file(let name, let detail, _): return "\(name), \(detail)"
        case .missing(let name, let reason): return "\(name), \(reason)"
        }
    }
}

enum MarkdownEmbeds {
    static func hasMarker(in text: String) -> Bool {
        text.utf8.contains(UInt8(ascii: "!"))
            && (text as NSString).range(of: "![", options: .literal).location != NSNotFound
    }

    /// Embeds that are alone on their line, apart from up to three spaces
    /// of indentation, or that are all of a link's label there. Embeds
    /// inside a sentence, list or quote stay text.
    static func lines(
        in text: String, occurrences: [NotebookLinkOccurrence]? = nil
    ) -> [(line: NSRange, occurrence: NotebookLinkOccurrence, link: NotebookLinkOccurrence?)] {
        let all = occurrences ?? (hasMarker(in: text) ? NotebookLinkParser.parse(text) : [])
        guard !all.isEmpty else { return [] }
        let source = text as NSString
        var result: [(NSRange, NotebookLinkOccurrence, NotebookLinkOccurrence?)] = []
        for (index, embed) in all.enumerated() where embed.isEmbed {
            // The parser lists a link just before the image that is its label.
            var wrapping: NotebookLinkOccurrence?
            if index > 0, case let link = all[index - 1], link.kind == .markdown, !link.isEmbed,
               link.range.location == embed.range.location - 1,
               (link.label as NSString?)?.length == embed.range.length {
                wrapping = link
            }
            let occurrence = wrapping ?? embed
            var line = source.lineRange(for: NSRange(location: occurrence.range.location, length: 0))
            while line.length > 0, [10, 13, 0x85, 0x2028, 0x2029]
                .contains(source.character(at: NSMaxRange(line) - 1)) {
                line.length -= 1
            }
            // A line break inside the link, such as a lone CR, leaves it
            // spanning two lines.
            guard NSMaxRange(occurrence.range) <= NSMaxRange(line) else { continue }
            let before = source.substring(with: NSRange(
                location: line.location, length: occurrence.range.location - line.location))
            let after = source.substring(with: NSRange(
                location: NSMaxRange(occurrence.range),
                length: NSMaxRange(line) - NSMaxRange(occurrence.range)))
            guard before.count <= 3, before.allSatisfy({ $0 == " " }),
                  after.allSatisfy({ $0 == " " || $0 == "\t" }) else { continue }
            result.append((line, embed, wrapping))
        }
        return result
    }

    /// A width someone wrote, as in Obsidian's `![[tram.jpg|300]]` or
    /// `![Tram|300](tram.jpg)`. The app never writes one.
    static func requestedWidth(of occurrence: NotebookLinkOccurrence) -> CGFloat? {
        guard let label = occurrence.label,
              let size = label.split(separator: "|").last.map(String.init) ?? Optional(label),
              let match = size.wholeMatch(of: /\s*(\d{1,5})(?:x\d{1,5})?\s*/),
              let width = Double(match.1), width > 0 else { return nil }
        return CGFloat(width)
    }

    /// An image at its own size in points, never wider than the text and
    /// no taller than `maxHeight`.
    static func imageSize(pixels: CGSize, scale: CGFloat, requestedWidth: CGFloat?,
                          available: CGFloat, maxHeight: CGFloat) -> CGSize {
        guard pixels.width > 0, pixels.height > 0, available > 0 else {
            return CGSize(width: max(1, available), height: 1)
        }
        let aspect = pixels.height / pixels.width
        var width = min(requestedWidth ?? pixels.width / max(1, scale), available)
        var height = width * aspect
        if height > maxHeight {
            height = maxHeight
            width = height / aspect
        }
        return CGSize(width: max(1, width.rounded()), height: max(1, height.rounded()))
    }

    /// The card's labels follow the system text size, so its height does.
    static var cardFonts: (name: PlatformFont, detail: PlatformFont) {
        #if os(macOS)
        (.systemFont(ofSize: NSFont.systemFontSize, weight: .medium),
         .systemFont(ofSize: NSFont.smallSystemFontSize))
        #else
        (UIFont.preferredFont(forTextStyle: .body).withWeight(.medium),
         .preferredFont(forTextStyle: .footnote))
        #endif
    }

    static func cardSize(available: CGFloat) -> CGSize {
        let fonts = cardFonts
        return CGSize(width: max(1, min(available, 420)),
                      height: (lineHeight(fonts.name) + lineHeight(fonts.detail) + 22).rounded())
    }

    static func blocks(
        in text: String, occurrences: [NotebookLinkOccurrence],
        resolve: (NotebookLinkOccurrence) -> MarkdownEmbedContent?,
        available: CGFloat, maxHeight: CGFloat, scale: CGFloat, bodyFont: PlatformFont
    ) -> [MarkdownEmbedBlock] {
        guard available.isFinite, available > 0 else { return [] }
        let gap = (bodyFont.pointSize * 0.5).rounded()
        return lines(in: text, occurrences: occurrences).compactMap { line, occurrence, link in
            guard let content = resolve(occurrence) else { return nil }
            let size: CGSize = switch content {
            case .image(_, let pixels, _):
                imageSize(pixels: pixels, scale: scale,
                          requestedWidth: requestedWidth(of: occurrence),
                          available: available, maxHeight: maxHeight)
            case .file, .missing:
                cardSize(available: available)
            }
            return MarkdownEmbedBlock(line: line, occurrence: occurrence, link: link,
                                      content: content,
                                      size: size, gap: gap)
        }
    }

    static func lineHeight(_ font: PlatformFont) -> CGFloat {
        font.ascender - font.descender + font.leading
    }

    /// The pixel size of an image file, read from its header only.
    static func pixelSize(of url: URL) -> CGSize? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Double,
              let height = properties[kCGImagePropertyPixelHeight] as? Double,
              width > 0, height > 0 else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? UInt32 ?? 1
        // Orientations 5–8 turn the picture by 90°.
        return orientation >= 5 ? CGSize(width: height, height: width)
            : CGSize(width: width, height: height)
    }

    /// Room below each embed line for its block.
    static func apply(_ blocks: [MarkdownEmbedBlock], to text: NSMutableAttributedString,
                      sourceRange: NSRange) {
        for block in blocks {
            let overlap = NSIntersectionRange(block.line, sourceRange)
            guard overlap.length > 0 || (block.line.length == 0
                && NSLocationInRange(block.line.location, sourceRange)) else { continue }
            let local = NSRange(location: overlap.location - sourceRange.location,
                                length: max(overlap.length, 0))
            guard local.length > 0 else { continue }
            let current = text.attribute(.paragraphStyle, at: local.location,
                                         effectiveRange: nil) as? NSParagraphStyle
            let style = (current?.mutableCopy() as? NSMutableParagraphStyle)
                ?? NSMutableParagraphStyle()
            style.paragraphSpacing += block.gap + block.size.height
            text.addAttribute(.paragraphStyle, value: style, range: local)
        }
    }
}

// MARK: Overlays

nonisolated(unsafe) private var embedOverlayControllerKey: UInt8 = 0

extension MarkdownTextView {
    private var markdownEmbedOverlayController: MarkdownEmbedOverlayController {
        if let controller = objc_getAssociatedObject(self, &embedOverlayControllerKey)
            as? MarkdownEmbedOverlayController { return controller }
        let controller = MarkdownEmbedOverlayController(textView: self)
        objc_setAssociatedObject(self, &embedOverlayControllerKey, controller,
                                 .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return controller
    }

    func updateMarkdownEmbedOverlays() {
        markdownEmbedOverlayController.update()
    }

    /// Shows a small popover pointing at a link: at its card when it has
    /// one, else at its text. `content` gets the action that closes it.
    func presentMarkdownPopover(
        for occurrence: NotebookLinkOccurrence,
        content: (@escaping () -> Void) -> AnyView
    ) -> Bool {
        guard let rect = markdownAnchorRect(for: occurrence) else { return false }
        #if os(macOS)
        let popover = NSPopover()
        popover.behavior = .transient
        let host = NSHostingController(rootView: content { [weak popover] in
            popover?.performClose(nil)
        })
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
        popover.show(relativeTo: rect, of: self, preferredEdge: .maxY)
        #else
        var presenter = window?.rootViewController
        while let next = presenter?.presentedViewController { presenter = next }
        guard let presenter else { return false }
        weak var shown: UIViewController?
        let host = UIHostingController(rootView: content { shown?.dismiss(animated: true) })
        shown = host
        host.sizingOptions = .preferredContentSize
        host.modalPresentationStyle = .popover
        if let popover = host.popoverPresentationController {
            popover.sourceView = self
            popover.sourceRect = rect
            popover.permittedArrowDirections = [.up, .down]
            popover.delegate = MarkdownPopoverAdaptation.shared
        }
        presenter.present(host, animated: true)
        #endif
        return true
    }

    private func markdownAnchorRect(for occurrence: NotebookLinkOccurrence) -> CGRect? {
        if let card = markdownEmbedOverlayController.views.first(where: {
            $0.shows(occurrence)
        }) { return card.frame }
        let range = occurrence.range
        #if os(macOS)
        guard let window else { return nil }
        let screen = firstRect(forCharacterRange: range, actualRange: nil)
        guard !screen.isEmpty else { return nil }
        return convert(window.convertFromScreen(screen), from: nil)
        #else
        guard let start = position(from: beginningOfDocument, offset: range.location),
              let end = position(from: start, offset: range.length),
              let textRange = textRange(from: start, to: end) else { return nil }
        let rect = firstRect(for: textRange)
        return rect.isNull || rect.isEmpty ? nil : rect
        #endif
    }

    /// Whether a point falls on an image or file card, which handle their
    /// own taps.
    func markdownEmbedOverlay(at point: CGPoint) -> Bool {
        markdownEmbedOverlayController.views.contains { $0.frame.contains(point) }
    }

    /// The display scale the embeds are sized for.
    var markdownDisplayScale: CGFloat {
        #if os(macOS)
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        #else
        traitCollection.displayScale > 0 ? traitCollection.displayScale : 2
        #endif
    }
}

@MainActor
private final class MarkdownEmbedOverlayController {
    private weak var textView: MarkdownTextView?
    private var byKey: [String: MarkdownEmbedView] = [:]

    var views: [MarkdownEmbedView] { Array(byKey.values) }

    init(textView: MarkdownTextView) {
        self.textView = textView
    }

    func update() {
        guard let textView else { return }
        let blocks = textView.markdownSyntaxCache.embedBlocks
        let frames = blocks.isEmpty ? [:] : frames(for: blocks, in: textView)
        var kept: [String: MarkdownEmbedView] = [:]
        // Keyed by what they show, so typing above an image keeps its view.
        var seen: [String: Int] = [:]
        for block in blocks {
            let destination = block.occurrence.destination
            seen[destination, default: 0] += 1
            guard let frame = frames[block.line.location] else { continue }
            let key = "\(destination)|\(seen[destination]!)"
            let view = byKey.removeValue(forKey: key) ?? {
                let view = MarkdownEmbedView()
                textView.addSubview(view)
                return view
            }()
            view.configure(block: block) { [weak textView] occurrence, action in
                textView?.handleEmbedAction(action, occurrence: occurrence)
            }
            if view.frame != frame { view.frame = frame }
            kept[key] = view
        }
        for view in byKey.values { view.removeFromSuperview() }
        byKey = kept
    }

    private func frames(for blocks: [MarkdownEmbedBlock],
                        in textView: MarkdownTextView) -> [Int: CGRect] {
        guard let manager = textView.textLayoutManager,
              let content = manager.textContentManager else { return [:] }
        #if os(macOS)
        guard let container = textView.textContainer else { return [:] }
        let origin = textView.textContainerOrigin
        #else
        let container = textView.textContainer
        let origin = CGPoint(x: textView.textContainerInset.left,
                             y: textView.textContainerInset.top)
        #endif
        let byLine = Dictionary(blocks.map { ($0.line.location, $0) },
                                uniquingKeysWith: { first, _ in first })
        let lastLine = blocks.map(\.line.location).max() ?? 0
        let firstLine = blocks.map(\.line.location).min() ?? 0
        guard let start = manager.location(content.documentRange.location,
                                           offsetBy: firstLine) else { return [:] }
        var frames: [Int: CGRect] = [:]
        manager.enumerateTextLayoutFragments(from: start, options: [.ensuresLayout]) { fragment in
            let location = content.offset(from: content.documentRange.location,
                                          to: fragment.rangeInElement.location)
            if let block = byLine[location] {
                let frame = fragment.layoutFragmentFrame
                // The last paragraph also carries an empty line for its
                // trailing newline, laid out below the spacing.
                let lines = fragment.textLineFragments
                let lineBottom = (lines.last { $0.characterRange.length > 0 } ?? lines.last).map {
                    frame.minY + $0.typographicBounds.maxY
                } ?? frame.minY
                frames[location] = CGRect(
                    x: origin.x + container.lineFragmentPadding,
                    y: origin.y + lineBottom + block.gap,
                    width: block.size.width, height: block.size.height)
            }
            return location <= lastLine
        }
        return frames
    }
}

enum MarkdownEmbedAction { case open, showMarkdown }

extension MarkdownTextView {
    fileprivate func handleEmbedAction(_ action: MarkdownEmbedAction,
                                       occurrence: NotebookLinkOccurrence) {
        switch action {
        case .open:
            markdownLinkNavigation?.openLink?(occurrence)
        case .showMarkdown:
            #if os(macOS)
            window?.makeFirstResponder(self)
            setSelectedRange(NSRange(location: NSMaxRange(occurrence.range), length: 0))
            #else
            guard isEditable else { return }
            becomeFirstResponder()
            selectedRange = NSRange(location: NSMaxRange(occurrence.range), length: 0)
            #endif
        }
    }
}

/// An image, or a card with a file's symbol, name and kind. Tapping it
/// opens the file in Quick Look, or the link around it.
@MainActor
final class MarkdownEmbedView: PlatformView {
    private var block: MarkdownEmbedBlock?

    func shows(_ occurrence: NotebookLinkOccurrence) -> Bool {
        block?.occurrence == occurrence || block?.link == occurrence
    }
    private var action: ((NotebookLinkOccurrence, MarkdownEmbedAction) -> Void)?
    private let imageLayer = CALayer()
    private let symbol = PlatformImageView()
    private let name = PlatformLabel()
    private let detail = PlatformLabel()
    private var loadedImage: (url: URL, side: CGFloat)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        #if os(macOS)
        wantsLayer = true
        name.isEditable = false; name.isBordered = false; name.drawsBackground = false
        detail.isEditable = false; detail.isBordered = false; detail.drawsBackground = false
        name.lineBreakMode = .byTruncatingMiddle
        detail.lineBreakMode = .byTruncatingTail
        #else
        name.lineBreakMode = .byTruncatingMiddle
        isAccessibilityElement = true
        accessibilityTraits = [.button]
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
        addInteraction(UIContextMenuInteraction(delegate: self))
        #endif
        imageLayer.contentsGravity = .resizeAspectFill
        imageLayer.masksToBounds = true
        layerView.addSublayer(imageLayer)
        for view in [symbol, name, detail] as [PlatformView] { addSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    private var layerView: CALayer {
        #if os(macOS)
        layer!
        #else
        layer
        #endif
    }

    func configure(block: MarkdownEmbedBlock,
                   action: @escaping (NotebookLinkOccurrence, MarkdownEmbedAction) -> Void) {
        self.action = action
        guard block != self.block else { return }
        self.block = block
        let card: Bool
        let layer = layerView
        layer.cornerRadius = 10
        layer.masksToBounds = true
        switch block.content {
        case .image(let url, _, _):
            card = false
            layer.borderWidth = 0
            layer.backgroundColor = PlatformColor.secondaryFill.cgColor
            loadImage(url, side: max(block.size.width, block.size.height))
        case .file(let fileName, let kind, let symbolName):
            card = true
            show(symbolName, fileName, kind, warning: false)
        case .missing(let fileName, let reason):
            card = true
            show("questionmark.circle", fileName, reason, warning: true)
        }
        imageLayer.isHidden = card
        symbol.isHidden = !card
        name.isHidden = !card
        detail.isHidden = !card
        if card { imageLayer.contents = nil; loadedImage = nil }
        setAccessibility(label: block.accessibilityLabel, isImage: !card,
                         isLink: block.link != nil)
        needsLayoutUpdate()
    }

    private func show(_ symbolName: String, _ fileName: String, _ kind: String, warning: Bool) {
        let layer = layerView
        layer.backgroundColor = PlatformColor.cardBackground.cgColor
        layer.borderWidth = warning ? 1 : 0.5
        layer.borderColor = (warning ? PlatformColor.systemOrange.withAlphaComponent(0.6)
                             : PlatformColor.separatorColor).cgColor
        #if os(macOS)
        symbol.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 22, weight: .regular))
        symbol.contentTintColor = .secondaryLabelColor
        name.stringValue = fileName
        name.font = MarkdownEmbeds.cardFonts.name
        detail.stringValue = kind
        detail.font = MarkdownEmbeds.cardFonts.detail
        detail.textColor = warning ? .systemOrange : .secondaryLabelColor
        #else
        symbol.image = UIImage(systemName: symbolName,
                               withConfiguration: UIImage.SymbolConfiguration(textStyle: .title2))
        symbol.tintColor = .secondaryLabel
        symbol.contentMode = .center
        name.text = fileName
        name.font = MarkdownEmbeds.cardFonts.name
        name.adjustsFontForContentSizeCategory = true
        detail.text = kind
        detail.font = MarkdownEmbeds.cardFonts.detail
        detail.adjustsFontForContentSizeCategory = true
        detail.textColor = warning ? .systemOrange : .secondaryLabel
        #endif
    }

    /// `side` is the longer side shown, which the thumbnail limit applies to.
    private func loadImage(_ url: URL, side: CGFloat) {
        let scale = (superview as? MarkdownTextView)?.markdownDisplayScale ?? 2
        if let loadedImage, loadedImage.url == url, loadedImage.side >= side { return }
        loadedImage = (url, side)
        let pixels = Int((side * scale).rounded(.up))
        Task.detached(priority: .userInitiated) {
            let image = Self.thumbnail(of: url, maxPixels: pixels)
            await MainActor.run { [weak self] in
                guard let self, self.loadedImage?.url == url else { return }
                self.imageLayer.contents = image
                self.layerView.backgroundColor = nil
            }
        }
    }

    nonisolated private static func thumbnail(of url: URL, maxPixels: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixels),
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private func setAccessibility(label: String, isImage: Bool, isLink: Bool) {
        #if os(macOS)
        setAccessibilityElement(true)
        setAccessibilityRole(isLink ? .link : .button)
        setAccessibilityLabel(label)
        #else
        accessibilityLabel = label
        accessibilityTraits = isLink ? .link : .button
        if isImage { accessibilityTraits.insert(.image) }
        accessibilityHint = isLink ? String(localized: "Opens the link")
            : String(localized: "Opens the file")
        #endif
    }

    private func layoutContent() {
        imageLayer.frame = bounds
        let height = bounds.height
        let symbolWidth: CGFloat = 40
        symbol.frame = CGRect(x: 10, y: 0, width: symbolWidth, height: height)
        let textX = symbol.frame.maxX + 8
        let textWidth = max(0, bounds.width - textX - 12)
        let nameHeight = (name.font.map(MarkdownEmbeds.lineHeight) ?? 20).rounded(.up) + 2
        let detailHeight = (detail.font.map(MarkdownEmbeds.lineHeight) ?? 16).rounded(.up) + 2
        let top = ((height - nameHeight - detailHeight) / 2).rounded()
        name.frame = CGRect(x: textX, y: top, width: textWidth, height: nameHeight)
        detail.frame = CGRect(x: textX, y: top + nameHeight, width: textWidth,
                              height: detailHeight)
    }

    #if os(macOS)
    override var isFlipped: Bool { true }
    override func layout() { super.layout(); layoutContent() }
    private func needsLayoutUpdate() { needsLayout = true }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        guard let block, bounds.contains(convert(event.locationInWindow, from: nil))
        else { return }
        action?(block.link ?? block.occurrence, .open)
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        if block?.link != nil {
            menu.addItem(withTitle: String(localized: "Open Link"),
                         action: #selector(openFromMenu), keyEquivalent: "").target = self
            menu.addItem(withTitle: block?.openFileTitle ?? "",
                         action: #selector(openFileFromMenu), keyEquivalent: "").target = self
        } else {
            menu.addItem(withTitle: String(localized: "Open"), action: #selector(openFromMenu),
                         keyEquivalent: "").target = self
        }
        menu.addItem(withTitle: String(localized: "Show Markdown"),
                     action: #selector(showMarkdownFromMenu), keyEquivalent: "").target = self
        return menu
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func accessibilityPerformPress() -> Bool {
        guard let block else { return false }
        action?(block.link ?? block.occurrence, .open)
        return true
    }
    @objc private func openFromMenu() {
        if let block { action?(block.link ?? block.occurrence, .open) }
    }
    @objc private func openFileFromMenu() {
        if let block { action?(block.occurrence, .open) }
    }
    @objc private func showMarkdownFromMenu() {
        if let block { action?(block.link ?? block.occurrence, .showMarkdown) }
    }
    #else
    override func layoutSubviews() { super.layoutSubviews(); layoutContent() }
    private func needsLayoutUpdate() { setNeedsLayout() }
    @objc private func tapped() {
        if let block { action?(block.link ?? block.occurrence, .open) }
    }
    #endif
}

#if os(iOS)
/// Keeps a popover a popover on iPhone, where it would become a sheet.
private final class MarkdownPopoverAdaptation: NSObject,
    UIPopoverPresentationControllerDelegate {
    static let shared = MarkdownPopoverAdaptation()

    func adaptivePresentationStyle(for controller: UIPresentationController,
                                   traitCollection: UITraitCollection) -> UIModalPresentationStyle {
        .none
    }
}

extension MarkdownEmbedView: UIContextMenuInteractionDelegate {
    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                configurationForMenuAtLocation location: CGPoint)
        -> UIContextMenuConfiguration? {
        guard let block else { return nil }
        let occurrence = block.link ?? block.occurrence
        let editable = (superview as? MarkdownTextView)?.isEditable == true
        return UIContextMenuConfiguration(actionProvider: { [weak self] _ in
            var actions: [UIAction] = []
            if block.link != nil {
                actions.append(UIAction(title: String(localized: "Open Link"),
                                        image: UIImage(systemName: "link")) { _ in
                    self?.action?(occurrence, .open)
                })
                actions.append(UIAction(title: block.openFileTitle,
                                        image: UIImage(systemName: "eye")) { _ in
                    self?.action?(block.occurrence, .open)
                })
            } else {
                actions.append(UIAction(title: String(localized: "Open"),
                                        image: UIImage(systemName: "eye")) { _ in
                    self?.action?(occurrence, .open)
                })
            }
            if editable {
                actions.append(UIAction(title: String(localized: "Show Markdown"),
                                        image: UIImage(systemName: "chevron.left.forwardslash.chevron.right")) { _ in
                    self?.action?(occurrence, .showMarkdown)
                })
            }
            return UIMenu(children: actions)
        })
    }
}

private extension UIFont {
    func withWeight(_ weight: UIFont.Weight) -> UIFont {
        let descriptor = fontDescriptor.addingAttributes([
            .traits: [UIFontDescriptor.TraitKey.weight: weight],
        ])
        return UIFont(descriptor: descriptor, size: 0)
    }
}
#endif

#if os(macOS)
typealias PlatformView = NSView
typealias PlatformImageView = NSImageView
typealias PlatformLabel = NSTextField
private extension NSColor {
    static var secondaryFill: NSColor { .quaternaryLabelColor }
    static var cardBackground: NSColor { .textColor.withAlphaComponent(0.04) }
}
#else
typealias PlatformView = UIView
typealias PlatformImageView = UIImageView
typealias PlatformLabel = UILabel
private extension UIColor {
    static var secondaryFill: UIColor { .quaternarySystemFill }
    static var cardBackground: UIColor { .label.withAlphaComponent(0.04) }
    static var separatorColor: UIColor { .separator }
}
#endif
