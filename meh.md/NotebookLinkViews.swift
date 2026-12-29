import NoteCore
import SwiftUI
#if os(iOS)
import UIKit
#endif

struct NotebookLinkInsertionRequest: Identifiable {
    let id = UUID()
    let sourceID: UUID
    let text: String
    let range: NSRange
    let label: String
}

struct NotebookLinkPicker: View {
    let state: NotebookLinkState
    let replica: NotebookReplica
    let sourceID: UUID
    let select: (NotebookLinkNote) -> Void
    let insertURL: (String) -> Void
    @State private var query = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            let notes = state.suggestions(for: query, excluding: sourceID,
                                          recents: replica.allRecentNotes)
            List {
                if let error = state.error {
                    Text(error).foregroundStyle(.secondary)
                }
                if state.isLoading && state.notes.isEmpty {
                    ProgressView("Loading notes…")
                }
                if let url = URL(string: query),
                   ["https", "http", "mailto"].contains(url.scheme?.lowercased() ?? "") {
                    Button {
                        insertURL(query)
                    } label: {
                        Label("Link to \(query)", systemImage: "link")
                    }
                }
                ForEach(notes, id: \.id) { note in
                    Button { select(note) } label: {
                        NotebookLinkNoteLabel(note: note)
                    }
                    .accessibilityIdentifier("note-link-choice-\(note.id)")
                }
                if !state.isLoading && notes.isEmpty {
                    Text("No matching notes").foregroundStyle(.secondary)
                }
            }
            .searchable(text: $query, prompt: "Note name or web address")
            .navigationTitle("Add Link")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .task(id: replica.searchRevision.catalogHeads) {
            await state.refresh(replica: replica)
        }
        #if os(macOS)
        .frame(minWidth: 380, idealWidth: 460, minHeight: 350)
        #endif
    }
}

/// Include File: the notebook's files, to show one in the note, or a new
/// one from Photos or Files, which lands next to the note.
struct NotebookFilePicker: View {
    let state: NotebookLinkState
    let replica: NotebookReplica
    let select: (NotebookLinkNote) -> Void
    let add: (@escaping () async throws -> [URL]) -> Void
    @State private var query = ""
    @State private var choosingPhotos = false
    #if os(iOS)
    @State private var choosingFiles = false
    #endif
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            let files = state.suggestions(for: query, targets: .files)
            List {
                if let error = state.error {
                    Text(error).foregroundStyle(.secondary)
                }
                ForEach(files, id: \.id) { file in
                    Button { select(file) } label: {
                        HStack(spacing: 12) {
                            NotebookFileIcon(name: file.name)
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 3) {
                                NotebookFileName(name: file.name)
                                    .foregroundStyle(.primary)
                                if !file.path.isEmpty {
                                    Text(file.path).font(.caption).foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }
                    .accessibilityIdentifier("file-include-choice-\(file.id)")
                }
                if files.isEmpty {
                    Text(query.isEmpty && state.files.isEmpty
                         ? "This notebook has no files yet. Add one with +, or drop one into the note."
                         : "No matching files")
                        .foregroundStyle(.secondary)
                }
            }
            .searchable(text: $query, prompt: "File name")
            .navigationTitle("Include File")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) { addMenu }
            }
        }
        .task(id: replica.searchRevision.catalogHeads) {
            await state.refresh(replica: replica)
        }
        #if os(iOS)
        // The note keeps the keyboard under the sheet, and the + menu would
        // bring it back up over the list. Closing the sheet focuses the
        // note again.
        .onAppear {
            UIApplication.shared.sendAction(
                #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        }
        #endif
        .sheet(isPresented: $choosingPhotos) {
            NotebookPhotoPicker { results in
                choosingPhotos = false
                guard !results.isEmpty else { return }
                add { try await NotebookFileSources.loadPhotos(results) }
            }
            #if os(iOS)
            .ignoresSafeArea()
            #else
            .frame(minWidth: 640, minHeight: 480)
            #endif
        }
        #if os(iOS)
        .sheet(isPresented: $choosingFiles) {
            NotebookDocumentPicker { urls in
                choosingFiles = false
                guard !urls.isEmpty else { return }
                add { try await Task.detached { try NotebookFileSources.copyFiles(urls) }.value }
            }
            .ignoresSafeArea()
        }
        #endif
        #if os(macOS)
        .frame(minWidth: 380, idealWidth: 460, minHeight: 350)
        #endif
    }

    private var addMenu: some View {
        Menu {
            Button("Photo Library", systemImage: "photo.on.rectangle") {
                choosingPhotos = true
            }
            .accessibilityIdentifier("file-include-add-photos")
            #if os(macOS)
            Button("Choose File…", systemImage: "folder") {
                NotebookFileSources.chooseFiles { urls in
                    guard !urls.isEmpty else { return }
                    add { try await Task.detached { try NotebookFileSources.copyFiles(urls) }.value }
                }
            }
            .accessibilityIdentifier("file-include-add-files")
            #else
            Button("Files", systemImage: "folder") { choosingFiles = true }
                .accessibilityIdentifier("file-include-add-files")
            #endif
        } label: {
            Label("Add File", systemImage: "plus")
        }
        .accessibilityIdentifier("file-include-add")
    }
}

struct NotebookLinkNoteLabel: View {
    let note: NotebookLinkNote

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(NotebookNoteName.title(from: note.name))
                .foregroundStyle(.primary)
            if !note.path.isEmpty {
                Text(note.path).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}

struct NotebookBacklinksView: View {
    let state: NotebookLinkState
    let replica: NotebookReplica
    let noteID: UUID
    let open: (NotebookBacklink) -> Void
    @Environment(\.dismiss) private var dismiss

    private var backlinks: [NotebookBacklink] {
        state.hasBacklinkScope(replica: replica, targetID: noteID) ? state.backlinks : []
    }

    private var sourceNotes: [NotebookLinkNote] {
        let ids = Set(backlinks.map(\.sourceID))
        return state.notes.filter { ids.contains($0.id) }.sorted {
            $0.fullPath.localizedStandardCompare($1.fullPath) == .orderedAscending
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if state.hasBacklinkScope(replica: replica, targetID: noteID), let error = state.error {
                    Text(error).foregroundStyle(.secondary)
                }
                if !state.hasBacklinkScope(replica: replica, targetID: noteID)
                    || (state.isLoading && backlinks.isEmpty) {
                    ProgressView("Finding links…")
                        .accessibilityIdentifier("backlinks-loading")
                } else if backlinks.isEmpty {
                    ContentUnavailableView {
                        Label {
                            Text("No linked notes")
                        } icon: {
                            MehFace(mood: .neutral)
                        }
                    } description: {
                        Text("Links to this note will appear here.")
                    }
                }
                ForEach(sourceNotes, id: \.id) { source in
                    Section {
                        ForEach(backlinks.filter { $0.sourceID == source.id },
                                id: \.occurrence.range.location) { backlink in
                            Button { open(backlink) } label: {
                                Text(backlink.snippet)
                                    .foregroundStyle(.primary).lineLimit(3)
                            }
                            .accessibilityIdentifier("backlink-\(source.id)-\(backlink.occurrence.range.location)")
                        }
                    } header: {
                        NotebookLinkNoteLabel(note: source)
                    }
                }
                if state.hasBacklinkScope(replica: replica, targetID: noteID), state.unavailableCount > 0 {
                    Text("\(state.unavailableCount) notes are not available on this device yet. More links may appear when they download.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Linked from")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .task(id: replica.searchRevision) {
            await state.refresh(replica: replica, targetID: noteID)
        }
        #if os(macOS)
        .frame(minWidth: 400, idealWidth: 520, minHeight: 360)
        #endif
    }
}

/// A transient authoring control. One glass surface separates the choices
/// from the document; individual rows retain ordinary native button behavior.
struct NotebookLinkSuggestions: View {
    let notes: [NotebookLinkNote]
    let isLoading: Bool
    let selection: Int
    let headings: [String]
    let selectHeading: (String) -> Void
    let select: (NotebookLinkNote) -> Void
    /// A note to create when the query names one that doesn't exist yet.
    var newNoteTitle: String? = nil
    var isNewNoteSelected = false
    var createNote: () -> Void = {}
    /// Nothing typed yet, so the rows are the recent notes.
    var isRecent = false
    /// After `!`: the rows are files to include.
    var isEmbed = false
    let dismiss: () -> Void
    #if os(macOS)
    @ScaledMetric(relativeTo: .body) private var rowHeight: CGFloat = 40
    #else
    @ScaledMetric(relativeTo: .body) private var rowHeight: CGFloat = 56
    #endif

    private var selectedNoteID: UUID? {
        guard !notes.isEmpty, !isNewNoteSelected else { return nil }
        return notes[min(max(0, selection), notes.count - 1)].id
    }

    @Environment(\.notebookCompletionRoom) private var room

    /// Fewer rows when the space next to the caret line is short, such as
    /// a landscape iPhone at a large text size. Always at least one.
    private func visibleRows(_ preferred: Int, count: Int, reserved: CGFloat = 0) -> Int {
        let header: CGFloat = 40
        let fitting = Int((room - header - reserved) / rowHeight)
        return max(1, min(preferred, count, fitting))
    }

    private var selectedHeading: String? {
        headings.isEmpty ? nil : headings[min(max(0, selection), headings.count - 1)]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            NotebookLinkSuggestionsHeader(
                title: !headings.isEmpty ? "Link to heading" : isEmbed ? "Include file"
                    : isRecent ? "Recent" : "Link to note",
                dismiss: dismiss)
            if isLoading && notes.isEmpty && headings.isEmpty {
                ProgressView("Loading notes…").padding(16)
            } else if !headings.isEmpty {
                ScrollViewReader { scroll in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(headings, id: \.self) { heading in
                                NotebookLinkSuggestionRow(
                                    title: heading, subtitle: nil,
                                    systemImage: "number", isSelected: selectedHeading == heading,
                                    height: rowHeight
                                ) { selectHeading(heading) }
                                .id(heading)
                                .accessibilityIdentifier("link-heading-\(heading)")
                            }
                        }
                    }
                    .frame(height: rowHeight * CGFloat(visibleRows(3, count: headings.count)))
                    .scrollIndicators(.never)
                    .onChange(of: selectedHeading, initial: true) { _, heading in
                        if let heading { scroll.scrollTo(heading, anchor: .center) }
                    }
                }
            } else if notes.isEmpty, newNoteTitle == nil {
                Text(isEmbed ? "No matching files" : "No matching notes").font(.callout)
                    .foregroundStyle(.secondary).padding(16)
            } else {
                if !notes.isEmpty {
                    ScrollViewReader { scroll in
                        ScrollView {
                            LazyVStack(spacing: 0) {
                                ForEach(notes, id: \.id) { note in
                                    NotebookLinkSuggestionRow(
                                        title: note.isFile ? note.name
                                            : NotebookNoteName.title(from: note.name),
                                        subtitle: note.path.isEmpty ? nil : note.path,
                                        systemImage: note.isFile
                                            ? NotebookFiles.symbol(for: note.name) : "doc.text",
                                        isSelected: selectedNoteID == note.id,
                                        height: rowHeight
                                    ) { select(note) }
                                    .id(note.id)
                                    .accessibilityIdentifier("link-suggestion-\(note.id)")
                                }
                            }
                        }
                        .frame(height: rowHeight * CGFloat(visibleRows(
                            newNoteTitle == nil ? 3 : 2, count: notes.count,
                            reserved: newNoteTitle == nil ? 0 : rowHeight)))
                    .scrollIndicators(.never)
                        .onChange(of: selectedNoteID, initial: true) { _, id in
                            if let id { scroll.scrollTo(id, anchor: .center) }
                        }
                    }
                }
                if let newNoteTitle {
                    NotebookLinkSuggestionRow(
                        title: String(localized: "New Note “\(newNoteTitle)”"),
                        subtitle: nil, systemImage: "plus",
                        isSelected: isNewNoteSelected, height: rowHeight,
                        action: createNote
                    )
                    .accessibilityIdentifier("link-suggestion-new-note")
                }
            }
        }
        .padding(.bottom, 6)
        // A paper tint keeps the note behind from smudging the rows.
        .glassEffect(.regular.tint(MehStyle.paperColor.opacity(0.75)),
                     in: .rect(cornerRadius: notebookCompletionCornerRadius))
        .accessibilityIdentifier("note-link-suggestions")
    }
}

private struct NotebookLinkSuggestionsHeader: View {
    let title: LocalizedStringKey
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.leading, 16)
                .padding(.vertical, 8)
            Spacer(minLength: 0)
            // Escape closes it on the Mac, like other completion lists.
            #if !os(macOS)
            Button(action: dismiss) {
                Image(systemName: "xmark.circle.fill")
                    .font(.title3)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.trailing, 2)
            .accessibilityLabel("Dismiss suggestions")
            #endif
        }
        .padding(.top, 2)
    }
}

extension EnvironmentValues {
    /// Height a floating completion list may use next to the caret line.
    @Entry var notebookCompletionRoom: CGFloat = .infinity
}

#if os(macOS)
private let notebookCompletionCornerRadius: CGFloat = 12
#else
private let notebookCompletionCornerRadius: CGFloat = 20
#endif

/// Offers to finish a just-closed `[label]` as a link to the note it names.
struct NotebookLinkLabelChip: View {
    let title: String
    let action: () -> Void
    @Environment(\.mehPalette) private var palette

    var body: some View {
        Button(action: action) {
            Label(title.count > 40 ? title.prefix(39) + "…" : title, systemImage: "link")
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 3)
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .foregroundStyle(MehStyle.onHighlighterColor)
        .background(palette.highlighterColor, in: .capsule)
        .shadow(color: .black.opacity(0.12), radius: 3, y: 1)
        .accessibilityLabel("Link to \(title)")
        .accessibilityIdentifier("link-label-suggestion")
    }
}

/// Floats suggestions over the note at the caret, so the text stays in
/// view. A card sits under the caret's line, or above it near the bottom,
/// and keeps that side and its left edge while the completion lasts so it
/// doesn't jump around while typing. A chip sits right after the caret.
struct NotebookCaretPlacement<Content: View>: View {
    enum Style { case card, chip }

    let anchor: MarkdownCaretAnchor
    let style: Style
    /// Where the completion starts. A new one decides its place afresh.
    let key: Int
    @ViewBuilder let content: Content
    @State private var size = CGSize.zero
    @State private var left: CGFloat?
    @State private var above = false
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    #if os(iOS)
    private var margin: CGFloat { isCompact ? 8 : 12 }
    #else
    private let margin: CGFloat = 12
    #endif
    private let gap: CGFloat = 6

    var body: some View {
        GeometryReader { geometry in
            // The editor keeps the caret just above the keyboard, sometimes
            // inside the small gap it leaves there, so only a caret that has
            // scrolled clearly out of view hides the list.
            if let caret = anchor.caret, caret.maxY > anchor.visibleTop - caret.height,
               caret.minY < anchor.visibleBottom + caret.height {
                let side = side(caret: caret)
                let frame = frame(caret: caret, bounds: geometry.size, above: side.above,
                                  room: side.room)
                content
                    .environment(\.notebookCompletionRoom, side.room)
                    .frame(width: style == .card ? frame.width : nil)
                    .fixedSize(horizontal: style == .chip, vertical: true)
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
                    // Above the line the card hangs from its bottom edge, so
                    // a shorter list never slides over the line being typed.
                    .frame(width: frame.width, height: style == .card ? frame.height : nil,
                           alignment: side.above ? .bottom : .top)
                    .offset(x: frame.minX, y: frame.minY)
                    .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: frame.minY)
                    .transition(.opacity)
                    // The shown side is where the next decision starts from.
                    .onChange(of: side.above) { _, shown in above = shown }
            }
        }
        .onChange(of: key, initial: true) { _, _ in place() }
    }

    private var isCompact: Bool {
        #if os(iOS)
        sizeClass == .compact
        #else
        false
        #endif
    }

    /// Room that fits about three rows; with less below, the roomier side wins.
    private var comfortableRoom: CGFloat {
        #if os(macOS)
        170
        #else
        220
        #endif
    }

    private func place() {
        guard let caret = anchor.caret else { return }
        left = caret.minX
        let below = anchor.visibleBottom - caret.maxY - 2 * gap
        let aboveRoom = caret.minY - anchor.visibleTop - 2 * gap
        above = below < comfortableRoom && aboveRoom > below
    }

    /// Which side of the line the card takes, and the room there. The
    /// chosen side sticks until the card no longer fits; when neither side
    /// fits, the roomier one wins and the list gets shorter.
    private func side(caret: CGRect) -> (above: Bool, room: CGFloat) {
        let below = anchor.visibleBottom - caret.maxY - 2 * gap
        let aboveRoom = caret.minY - anchor.visibleTop - 2 * gap
        var flipped = above
        // Decide by room, not by the list's current height: a list already
        // shortened to fit would otherwise never move to the roomier side.
        if flipped, aboveRoom < comfortableRoom, below > aboveRoom { flipped = false }
        if !flipped, below < comfortableRoom, aboveRoom > below { flipped = true }
        return (flipped, min(600, max(0, flipped ? aboveRoom : below)))
    }

    private func frame(caret: CGRect, bounds: CGSize, above flipped: Bool,
                       room: CGFloat) -> CGRect {
        let height = size.height
        if style == .chip {
            let width = size.width
            if caret.maxX + gap + width <= bounds.width - margin {
                return CGRect(x: caret.maxX + gap, y: caret.midY - height / 2,
                              width: width, height: height)
            }
            // Keep it attached to the `]` it finishes.
            let x = max(margin, min(caret.maxX - width, bounds.width - margin - width))
            let below = caret.maxY + gap + height <= anchor.visibleBottom
            return CGRect(x: x, y: below ? caret.maxY + gap : caret.minY - gap - height,
                          width: width, height: height)
        }
        let width = isCompact ? bounds.width - 2 * margin : min(360, bounds.width - 2 * margin)
        // Line the rows' text up with the text being typed.
        let x = isCompact ? margin
            : max(margin, min((left ?? caret.minX) - 44, bounds.width - margin - width))
        let y = flipped ? caret.minY - gap - room : caret.maxY + gap
        return CGRect(x: x, y: y, width: width, height: room)
    }
}

private struct NotebookLinkSuggestionRow: View {
    let title: String
    let subtitle: String?
    let systemImage: String
    let isSelected: Bool
    let height: CGFloat
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: systemImage)
                    .foregroundStyle(.secondary)
                    .frame(width: 20)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.body).foregroundStyle(.primary)
                        .lineLimit(1)
                    if let subtitle {
                        Text(subtitle).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: height, alignment: .leading)
            .background(isSelected ? Color.primary.opacity(0.07) : .clear,
                        in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 6)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// While editing a snippet opened from a note, insert it there in one step.
struct NotebookSnippetReturnBar: View {
    let title: String
    let isEnabled: Bool
    let insert: () -> Void
    @Environment(\.mehPalette) private var palette

    var body: some View {
        HStack(spacing: 12) {
            Text("Snippet")
                .font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Button(action: insert) {
                Label("Insert into “\(title)”", systemImage: "text.badge.plus")
                    .lineLimit(1).truncationMode(.middle)
            }
            .buttonStyle(.glassProminent)
            .tint(palette.highlighterColor)
            .foregroundStyle(MehStyle.onHighlighterColor)
            .disabled(!isEnabled)
            .accessibilityIdentifier("note-snippet-return-insert")
        }
        .padding(.leading, 16).padding(.trailing, 6).padding(.vertical, 6)
        .frame(maxWidth: 480)
        .glassEffect(.regular, in: .capsule)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(MehStyle.paperColor)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("note-snippet-return")
    }
}

/// Variable tokens stay literal in the source and expand at snippet insertion.
struct NotebookSnippetVariableSuggestions: View {
    let variables: [NotebookSnippetVariable]
    let selection: Int
    let title: String
    let select: (NotebookSnippetVariable) -> Void
    let dismiss: () -> Void
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone
    @ScaledMetric(relativeTo: .body) private var rowHeight: CGFloat = 68

    private var selectedVariable: NotebookSnippetVariable? {
        variables.isEmpty ? nil : variables[min(max(0, selection), variables.count - 1)]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Variable")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                    .padding(.leading, 16)
                Spacer(minLength: 0)
                Button(action: dismiss) {
                    Image(systemName: "xmark")
                        .font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss suggestions")
            }
            if variables.isEmpty {
                Text("No matching variables").font(.callout)
                    .foregroundStyle(.secondary).padding(16)
            } else {
                ScrollViewReader { scroll in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(variables, id: \.rawValue) { variable in
                                Button { select(variable) } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack {
                                            Text(variable.token).font(.body.monospaced())
                                            Spacer(minLength: 8)
                                            Text(descriptor(variable)).font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        Text(variable.value(title: title, date: Date(),
                                            timeZone: timeZone, locale: locale))
                                            .font(.caption).foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    .foregroundStyle(.primary)
                                    .padding(.horizontal, 12)
                                    .frame(maxWidth: .infinity, minHeight: rowHeight,
                                        alignment: .leading)
                                    .background(selectedVariable == variable
                                        ? Color.accentColor.opacity(0.12) : .clear,
                                        in: RoundedRectangle(cornerRadius: 12))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain).padding(.horizontal, 6)
                                .id(variable.rawValue)
                                .accessibilityIdentifier("snippet-variable-\(variable.rawValue)")
                                .accessibilityAddTraits(selectedVariable == variable
                                    ? .isSelected : [])
                            }
                        }
                    }
                    .frame(height: rowHeight * CGFloat(min(3, variables.count)))
                    .onChange(of: selectedVariable, initial: true) { _, variable in
                        if let variable { scroll.scrollTo(variable.rawValue, anchor: .center) }
                    }
                }
            }
        }
        .padding(.bottom, 6).frame(maxWidth: 480)
        .glassEffect(.regular, in: .rect(cornerRadius: 20))
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .accessibilityIdentifier("note-snippet-variable-suggestions")
    }

    private func descriptor(_ variable: NotebookSnippetVariable) -> LocalizedStringKey {
        switch variable {
        case .date: "Date"
        case .shortDate: "Date without year"
        case .longDate: "Long date"
        case .isoDate: "ISO date"
        case .time: "Time"
        case .title: "Note title"
        }
    }
}
