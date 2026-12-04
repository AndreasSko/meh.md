import SwiftUI

enum NotebookSidebarPalette {
    /// The library sits on the same paper as notes; the Recents card stays
    /// a lighter sheet on top.
    static var background: Color { MehStyle.paperColor }

    static var recents: Color {
        #if os(macOS)
        Color(nsColor: .controlBackgroundColor)
        #else
        Color(uiColor: .secondarySystemGroupedBackground)
        #endif
    }

    /// The open note's Files row. It matches the List's unfocused selection,
    /// so a note opened from Recents, search or links looks the same as one
    /// opened from its row.
    static var openNote: Color {
        #if os(macOS)
        Color(nsColor: .unemphasizedSelectedContentBackgroundColor)
        #else
        Color(uiColor: .systemGray4)
        #endif
    }
}

/// Marks a row in the iPad sidebar, such as the open note, with one
/// rounded fill inside the row, so Files, Recents and search look alike.
struct NotebookRowHighlight: View {
    let color: Color
    var inset: CGFloat = 8

    var body: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(color)
            .padding(.horizontal, inset)
            .padding(.vertical, 1)
    }
}

#if os(iOS)
/// The sidebar and the note share one paper color, so the edge between them
/// needs a line to show where the sidebar ends and where to drag its width.
struct NotebookSidebarDivider: View {
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Color(uiColor: .separator)
            .frame(width: 1 / displayScale)
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
#endif

/// A folder with a quick, slightly tilted highlighter stroke underneath, so
/// folders stand out from notes without filling every row with color. Every
/// folder gets the same stroke, so it never reads as a favorite.
struct NotebookFolderIcon: View {
    let systemName: String
    /// An encrypted folder carries a small lock.
    var isLocked = false
    @Environment(\.mehPalette) private var palette
    @ScaledMetric(relativeTo: .body) private var strokeHeight = 3.5
    @ScaledMetric(relativeTo: .body) private var lockSize = 9.0

    var body: some View {
        Image(systemName: systemName)
            .overlay(alignment: .bottomTrailing) {
                if isLocked {
                    Image(systemName: "lock.fill")
                        .font(.system(size: lockSize, weight: .bold))
                        .padding(lockSize * 0.22)
                        .background(.background, in: .circle)
                        .offset(x: lockSize * 0.55, y: lockSize * 0.33)
                        .accessibilityLabel("Encrypted")
                }
            }
            .background(alignment: .bottom) {
                RoundedRectangle(cornerRadius: strokeHeight / 2)
                    .fill(palette.highlighterColor.opacity(0.8))
                    .frame(height: strokeHeight)
                    .padding(.horizontal, -2)
                    .rotationEffect(.degrees(-2))
                    .offset(y: strokeHeight * 0.4)
            }
    }
}

/// The end of the file list: the face and how many notes there are. It's the
/// one face you see every day that also changes its mood on tap.
struct NotebookLibraryFooter: View {
    let noteCount: Int
    var fileCount = 0
    var faceFrameChanged: (CGRect) -> Void = { _ in }

    var body: some View {
        VStack(spacing: 2) {
            MehFace(mood: .neutral, size: 17)
                .onGeometryChange(for: CGRect.self) {
                    $0.frame(in: .global)
                } action: { faceFrameChanged($0) }
            Text(NotebookLibraryFooter.counts(notes: noteCount, files: fileCount))
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity)
        .padding(.top, 16)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("notebook-library-footer")
    }

    /// "4 notes", or "1 note · 3 files" once a notebook holds files.
    static func counts(notes: Int, files: Int) -> String {
        let noteText = notes == 1 ? "1 note" : "\(notes) notes"
        guard files > 0 else { return noteText }
        return noteText + " · " + (files == 1 ? "1 file" : "\(files) files")
    }
}

struct NotebookSectionToggle: View {
    let title: LocalizedStringResource
    let isExpanded: Bool
    let identifier: String
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 8)
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.caption2.weight(.semibold))
            }
            .foregroundStyle(Color.secondary)
            .frame(minHeight: minimumHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
        .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
    }

    private var minimumHeight: CGFloat {
        #if os(macOS)
        28
        #else
        44
        #endif
    }
}

struct NotebookRecentRow: View {
    let title: String
    let preview: String
    var isLocked = false
    let isPinned: Bool
    let isCurrent: Bool
    let showsDivider: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.body.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if isLocked {
                            Image(systemName: "lock")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("Encrypted")
                        }
                        if isPinned {
                            Spacer(minLength: 4)
                            Image(systemName: "pin.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Text(preview)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 12)
            if showsDivider {
                Divider()
            }
        }
        .padding(.horizontal, 14)
        #if os(iOS)
        // The Mac marks the open note with its native list selection.
        .background {
            if isCurrent {
                NotebookRowHighlight(color: NotebookSidebarPalette.openNote, inset: 6)
            }
        }
        #endif
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityValue(
            [isPinned ? "Pinned" : nil, isCurrent ? "Current note" : nil]
                .compactMap { $0 }.joined(separator: ", ")
        )
    }
}

enum NotebookRecentCardPosition {
    case only
    case first
    case middle
    case last
}

struct NotebookRecentCardBackground: View {
    let position: NotebookRecentCardPosition

    var body: some View {
        UnevenRoundedRectangle(
            topLeadingRadius: topRadius,
            bottomLeadingRadius: bottomRadius,
            bottomTrailingRadius: bottomRadius,
            topTrailingRadius: topRadius
        )
        .fill(NotebookSidebarPalette.recents)
    }

    private var topRadius: CGFloat {
        switch position {
        case .only, .first: 16
        case .middle, .last: 0
        }
    }

    private var bottomRadius: CGFloat {
        switch position {
        case .only, .last: 16
        case .first, .middle: 0
        }
    }
}

#if os(macOS)
/// iPhone and iPad keep Settings and Trash in the sidebar's More menu.
struct NotebookSidebarControls: View {
    let busy: Bool
    let showSettings: () -> Void
    let showTrash: () -> Void

    var body: some View {
        HStack {
            NotebookFloatingButton(
                title: "Settings", symbol: "gearshape",
                identifier: "notebook-settings", action: showSettings
            )
            Spacer(minLength: 0)
            NotebookFloatingButton(
                title: "Trash", symbol: "trash",
                identifier: "notebook-trash-toggle", action: showTrash
            )
        }
        .disabled(busy)
        .padding(12)
    }
}

private struct NotebookFloatingButton: View {
    let title: LocalizedStringResource
    let symbol: String
    let identifier: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label { Text(title) } icon: { Image(systemName: symbol) }
                .labelStyle(.iconOnly)
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 36, height: 36)
                .contentShape(Circle())
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .help(Text(title))
        .accessibilityIdentifier(identifier)
    }
}
#endif
