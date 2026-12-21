import NoteCore
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Uses the system glass button, whose glass fills the button's frame at
/// rest, so the progress ring can trace it. The toolbar's shared glass sizes
/// itself around the label and can't be read. Hide it with
/// `.sharedBackgroundVisibility(.hidden)` where this is placed.
struct NotebookSyncButton: View {
    let workspace: NotebookWorkspace
    @Binding var showingDetails: Bool
    var openSettings: (() -> Void)? = nil

    /// With the glass style's own padding, the capsule comes out the size
    /// the toolbar used to give this button: 53 × 44 pt on iOS, 45 × 36 pt
    /// on Mac. Measured, as the style's padding isn't exposed; on Mac it is
    /// wider than the icon, which still draws in full.
    static let labelSize: CGSize = {
        #if os(macOS)
        CGSize(width: 9, height: 16)
        #else
        CGSize(width: 28, height: 30)
        #endif
    }()

    var body: some View {
        // The native presenter belongs to the button. Its label and progress
        // use the clock without generating or rehosting the presentation.
        Button {
            showingDetails.toggle()
            guard showingDetails else { return }
            Task { await workspace.requestSyncFromStatus() }
        } label: {
            NotebookSyncButtonLabel(workspace: workspace)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.capsule)
        .overlay {
            NotebookSyncButtonProgress(workspace: workspace)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("notebook-sync-details")
        .accessibilityLabel("Sync with \(workspace.syncStorageName)")
        .popover(isPresented: $showingDetails, arrowEdge: preferredPopoverEdge) {
            NotebookSyncDetailsView(workspace: workspace, openSettings: openSettings)
                .presentationCompactAdaptation(.popover)
        }
        .onDisappear { showingDetails = false }
    }

    private var preferredPopoverEdge: Edge {
        #if os(macOS)
        .bottom
        #else
        .top
        #endif
    }
}

private struct NotebookSyncButtonLabel: View {
    let workspace: NotebookWorkspace

    var body: some View {
        TimelineView(.animation(
            minimumInterval: 1, paused: workspace.syncRetryNotBefore == nil
        )) { context in
            let presentation = NotebookSyncPresentation(workspace: workspace, now: context.date)
            let usesS3 = workspace.syncStorage == .s3
            Image(systemName: presentation.activity.fraction != nil
                  ? (usesS3 ? "externaldrive" : "icloud")
                  : presentation.indicator.symbol(usesS3: usesS3))
                // The size toolbar items give their symbols.
                .imageScale(.large)
                .foregroundStyle(presentation.indicatorColor)
                .frame(width: NotebookSyncButton.labelSize.width,
                       height: NotebookSyncButton.labelSize.height)
                .help(String(localized: presentation.title))
                .accessibilityValue(presentation.accessibilityValue)
                .accessibilityHint(presentation.showsActivity ? "Show current sync activity" : "Sync now and show status")
        }
    }
}

private struct NotebookSyncButtonProgress: View {
    let workspace: NotebookWorkspace

    var body: some View {
        TimelineView(.animation(
            minimumInterval: 1, paused: workspace.syncRetryNotBefore == nil
        )) { context in
            let presentation = NotebookSyncPresentation(workspace: workspace, now: context.date)
            if let fraction = presentation.activity.fraction {
                NotebookSyncRing(fraction: fraction)
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

struct NotebookWorkspaceStatusView: View {
    let workspace: NotebookWorkspace

    var body: some View {
        if workspace.copyError != nil || workspace.recoveryAction != nil
            || workspace.replica?.deletionCleanupErrorMessage != nil {
            VStack(alignment: .leading, spacing: 6) {
                if let error = workspace.copyError {
                    Text("Markdown copies paused: \(error)")
                        .accessibilityIdentifier("markdown-copy-status")
                }
                if let error = workspace.replica?.deletionCleanupErrorMessage {
                    Text("Deleted note cleanup paused: \(error)")
                        .accessibilityIdentifier("notebook-deletion-cleanup-status")
                    Button("Retry Cleanup") {
                        Task { await workspace.refresh(manual: true) }
                    }
                    .disabled(workspace.isRefreshing)
                }
                if let action = workspace.recoveryAction {
                    Text(action.details + String(localized: " Restoring may lose newer changes."))
                    Button(action.title) {
                        Task { await workspace.recoverPendingIssue() }
                    }
                    .disabled(workspace.isLoading || workspace.isRefreshing)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(8)
            .frame(maxWidth: .infinity)
            .background(.bar)
        }
    }
}

struct NotebookSyncDetailsView: View {
    let workspace: NotebookWorkspace
    var openSettings: (() -> Void)? = nil

    var body: some View {
        TimelineView(.periodic(
            from: .now, by: workspace.syncRetryNotBefore == nil ? 30 : 1
        )) { context in
            let presentation = NotebookSyncPresentation(workspace: workspace, now: context.date)
            VStack(alignment: .leading, spacing: 12) {
                if presentation.showsActivity {
                    NotebookSyncOverallProgressView(
                        storageName: workspace.syncStorageName,
                        fraction: presentation.activity.fraction,
                        accessibilityValue: presentation.accessibilityValue,
                        openSettings: openSettings
                    )
                    NotebookSyncPhaseDetailsView(
                        activity: presentation.activity,
                        files: presentation.activeFiles,
                        now: context.date
                    )
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        if let mood = presentation.mood {
                            MehFace(mood: mood, size: 17)
                        } else if let symbol = presentation.failureSymbol {
                            Image(systemName: symbol)
                                .foregroundStyle(.orange)
                                .accessibilityHidden(true)
                        }
                        Text(presentation.title)
                            .font(.headline)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("note-sync-status")
                        if let openSettings {
                            Spacer(minLength: 8)
                            NotebookSyncSettingsButton(action: openSettings)
                        }
                    }
                    NotebookSyncFailureView(workspace: workspace, now: context.date)
                }
                NotebookFileSyncStatusView(workspace: workspace)
                if let date = workspace.lastSuccessfulSync {
                    Text("Last synced \(date, format: .relative(presentation: .named))")
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("notebook-sync-last-success")
                }
            }
            .padding(20)
            .frame(idealWidth: 320, maxWidth: 380, alignment: .leading)
        }
        .presentationSizing(.fitted)
    }
}

private struct NotebookSyncOverallProgressView: View {
    let storageName: String
    let fraction: Double?
    let accessibilityValue: LocalizedStringResource
    let openSettings: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Syncing with \(storageName)…")
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("notebook-sync-overall-status")
                ProgressView()
                    .controlSize(.small)
                    .tint(.accentColor)
                    .accessibilityLabel("Sync in progress")
                    .accessibilityIdentifier("notebook-sync-activity")
                if let openSettings {
                    Spacer(minLength: 8)
                    NotebookSyncSettingsButton(action: openSettings)
                }
            }
            if let fraction {
                ProgressView(value: fraction)
                    .progressViewStyle(.linear)
                    .tint(.accentColor)
                    .accessibilityLabel("Overall sync progress")
                    .accessibilityValue(accessibilityValue)
                    .accessibilityIdentifier("notebook-sync-progress")
            }
        }
    }
}

/// Opens Settings › Sync & Backups. It sits in the title row, so the popover
/// stays as small as before.
private struct NotebookSyncSettingsButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "gearshape")
                .font(.body)
                .foregroundStyle(.secondary)
                .contentShape(Rectangle().inset(by: -10))
        }
        .buttonStyle(.plain)
        .help("Sync & Backups Settings")
        .accessibilityLabel("Sync & Backups Settings")
        .accessibilityIdentifier("notebook-sync-open-settings")
    }
}

private struct NotebookSyncPhaseDetailsView: View {
    let activity: NotebookSyncActivityPresentation
    let files: [NotebookSyncActiveFile]
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(activity.title)
                .font(.subheadline).fontWeight(.medium)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("note-sync-status")
            NotebookSyncFilesView(files: files)
            if let waitingSince = activity.progress?.waitingSince {
                Text("Waiting for \(waitingSince, style: .timer)")
                    .font(.callout).foregroundStyle(.secondary)
                    .accessibilityIdentifier("notebook-sync-work-count")
            } else if let detail = activity.detail(at: now) {
                Text(detail).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("notebook-sync-work-count")
            }
            if let hint = activity.hint {
                Text(hint).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("notebook-sync-activity-hint")
            }
        }
    }
}

private struct NotebookSyncFilesView: View {
    let files: [NotebookSyncActiveFile]
    @State private var expanded = false

    var body: some View {
        if let first = files.first {
            VStack(alignment: .leading, spacing: 6) {
                if expanded && files.count > 1 {
                    NotebookSyncFilesDisclosure(count: files.count - 1, expanded: $expanded)
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            NotebookSyncFilename(file: first, showsFolder: false)
                            if files.count > 1 {
                                NotebookSyncFilesDisclosure(count: files.count - 1, expanded: $expanded)
                            }
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            NotebookSyncFilename(file: first, showsFolder: false)
                            if files.count > 1 {
                                NotebookSyncFilesDisclosure(count: files.count - 1, expanded: $expanded)
                            }
                        }
                    }
                }
                if expanded && files.count > 1 {
                    if files.count <= 4 {
                        fileRows
                    } else {
                        ScrollView { fileRows }
                            .frame(height: 180)
                            .accessibilityIdentifier("notebook-sync-active-file-list")
                    }
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .onChange(of: files.map(\.id)) { _, _ in expanded = false }
        }
    }

    private var fileRows: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(files) { file in
                NotebookSyncFilename(file: file, showsFolder: true)
                    .accessibilityIdentifier("notebook-sync-active-file-\(file.id.uuidString)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
    }
}

private struct NotebookSyncFilename: View {
    let file: NotebookSyncActiveFile
    let showsFolder: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let name = file.name { Text(verbatim: name) }
            else { Text("A note") }
            if showsFolder, let folder = file.folder {
                if folder.isEmpty { Text("Top Level").font(.caption) }
                else { Text(verbatim: folder).font(.caption) }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct NotebookSyncFilesDisclosure: View {
    let count: Int
    @Binding var expanded: Bool

    var body: some View {
        Button { expanded.toggle() } label: {
            if expanded { Text("Hide filenames") }
            else if count == 1 { Text("and 1 other") }
            else { Text("and \(count) others") }
        }
            .buttonStyle(.plain)
            .foregroundStyle(.tint)
            .padding(.vertical, 6)
            .accessibilityLabel(expanded ? "Hide filenames" : "Show all filenames")
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("notebook-sync-active-files")
    }
}

private struct NotebookSyncFailureView: View {
    let workspace: NotebookWorkspace
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if workspace.isSyncUpdateRequired {
                Text("Update meh.md to resume \(workspace.syncStorageName) sync. You can keep editing your notes on this device.")
                    .accessibilityIdentifier("sync-update-required")
            } else if workspace.isWaitingForLocalSave(at: now),
                      let failure = workspace.syncFailure {
                Text(failure.message)
                    .accessibilityIdentifier("sync-wait-explanation")
            } else if let failure = workspace.syncFailure {
                Text(failure.message)
                    .accessibilityIdentifier("sync-failure-explanation")
                if workspace.canRetrySync,
                   let deadline = workspace.syncRetryNotBefore, deadline > now {
                    // The countdown replaces a disabled Try Again button.
                    Group {
                        if failure.retryDisposition == .automatic {
                            Text("Trying again in \(deadline, style: .timer)")
                        } else {
                            Text("You can try again in \(deadline, style: .timer)")
                        }
                    }
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("sync-retry-countdown")
                } else {
                    if let hint = failure.actionHint {
                        // Try Again and the message already cover the
                        // generic retry hints.
                        if hint != "Try syncing again.",
                           hint != "Sync will retry automatically." {
                            Text(hint).foregroundStyle(.secondary)
                        }
                    }
                    if workspace.canRetrySync {
                        Button("Try Again") {
                            Task { await workspace.requestSyncFromStatus() }
                        }
                        .buttonStyle(.bordered)
                        .disabled(workspace.isRefreshing)
                        .accessibilityIdentifier("sync-now")
                    }
                }
            } else if workspace.syncSetupError != nil {
                Text("Sync is paused. Open Settings › Sync & Backups for details.")
            } else if workspace.notificationRegistrationError != nil {
                Text("Open Settings › Sync & Backups for details about automatic sync notifications.")
            }
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct NotebookSyncPresentation {
    let workspace: NotebookWorkspace
    let now: Date

    var retryDeadline: Date? {
        guard let deadline = workspace.syncRetryNotBefore, deadline > now else { return nil }
        return deadline
    }

    var showsActivity: Bool {
        workspace.usesSync && workspace.isSyncing && retryDeadline == nil
            && !workspace.isSyncUpdateRequired
    }

    var activity: NotebookSyncActivityPresentation {
        NotebookSyncActivityPresentation(
            isActive: showsActivity,
            progress: workspace.preparationProgress ?? workspace.sync?.progress,
            storageName: workspace.syncStorageName
        )
    }

    var activeFiles: [NotebookSyncActiveFile] {
        NotebookSyncActiveFile.resolve(ids: activity.activeNoteIDs,
                                       placements: workspace.replica?.placements ?? [])
    }

    var title: LocalizedStringResource {
        guard workspace.usesSync else { return "Sync not enabled" }
        if isSignedOut { return "Sign in to iCloud to sync" }
        if workspace.isSyncUpdateRequired { return "Update needed to sync" }
        if showsActivity { return activity.title }
        if let failure = workspace.syncFailure {
            if failure.isWaitingForLocalSave && !workspace.isWaitingForLocalSave(at: now) {
                return "Sync is still waiting"
            }
            return failure.title
        }
        if retryDeadline != nil { return "Waiting to retry…" }
        if workspace.syncSetupError != nil { return "Sync needs attention" }
        if case .failed = workspace.sync?.status { return "Sync needs attention" }
        if workspace.notificationRegistrationError != nil { return "Sync notifications unavailable" }
        if case .pending = workspace.sync?.status { return "Changes waiting to sync" }
        return workspace.lastSuccessfulSync == nil ? "Ready to sync" : "Synced with \(workspace.syncStorageName)"
    }

    var indicator: NotebookSyncIndicator {
        let failed: Bool
        if case .failed = workspace.sync?.status { failed = true }
        else { failed = false }
        let pending: Bool
        if case .pending = workspace.sync?.status { pending = true }
        else { pending = false }
        let waitingForSave = workspace.isWaitingForLocalSave(at: now)
        return NotebookSyncIndicator(
            isEnabled: workspace.usesSync && !isSignedOut, isSyncing: workspace.isSyncing,
            isRetryPaused: retryDeadline != nil || workspace.isSyncUpdateRequired,
            hasError: workspace.isSyncUpdateRequired || (failed && !waitingForSave)
                || (workspace.syncSetupError != nil && !waitingForSave)
                || workspace.notificationRegistrationError != nil,
            hasPendingChanges: pending,
            isWaitingForLocalSave: waitingForSave
        )
    }

    /// Signing in is a setting, so it looks like sync being off.
    var isSignedOut: Bool { workspace.syncFailure?.isSignedOut == true }

    var failureSymbol: String? {
        guard let failure = workspace.syncFailure, !failure.isSignedOut, !showsActivity,
              !workspace.isWaitingForLocalSave(at: now) else { return nil }
        return failure.isOffline
            ? "wifi.slash" : NotebookSyncIndicator.failed.symbol
    }

    /// A face only when nothing needs attention; problems keep plain text.
    var mood: MehFace.Mood? {
        guard workspace.usesSync, !isSignedOut else { return .asleep }
        guard indicator == .synced, !showsActivity, workspace.syncFailure == nil,
              workspace.lastSuccessfulSync != nil else { return nil }
        return .relaxed
    }

    var indicatorColor: Color {
        switch indicator {
        case .synced, .syncing, .waiting: .primary
        case .failed: .orange
        case .disabled: .secondary
        }
    }

    var accessibilityValue: LocalizedStringResource {
        if let fraction = activity.fraction {
            let percent = Int((fraction * 100).rounded())
            return "\(percent) percent complete"
        }
        return title
    }
}

private struct NotebookSyncRing: View {
    let fraction: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // Inset just inside the glass rim, which draws its own highlight.
        NotebookSyncRingShape()
            .inset(by: 2.5)
            .trim(from: 0, to: max(0.01, fraction))
            .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
            .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: fraction)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// The button's capsule, traced clockwise from the top centre so a trimmed
/// ring starts at twelve o'clock. `Capsule` starts elsewhere, and rotating a
/// capsule that isn't round would tilt it.
private nonisolated struct NotebookSyncRingShape: InsettableShape {
    var insetAmount: CGFloat = 0

    func path(in rect: CGRect) -> Path {
        let rect = rect.insetBy(dx: insetAmount, dy: insetAmount)
        let radius = min(rect.width, rect.height) / 2
        // Centres of the rounded corners, clockwise from the top right.
        let minX = rect.minX + radius, maxX = rect.maxX - radius
        let minY = rect.minY + radius, maxY = rect.maxY - radius
        let corners = [CGPoint(x: maxX, y: minY), CGPoint(x: maxX, y: maxY),
                       CGPoint(x: minX, y: maxY), CGPoint(x: minX, y: minY)]
        var path = Path()
        path.move(to: CGPoint(x: rect.midX, y: rect.minY))
        for (index, centre) in corners.enumerated() {
            let start = Double(index) * 90 - 90
            path.addArc(center: centre, radius: radius, startAngle: .degrees(start),
                        endAngle: .degrees(start + 90), clockwise: false)
        }
        path.closeSubpath()
        return path
    }

    func inset(by amount: CGFloat) -> Self {
        var shape = self
        shape.insetAmount += amount
        return shape
    }
}

struct NotebookSyncEventLogView: View {
    let log: NotebookSyncEventLog
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        #if os(iOS)
        // A sheet like the others on iPhone: title bar, Done, and the
        // actions in the bottom toolbar.
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    intro
                    logText
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }
            .navigationTitle("Sync Event Log")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItemGroup(placement: .bottomBar) {
                    copyButton
                    ShareLink("Share Log", item: diagnosticText)
                    Spacer()
                    Button("Clear Log", role: .destructive) { log.clear(); copied = false }
                }
            }
        }
        #else
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Sync Event Log").font(.headline)
                Spacer()
                Button("Done") { dismiss() }
            }
            intro
            ScrollView { logText }
            HStack {
                copyButton
                ShareLink("Share Log", item: diagnosticText)
                Spacer()
                Button("Clear Log") { log.clear(); copied = false }
            }
        }
        .padding(20)
        .frame(minWidth: 300, idealWidth: 680, minHeight: 360, idealHeight: 540)
        #endif
    }

    @ViewBuilder private var intro: some View {
        Text("Recent events from this device. No note contents, names, paths, or account identifiers are recorded.")
            .font(.caption).foregroundStyle(.secondary)
        if log.persistenceError {
            Text("Some log history could not be loaded or saved. Current events are available below.")
                .font(.caption).foregroundStyle(.orange)
        }
    }

    private var logText: some View {
        Text(diagnosticText)
            .font(.system(.caption, design: .monospaced))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("notebook-sync-event-log-text")
    }

    private var copyButton: some View {
        Button(copied ? "Copied" : "Copy Log") {
            #if os(macOS)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(diagnosticText, forType: .string)
            #else
            UIPasteboard.general.string = diagnosticText
            #endif
            copied = true
        }
        .accessibilityIdentifier("notebook-sync-event-log-copy")
    }

    private var diagnosticText: String { NotebookFeedback.logText(log) }
}
