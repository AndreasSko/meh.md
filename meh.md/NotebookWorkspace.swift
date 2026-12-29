import CryptoKit
import Foundation
import Network
#if NOTEBOOK_CLOUD_UI_LAB
#if !DEBUG || !ICLOUD_DEV
#error("The interactive CloudKit lab requires Debug-iCloud.")
#endif
@_spi(SyncLab) import NoteCore
#else
import NoteCore
#endif
#if !NOTEBOOK_PERFORMANCE_HOST
import NoteCoreAWS
#endif
import Observation
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Time sources for sync scheduling and retry deadlines, so app-model tests
/// can drive them with a manual clock. Uptime pauses while the device sleeps;
/// elapsed time keeps counting, like ContinuousClock. Timers sleep until an
/// elapsed-time deadline taken when they are armed.
struct NotebookSyncClock: Sendable {
    let now: @Sendable () -> Date
    let uptime: @Sendable () -> TimeInterval
    let elapsed: @Sendable () -> Duration
    let sleepUntil: @Sendable (Duration) async throws -> Void

    static var live: NotebookSyncClock {
        let clock = ContinuousClock()
        let origin = clock.now
        return NotebookSyncClock(
            now: { Date() },
            uptime: { ProcessInfo.processInfo.systemUptime },
            elapsed: { origin.duration(to: clock.now) },
            sleepUntil: { try await Task.sleep(until: origin.advanced(by: $0), clock: clock) }
        )
    }

    func sleep(for delay: Duration) async throws {
        try await sleepUntil(elapsed() + delay)
    }
}

enum NotebookBackupFrequency: String, CaseIterable, Identifiable {
    case off, daily, weekly, monthly

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: String(localized: "Off")
        case .daily: String(localized: "Daily")
        case .weekly: String(localized: "Weekly")
        case .monthly: String(localized: "Monthly")
        }
    }

    func nextDate(after date: Date, calendar: Calendar = .current) -> Date? {
        let component: Calendar.Component
        switch self {
        case .off: return nil
        case .daily: component = .day
        case .weekly: component = .weekOfYear
        case .monthly: component = .month
        }
        return calendar.date(byAdding: component, value: 1, to: date)
    }
}

@MainActor
@Observable
final class NotebookWorkspace {
    static let shared = NotebookWorkspace(preview: NotebookWorkspace.isPreviewEnabled)

    struct RecoveryAction: Equatable {
        fileprivate enum Kind: Equatable {
            case catalog
        }

        let title: String
        let details: String
        fileprivate let kind: Kind
    }

    enum SceneActivityPhase: String {
        case active, inactive, background
    }

    enum Mode {
        case local, preview, cloud
        case development(URL, String)
        case invalid

        /// Posted when the account behind this mode's sync backend changes.
        var accountChangedNotification: Notification.Name? {
            if case .cloud = self { CloudKitSyncTransport.accountChangedNotification } else { nil }
        }
    }

    enum PreviewRequest: Equatable {
        case none, valid(String), invalid
    }

    static func previewRequest(environment: [String: String]) -> PreviewRequest {
        guard environment["MEH_NOTEBOOK_PREVIEW"] == "1" else { return .none }
        guard let run = environment["MEH_NOTEBOOK_PREVIEW_RUN"],
              run.range(of: "^[A-Za-z0-9_-]{1,64}$",
                        options: .regularExpression) != nil,
              environment["MEH_SYNC_URL"] == nil,
              environment["MEH_SYNC_CLOUDKIT"] != "1",
              environment["MEH_SYNC_TEST_TRANSPORT"] == nil
        else { return .invalid }
        return .valid(run)
    }

    static var isPreviewEnabled: Bool {
        #if !NOTEBOOK_CLOUD_UI_LAB && DEBUG && (!ICLOUD_ENABLED || ICLOUD_DEV)
        if case .valid = previewRequest(
            environment: ProcessInfo.processInfo.environment
        ) { return true }
        #endif
        return false
    }

    private(set) var replica: NotebookReplica?
    private(set) var sync: NotebookSyncCoordinator?
    /// Moves the bytes of files; nil until a storage that can is ready.
    private(set) var attachmentSync: NotebookAttachmentSync?
    /// When files other devices added come down. Kept per device.
    private(set) var fileDownloads: NotebookFileDownloads = savedFileDownloads
    @ObservationIgnored private(set) lazy var network: NotebookNetworkMonitor = {
        let monitor = NotebookNetworkMonitor()
        monitor.onChange = { [weak self] in self?.networkChanged() }
        return monitor
    }()
    /// The files each scene's open note embeds, by scene.
    @ObservationIgnored private var shownFiles: [UUID: Set<UUID>] = [:]
    /// The catalog Always last queued every file for; nil queues again.
    @ObservationIgnored private var alwaysQueuedHeads: Set<String>?
    /// Set while storage changes, so no coordinator starts for the old one.
    @ObservationIgnored private var isRetiringTransports = false
    /// Why file sync couldn't start, such as the storage refusing access.
    private(set) var attachmentSyncError: String?
    @ObservationIgnored private var attachmentSyncGeneration: UUID?
    @ObservationIgnored private var attachmentSyncPreparation:
        Task<NotebookAttachmentSync, any Error>?
    /// Progress while saved sync state opens, before a coordinator exists.
    private(set) var preparationProgress: NotebookSyncProgress?
    private var preparationID: UUID?
    private(set) var errorMessage: String?
    private(set) var syncSetupError: String?
    private(set) var syncFailure: SyncFailurePresentation?
    private(set) var syncWaitStartedAt: Date?
    private(set) var syncHalt: SyncHaltStatus? {
        didSet {
            // A later purge event can clarify an existing deletion halt.
            if syncHalt?.reason == .unexpectedDeletion { deletionRevision = UUID() }
            else { deletionRevision = nil }
        }
    }
    private(set) var deletionRevision: UUID?
    private(set) var syncUpdateRequiredVersion: UInt64?
    private(set) var copyError: String?
    private(set) var copiesURL: URL?
    private(set) var backupError: String?
    private(set) var lastBackup: NotebookMarkdownBackup?
    private(set) var isBackingUp = false
    private(set) var snapshotMaintenanceStatus: SyncSnapshotMaintenanceStatus?
    private(set) var lastLocalCleanup: SyncSnapshotCleanupReport.LocalCleanup?
    private(set) var isCleaningCloudCopies = false
    private(set) var cloudCleanupError: String?
    @ObservationIgnored private var snapshotMaintenanceTask: Task<Void, Never>?
    @ObservationIgnored private var snapshotMaintenanceTaskID: UUID?
    @ObservationIgnored private var manualSnapshotCleanupRequested = false
    @ObservationIgnored private var savedRecordCheck: Task<Void, Never>?
    @ObservationIgnored private var savedRecordCheckID: UUID?
    /// The transport generation whose saved records passed their check.
    @ObservationIgnored private var savedRecordsCheckedGeneration: UUID?

    var canCleanCloudCopies: Bool {
        snapshotMaintenanceStatus != nil && !isResetPending && !isLoading
            && !isCleaningCloudCopies && !isSyncUpdateRequired && canRetrySync
            && syncHalt == nil && previousConnectivity != .unsatisfied
            && (syncRetryNotBefore.map { $0 <= syncClock.now() } ?? true)
    }

    func requestCloudCopyCleanup() async {
        guard canCleanCloudCopies else { return }
        cloudCleanupError = nil
        #if DEBUG
        if isPreviewCloudCleanupFixture {
            isCleaningCloudCopies = true
            defer { isCleaningCloudCopies = false }
            try? await Task.sleep(for: .milliseconds(300))
            snapshotMaintenanceStatus = SyncSnapshotMaintenanceStatus(
                lastSuccessfulCleanup: Date(), maximumSnapshotsPerDocument: 1,
                retainedSnapshotBytes: 0, hasPendingCleanup: false,
                skippedRecordCount: previewSkippedRecordCount
            )
            return
        }
        #endif
        manualSnapshotCleanupRequested = true
        // Receive and publish any pending edits before deleting redundant copies.
        await refresh(manual: true, trigger: "storage cleanup request")
    }

    private func cancelSnapshotMaintenance() {
        snapshotMaintenanceTask?.cancel()
    }

    /// After an app update, checks saved sync records against this build's
    /// rules, so opening the transport doesn't hold up sync. Works on its own
    /// copy of the records, so sync passes don't cancel it.
    /// Startup schedules it once loading ends, so a failure's refresh runs.
    private func scheduleSavedRecordCheck() {
        guard savedRecordCheck == nil, !isResetPending, !isLoading,
              let transport = notebookTransport as? CloudKitSyncTransport else { return }
        let checkID = UUID()
        let generation = transportGeneration
        savedRecordCheckID = checkID
        savedRecordCheck = Task(priority: .background) { @MainActor [weak self] in
            let failed: Bool
            do {
                try await transport.verifySavedRecords()
                failed = false
            } catch is CancellationError {
                // Not checked yet; the next refresh starts it again.
                if let self, self.savedRecordCheckID == checkID {
                    self.savedRecordCheck = nil
                    self.savedRecordCheckID = nil
                }
                return
            } catch {
                failed = true
            }
            // A replaced transport's check no longer owns the slot.
            guard let self, self.savedRecordCheckID == checkID else { return }
            self.savedRecordCheck = nil
            self.savedRecordCheckID = nil
            guard failed else {
                self.savedRecordsCheckedGeneration = generation
                self.scheduleSnapshotMaintenance()
                return
            }
            self.syncEventLog.record("saved sync records failed their check")
            // The halted transport is replaced, and the new one sets the
            // saved state aside.
            self.startRefresh {
                await self.refresh(trigger: "saved sync records failed their check")
            }
        }
    }

    /// Lets the next transport schedule its own check right away. The store
    /// stops the scan itself once its transport is retired.
    private func dropSavedRecordCheck() {
        savedRecordCheck?.cancel()
        savedRecordCheck = nil
        savedRecordCheckID = nil
    }


    private func scheduleSnapshotMaintenance() {
        #if os(iOS)
        guard isForeground else { return }
        #endif
        // Cleanup reads saved records to decide what to delete, so it waits
        // for their check; the transport would otherwise run it first.
        let savedRecordsChecked = !(notebookTransport is CloudKitSyncTransport)
            || savedRecordsCheckedGeneration == transportGeneration
        guard snapshotMaintenanceTask == nil, savedRecordsChecked, !isResetPending,
              !isSyncUpdateRequired, syncHalt == nil,
              syncFailure == nil, !needsAnotherRefresh,
              scheduledRefresh == nil, let coordinator = sync,
              case .exchanged = coordinator.status else { return }
        let generation = transportGeneration
        let manual = manualSnapshotCleanupRequested
        let taskID = UUID()
        snapshotMaintenanceTaskID = taskID
        snapshotMaintenanceTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                // Only the owner may release the task and presentation state.
                // Reset or transport replacement can invalidate an older pass.
                if self.snapshotMaintenanceTaskID == taskID {
                    self.isCleaningCloudCopies = false
                    self.snapshotMaintenanceTask = nil
                    self.snapshotMaintenanceTaskID = nil
                }
            }
            do {
                let currentStatus = try await coordinator.snapshotMaintenanceStatus()
                try Task.checkCancellation()
                guard self.transportGeneration == generation else { return }
                if let skipped = currentStatus?.skippedRecordCount, skipped > 0,
                   skipped != self.snapshotMaintenanceStatus?.skippedRecordCount {
                    // The event log keeps only recent events, so a skip
                    // found long ago still shows up in a shared log.
                    self.syncEventLog.record(
                        "skipped unreadable sync records", counts: ["records": skipped])
                }
                self.snapshotMaintenanceStatus = currentStatus
                guard let status = currentStatus else { return }
                let due = NotebookSnapshotMaintenancePolicy.isDue(status)
                guard manual || due else { return }
                if !manual { try await self.syncClock.sleep(for: .seconds(2)) }
                try Task.checkCancellation()
                guard !self.isRefreshing, !self.needsAnotherRefresh,
                      self.scheduledRefresh == nil,
                      self.transportGeneration == generation,
                      self.canCleanCloudCopies,
                      case .exchanged = coordinator.status else { return }
                self.isCleaningCloudCopies = true
                let cleanup = try await coordinator.cleanupSnapshots()
                // An edit can cancel maintenance during the final log flush.
                // The cleanup already finished, so don't retry it and lose its result.
                guard self.transportGeneration == generation, !self.isResetPending else { return }
                self.lastLocalCleanup = cleanup.localCleanup
                if let local = cleanup.localCleanup {
                    // Keep the displayed date and bytes together even if no
                    // further sync is scheduled. Don't revive invalidated status.
                    self.snapshotMaintenanceStatus?.lastSuccessfulCleanup = local.date
                }
                self.manualSnapshotCleanupRequested = false
                self.cloudCleanupError = nil
                try Task.checkCancellation()
                let completedStatus = try await coordinator.snapshotMaintenanceStatus()
                try Task.checkCancellation()
                guard self.transportGeneration == generation else { return }
                self.snapshotMaintenanceStatus = completedStatus
            } catch is CancellationError {
                // Sync and edits preempt maintenance without presenting a failure.
            } catch {
                if !Task.isCancelled && self.transportGeneration == generation {
                    self.cloudCleanupError = error.localizedDescription
                }
            }
        }
    }
    var backupFrequency: NotebookBackupFrequency = .daily
    var backupRetentionCount = 14
    private(set) var isLoading = false
    private(set) var isRefreshing = false
    private(set) var isResetPending = false
    private(set) var isSyncing = false
    private(set) var showSyncCheck = false
    private(set) var syncRetryNotBefore: Date?
    private(set) var lastSuccessfulSync: Date?
    @ObservationIgnored private var statusSyncRequestInFlight = false
    @ObservationIgnored lazy var syncEventLog: NotebookSyncEventLog = {
        let log = NotebookSyncEventLog(directory: directory)
        log.isPersistent = !claimsDirectory || ownsDirectory
        return log
    }()
    private var syncMonitor: Task<Void, Never>?
    private var slowSyncIndicator: Task<Void, Never>?
    private(set) var recoveryAction: RecoveryAction?
    let automaticSync: Bool
    let mode: Mode
    let directory: URL
    private let documentsDirectory: URL
    private let storageBoundary: URL
    #if NOTEBOOK_CLOUD_UI_LAB
    private let cloudUITestScope = NotebookCloudUITestScope(bundle: .main)
    #endif
    private var notebookTransport: (any SyncTransport)?
    /// Where the notebook syncs. Only iCloud builds offer a choice.
    private(set) var syncStorage: NotebookSyncStorage
    private(set) var s3Configuration: S3SyncConfiguration?
    /// The storage holds a different notebook; the user chooses what to do.
    private(set) var storageMismatch: NotebookStorageMismatch?
    /// The storage used before the latest switch, to offer going back.
    private(set) var previousSyncStorage: NotebookSyncStorage?
    /// Set after a switch, to remind the user of their other devices.
    private(set) var recentStorageSwitch: (from: NotebookSyncStorage, to: NotebookSyncStorage)?
    @ObservationIgnored private var storageStore = NotebookSyncStorageStore()
    /// Tests replace how S3 transports are created.
    @ObservationIgnored private var s3TransportFactory:
        (@MainActor () async throws -> any SyncTransport)?
    @ObservationIgnored private var storagePollTask: Task<Void, Never>?
    @ObservationIgnored private var isChangingStorage = false
    /// S3 has no push notifications, so the app checks this often while open.
    @ObservationIgnored var storagePollInterval: Duration = .seconds(60)
    @ObservationIgnored private var transportFactory:
        (@MainActor (String?) async throws -> any SyncTransport)?
    /// Two copies of the Mac app would overwrite each other's sync state,
    /// so the Mac claims the notebook folder first. iOS runs one process per
    /// app. App-model tests open many isolated notebooks in one process and
    /// would only collect lock files.
    #if os(macOS)
    @ObservationIgnored private var claimsDirectory = true
    #else
    @ObservationIgnored private var claimsDirectory = false
    #endif
    @ObservationIgnored private var ownsDirectory = false
#if DEBUG
    @ObservationIgnored private var didSeedPreviewRetryFixture = false
#endif
    @ObservationIgnored private(set) var transportGeneration = UUID() {
        didSet { lastLocalCleanup = nil }
    }
    private var publisher: NotebookMarkdownPublisher?
    private var backupStore: NotebookMarkdownBackupStore?
    @ObservationIgnored private var backupTimer: Task<Void, Never>?
    @ObservationIgnored private var backupRetryNotBefore: Date?
    @ObservationIgnored private var scheduledRefresh: Task<Void, Never>?
    @ObservationIgnored private var startingRefreshes = 0
    @ObservationIgnored private var syncSchedule = NotebookSyncSchedule()
    @ObservationIgnored private var startedRefreshAt: Duration?
    @ObservationIgnored private let syncClock: NotebookSyncClock
    @ObservationIgnored private var pendingSyncTrigger = "automatic refresh"

    @ObservationIgnored private var cloudActivityTask: Task<Void, Never>?
    @ObservationIgnored private var accountAvailabilityTask: Task<Void, Never>?
    @ObservationIgnored private var pendingAccountRecheck = false
    /// Read the server directly in the next pass instead of relying only on
    /// push notifications, which can be lost.
    @ObservationIgnored private var pendingServerCheck = false
    @ObservationIgnored private var connectivityMonitor: NWPathMonitor?
    @ObservationIgnored private var previousConnectivity: NWPath.Status?
    @ObservationIgnored private var retryPolicy = NotebookSyncRetryPolicy()
    private var plannedRetryDate: Date?
    private var plannedRetryUptime: TimeInterval?
    private var plannedRetryDelay: TimeInterval?
    private var publicationRetryPending = false
    // A notification may launch the process without creating a UI scene.
    private var isForeground = false
    private var noteCreation: Task<UUID, any Error>?
    @ObservationIgnored private var activeSceneIDs = Set<UUID>()
    @ObservationIgnored private var sceneActivityPhases: [UUID: SceneActivityPhase] = [:]
    private(set) var notificationRegistrationError: String?
    #if os(iOS)
    private var backgroundExecution: UIBackgroundTaskIdentifier = .invalid
    #endif
    private var needsAnotherRefresh = false
    private var needsImmediateRefresh = false
    private var needsManualRefresh = false
    private var isPublishingCopies = false
    private var needsAnotherCopyPublication = false

    var isPreview: Bool { if case .preview = mode { true } else { false } }
    /// Set only on the launch that created the notebook, to open the note.
    private(set) var welcomeNoteID: UUID?

    /// The note describes iCloud sync, so local and test notebooks start
    /// empty. UI tests opt in with an isolated preview notebook.
    private var offersWelcomeNote: Bool {
        #if NOTEBOOK_CLOUD_UI_LAB
        return false
        #else
        if case .cloud = mode { return true }
        #if DEBUG
        if isPreview, ProcessInfo.processInfo.environment["MEH_WELCOME_NOTE"] == "1" {
            return true
        }
        #endif
        return false
        #endif
    }
    var backupDirectory: URL { documentsDirectory.appending(path: "Backups") }

    func storageReport(for replica: NotebookReplica) async throws
        -> NotebookStorageReport {
        try await replica.flushOpenNotes()
        try Task.checkCancellation()
        let placements = replica.placements
        let byID = Dictionary(uniqueKeysWithValues: placements.map {
            ($0.item.id, $0)
        })
        let documents = placements.filter {
            $0.item.kind == .note && !$0.item.isPermanentlyDeleted
        }.map { placement in
            var components = [placement.displayName]
            var parentID = placement.parentID
            var visited = Set<UUID>()
            while let id = parentID, visited.insert(id).inserted,
                  let parent = byID[id] {
                components.insert(parent.displayName, at: 0)
                parentID = parent.parentID
            }
            return NotebookStorageDocument(
                id: placement.item.id, name: placement.displayName,
                path: components.joined(separator: " / "),
                isInTrash: placement.isInTrash
            )
        }
        return try await NotebookStorageReport.scan(
            trustedBoundary: storageBoundary,
            notebookDirectory: directory,
            markdownCopiesDirectory: documentsDirectory.appending(
                path: "Notebook Copies"
            ),
            backupDirectory: backupDirectory, documents: documents
        )
    }
    var nextBackupDate: Date? {
        guard backupFrequency != .off else { return nil }
        let due = lastBackup.flatMap {
            backupFrequency.nextDate(after: $0.createdAt)
        } ?? Date()
        return max(due, backupRetryNotBefore ?? due)
    }
    var catalogRecoveryAvailable: Bool {
        recoveryAction?.kind == .catalog
    }
    var usesSync: Bool {
        #if DEBUG
        if isPreviewSyncStatusFixture || isPreviewUpdateRequirementFixture
            || isPreviewInMemorySync { return true }
        #endif
        if syncStorage == .off { return false }
        switch mode {
        case .cloud, .development: return true
        default: return false
        }
    }
    var canRetrySync: Bool {
        if isResetPending { return false }
        if isSyncUpdateRequired { return false }
        if syncFailure?.retryDisposition == .unavailable { return false }
        if let syncHalt { return syncHalt.isRecoverable || syncHalt.reason == .other }
        return true
    }
    var isSyncUpdateRequired: Bool {
        syncUpdateRequiredVersion != nil || syncHalt?.reason == .updateRequired
    }

    /// Repeated retries must not restart the grace period for an unresolved
    /// local save prerequisite. Actual write failures never get this grace.
    func isWaitingForLocalSave(at now: Date) -> Bool {
        guard syncFailure?.isWaitingForLocalSave == true,
              let syncWaitStartedAt else { return false }
        return now.timeIntervalSince(syncWaitStartedAt) < 60
    }

    private func recordSyncFailure(
        _ error: any Error, retryWillOccurAutomatically: Bool,
        at now: Date = Date()
    ) {
        let presentation = SyncFailurePresentation(
            error: error,
            retryWillOccurAutomatically: retryWillOccurAutomatically,
            storageName: syncStorageName
        )
        if presentation.isWaitingForLocalSave {
            if syncWaitStartedAt == nil { syncWaitStartedAt = now }
        } else {
            syncWaitStartedAt = nil
        }
        syncFailure = presentation
    }
    #if DEBUG
    private var requestedPreviewFixture: NotebookUITestFixture? {
        NotebookUITestFixture.requested(
            environment: ProcessInfo.processInfo.environment,
            isPreview: isPreview, directory: directory
        )
    }

    private var isPreviewCloudCleanupFixture: Bool {
        isPreview && requestedPreviewFixture == .storageLarge
            && ProcessInfo.processInfo.environment["MEH_STORAGE_CLEANUP_FIXTURE"] == "1"
    }

    private var previewSkippedRecordCount: Int {
        Int(ProcessInfo.processInfo.environment["MEH_STORAGE_SKIPPED_RECORDS"] ?? "") ?? 0
    }

    private var isPreviewSyncStatusFixture: Bool {
        requestedPreviewFixture == .syncStatus
    }

    /// Screenshots should show a synced notebook, so a preview can sync
    /// with an in-memory stand-in for iCloud instead of showing sync as off.
    private var isPreviewInMemorySync: Bool {
        isPreview && ProcessInfo.processInfo.environment["MEH_NOTEBOOK_PREVIEW_SYNC"] == "1"
    }

    private var isPreviewRetryFixture: Bool {
        isPreviewSyncStatusFixture
            && ["1", "offline"].contains(previewRetryTest)
    }

    private var previewRetryTest: String? {
        ProcessInfo.processInfo.environment["MEH_NOTEBOOK_RETRY_TEST"]
    }

    private var previewRetryDelay: TimeInterval {
        let requested = ProcessInfo.processInfo.environment[
            "MEH_NOTEBOOK_RETRY_SECONDS"
        ].flatMap { Int($0) } ?? 12
        return TimeInterval(min(30, max(3, requested)))
    }

    private var isPreviewUpdateRequirementFixture: Bool {
        isPreview && Self.isPreviewEnabled
            && ProcessInfo.processInfo.environment["MEH_NOTEBOOK_UPDATE_REQUIRED_TEST"] == "1"
    }
    #endif
    /// Whether Settings may switch between iCloud and S3.
    var canChooseSyncStorage: Bool {
        #if NOTEBOOK_CLOUD_UI_LAB
        return false
        #else
        if case .cloud = mode { return true }
        return false
        #endif
    }

    /// Names the storage in status text, such as "Synced with iCloud".
    var syncStorageName: String { syncStorage.name }

    /// Completes "Your notes are saved on this device and in …".
    var syncStorageDestination: String {
        switch syncStorage {
        case .iCloud, .off: String(localized: "your iCloud account")
        case .s3: String(localized: "your S3 storage")
        }
    }

    var label: String {
        switch mode {
        case .cloud where syncStorage == .s3:
            syncStorage.name
        case .cloud where syncStorage == .off:
            String(localized: "On this device")
        case .cloud:
            #if NOTEBOOK_CLOUD_UI_LAB
            "iCloud Test"
            #elseif ICLOUD_DEV
            "iCloud Dev"
            #else
            "iCloud"
            #endif
        case .development(_, let name): "Local sync · \(name)"
        case .preview: "Notebook preview · Local only"
        default: String(localized: "On this device")
        }
    }

    init(preview: Bool = false) {
        syncClock = .live
        let store = NotebookSyncStorageStore()
        syncStorage = store.storage
        s3Configuration = store.s3Configuration
        previousSyncStorage = store.previousStorage
        storageBoundary = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        backupFrequency = Self.savedBackupFrequency
        backupRetentionCount = Self.savedBackupRetentionCount
        #if NOTEBOOK_CLOUD_UI_LAB
        // The UUID is baked into this dedicated build. Icon launches and
        // relaunches cannot fall back to the ordinary development notebook.
        automaticSync = true
        let component = cloudUITestScope?.directoryComponent
            ?? "CloudKitUITests/invalid-configuration"
        self.mode = cloudUITestScope == nil ? .invalid : .cloud
        syncStorage = .iCloud
        directory = URL.applicationSupportDirectory.appending(path: component + "/Notebook")
        documentsDirectory = URL.documentsDirectory.appending(path: component)
        #else
        let environment = ProcessInfo.processInfo.environment
        automaticSync = environment["MEH_SYNC_AUTOMATIC"] != "0"
        var mode: Mode = preview ? .preview : .local
        #if ICLOUD_ENABLED
        if !preview { mode = .cloud }
        #if DEBUG
        // Native UI tests use isolated loopback workspaces in iCloud Dev.
        // A malformed fixture must fail instead of falling back to CloudKit.
        if environment["MEH_SYNC_TEST_TRANSPORT"] == "loopback" {
            if !preview,
               let endpoint = environment["MEH_SYNC_URL"],
               let url = URL(string: endpoint),
               url.scheme == "http",
               ["127.0.0.1", "localhost", "::1"].contains(url.host ?? ""),
               let name = environment["MEH_SYNC_WORKSPACE"],
               name.range(
                   of: "^[A-Za-z0-9_-]{1,64}$", options: .regularExpression
               ) != nil {
                mode = .development(url, name)
            } else {
                mode = .invalid
            }
        }
        #endif
        #elseif DEBUG
        if !preview, let endpoint = environment["MEH_SYNC_URL"] {
            if let url = URL(string: endpoint),
               let name = environment["MEH_SYNC_WORKSPACE"],
               name.range(of: "^[A-Za-z0-9_-]{1,64}$", options: .regularExpression) != nil {
                mode = .development(url, name)
            } else { mode = .invalid }
        } else if !preview, environment["MEH_SYNC_CLOUDKIT"] == "1" {
            mode = .cloud
        }
        #endif
        #if DEBUG
        switch Self.previewRequest(environment: environment) {
        case .invalid: mode = .invalid
        case .valid where !preview: mode = .invalid
        default: break
        }
        #endif
        self.mode = mode
        if case .cloud = mode {} else { syncStorage = .iCloud }
        let support = URL.applicationSupportDirectory
        if case .development(let endpoint, let name) = mode {
            // Keep the established on-disk workspace key while the transport
            // itself uses only the notebook protocol below.
            let workspaceScope = endpoint.absoluteString.trimmingCharacters(
                in: CharacterSet(charactersIn: "/")
            ) + "#" + name
            let key = SHA256.hash(data: Data(workspaceScope.utf8)).map {
                String(format: "%02x", $0)
            }.joined()
            let root = support.appending(path: "SyncWorkspaces/\(key)")
            directory = root.appending(path: "Notebook")
            documentsDirectory = URL.documentsDirectory.appending(path: "SyncWorkspaces/\(name)")
        } else {
            #if DEBUG
            let previewRun = preview ? environment["MEH_NOTEBOOK_PREVIEW_RUN"] : nil
            let validPreviewRun = previewRun.flatMap { value in
                value.range(
                    of: "^[A-Za-z0-9_-]{1,64}$",
                    options: .regularExpression
                ) == nil ? nil : value
            }
            #else
            let validPreviewRun: String? = nil
            #endif
            if let validPreviewRun {
                directory = support.appending(
                    path: "NotebookPreviewTests/\(validPreviewRun)"
                )
                documentsDirectory = URL.documentsDirectory.appending(
                    path: "NotebookPreviewTests/\(validPreviewRun)"
                )
            } else {
                directory = support.appending(
                    path: preview ? "NotebookPreview" : "Notebook"
                )
                documentsDirectory = URL.documentsDirectory
            }
        }
        #endif
    }

    /// Deterministic app-model tests use the same scheduler with an isolated
    /// replica and transport, without a signed app or CloudKit account.
    init(directory: URL, documentsDirectory: URL,
         transport: (any SyncTransport)?,
         automaticSync: Bool, mode: Mode? = nil,
         storageBoundary: URL? = nil,
         syncSchedule: NotebookSyncSchedule = NotebookSyncSchedule(),
         syncClock: NotebookSyncClock = .live,
         transportFactory: (@MainActor (String?) async throws -> any SyncTransport)? = nil,
         syncStorage: NotebookSyncStorage = .iCloud,
         s3TransportFactory: (@MainActor () async throws -> any SyncTransport)? = nil) {
        self.directory = directory
        self.syncStorage = syncStorage
        self.s3TransportFactory = s3TransportFactory
        storageStore = NotebookSyncStorageStore(
            defaults: UserDefaults(suiteName: "meh.md.tests." + UUID().uuidString)!,
            usesKeychain: false
        )
        self.syncSchedule = syncSchedule
        self.syncClock = syncClock
        self.documentsDirectory = documentsDirectory
        self.storageBoundary = storageBoundary
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        self.automaticSync = automaticSync
        self.mode = mode ?? .development(URL(string: "http://127.0.0.1")!, "model-test")
        notebookTransport = transport
        self.transportFactory = transportFactory
        claimsDirectory = false
    }

    isolated deinit {
        storagePollTask?.cancel()
        accountAvailabilityTask?.cancel()
        snapshotMaintenanceTask?.cancel()
        savedRecordCheck?.cancel()
    }

    private static let backupFrequencyKey = "meh.md.backupFrequency"
    private static let backupRetentionKey = "meh.md.backupRetentionCount"

    private static var savedBackupFrequency: NotebookBackupFrequency {
        guard let raw = UserDefaults.standard.string(forKey: backupFrequencyKey),
              let saved = NotebookBackupFrequency(rawValue: raw) else { return .daily }
        return saved
    }

    private static var savedBackupRetentionCount: Int {
        let saved = UserDefaults.standard.integer(forKey: backupRetentionKey)
        return saved == 0 ? 14 : min(max(saved, 1), 365)
    }

    func setBackupFrequency(_ frequency: NotebookBackupFrequency) {
        backupFrequency = frequency
        UserDefaults.standard.set(frequency.rawValue, forKey: Self.backupFrequencyKey)
        armBackupTimer()
        #if os(iOS)
        NotebookBackupBackgroundScheduler.scheduleNext()
        #endif
        if frequency != .off { Task { await runDueBackup() } }
    }

    func setBackupRetentionCount(_ count: Int) {
        backupRetentionCount = min(max(count, 1), 365)
        UserDefaults.standard.set(backupRetentionCount, forKey: Self.backupRetentionKey)
        Task { await enforceBackupRetention() }
    }

    func reloadBackupInfo() async {
        do {
            let store = backupStore ?? NotebookMarkdownBackupStore(directory: backupDirectory)
            backupStore = store
            let notebookID = replica?.catalogSnapshot?.notebookID
            let firstLocalID = try replica?.firstSyncLocalNotebookID()
            lastBackup = try await store.listBackups().first {
                $0.notebookID == notebookID || $0.notebookID == firstLocalID
            }
        } catch { backupError = error.localizedDescription }
    }

    private func enforceBackupRetention() async {
        guard let notebookID = replica?.catalogSnapshot?.notebookID else { return }
        do {
            let store = backupStore ?? NotebookMarkdownBackupStore(directory: backupDirectory)
            backupStore = store
            try await store.enforceRetention(
                notebookID: notebookID, keeping: backupRetentionCount
            )
            await reloadBackupInfo()
        } catch { backupError = error.localizedDescription }
    }

    func backupNow(beforeBackup: (() async throws -> Void)? = nil) async throws {
        guard !isBackingUp else { return }
        try await createBackup(beforeBackup: beforeBackup)
    }

    /// A backup that reflects the notes as they are now, for changes that
    /// replace the notebook. A running backup may have started earlier.
    private func backupBeforeChange() async throws {
        while isBackingUp { try await Task.sleep(for: .milliseconds(100)) }
        do { try await createBackup(beforeBackup: nil) } catch {
            throw NotebookStorageChangeError.backupFailed(error.localizedDescription)
        }
    }

    private func createBackup(beforeBackup: (() async throws -> Void)?) async throws {
        isBackingUp = true
        defer { isBackingUp = false }
        do {
            try Task.checkCancellation()
            try await beforeBackup?()
            guard let replica else { throw NotebookReplicaError.catalogUnavailable }
            try await replica.flushOpenNotes()
            guard let catalog = replica.catalogSnapshot else {
                throw NotebookReplicaError.catalogUnavailable
            }
            let placements = replica.placements
            let notes = try await replica.persistedNoteSnapshots()
            try Task.checkCancellation()
            let store = backupStore ?? NotebookMarkdownBackupStore(directory: backupDirectory)
            backupStore = store
            lastBackup = try await store.createBackup(
                catalog: catalog, placements: placements, notes: notes,
                retentionCount: backupRetentionCount
            )
            backupError = nil
            backupRetryNotBefore = nil
            armBackupTimer()
            #if os(iOS)
            NotebookBackupBackgroundScheduler.scheduleNext()
            #endif
        } catch {
            backupError = error.localizedDescription
            backupRetryNotBefore = Date().addingTimeInterval(60 * 60)
            armBackupTimer()
            #if os(iOS)
            NotebookBackupBackgroundScheduler.scheduleNext()
            #endif
            throw error
        }
    }

    func runDueBackup() async {
        guard !isResetPending, backupFrequency != .off,
              !Task.isCancelled else { return }
        if replica == nil { await start() }
        guard replica?.catalogSnapshot != nil, !isBackingUp else { return }
        await reloadBackupInfo()
        guard let due = nextBackupDate, !Task.isCancelled else { return }
        guard due <= Date() else { armBackupTimer(); return }
        do { try await backupNow() } catch { /* Settings shows the failure. */ }
    }

    private func armBackupTimer() {
        backupTimer?.cancel()
        guard let due = nextBackupDate else { return }
        backupTimer = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(max(1, due.timeIntervalSinceNow))) }
            catch { return }
            guard let self, !Task.isCancelled else { return }
            await runDueBackup()
        }
    }

    func start(manualRetry: Bool = false) async {
        guard !isResetPending else { return }
        guard !isLoading, replica == nil || manualRetry else { return }
        isLoading = true

        errorMessage = nil
        recoveryAction = nil
        defer {
            isLoading = false
            scheduleSavedRecordCheck()
        }
        do {
            // Reject malformed test requests before reset or disk/network work.
            if case .invalid = mode {
                throw SyncError.unavailable("Set a valid isolated test workspace.")
            }
            // Claim the notebook before reset or any other disk work.
            if claimsDirectory, !ownsDirectory {
                do { try NotebookDirectoryLock.claim(directory) }
                catch is NotebookDirectoryLock.InUse {
                    #if os(macOS)
                    if Self.handOffToRunningCopy() { return }
                    #endif
                    throw NotebookDirectoryLock.InUse()
                }
                ownsDirectory = true
                syncEventLog.isPersistent = true
            }
            // Run before opening documents or starting any sync/save tasks.
            if replica == nil, UserDefaults.standard.bool(forKey: "meh.md.resetLocalStorage") {
                let manager = FileManager.default
                let paths = [directory,
                             documentsDirectory.appending(path: "Notebook Copies"),
                             URL.applicationSupportDirectory.appending(path: "Notes")]
                for path in paths where manager.fileExists(atPath: path.path) {
                    try manager.removeItem(at: path)
                }
                storageStore.removeCredentials()
                // Keep the request until every removal succeeds, so failures
                // block startup and can be retried without opening partial data.
                if let identifier = Bundle.main.bundleIdentifier {
                    UserDefaults.standard.removePersistentDomain(forName: identifier)
                }
                UserDefaults.standard.removeObject(forKey: "meh.md.resetLocalStorage")
                UserDefaults.standard.synchronize()
                // The choice was read at launch; the reset returns to iCloud.
                if canChooseSyncStorage {
                    syncStorage = storageStore.storage
                    s3Configuration = storageStore.s3Configuration
                    previousSyncStorage = nil
                    recentStorageSwitch = nil
                }
            }
            if usesSync { syncEventLog.record("workspace opening") }
            if replica == nil {
                #if DEBUG && !NOTEBOOK_PERFORMANCE_HOST
                // Custom optimized probes link Release NoteCore, which omits
                // this DEBUG fixture. Real app tests use an isolated preview.
                if isPreview,
                   ProcessInfo.processInfo.environment[
                    "MEH_NOTEBOOK_HISTORY_FIXTURE"
                   ] == "1" {
                    try await NoteHistoryTestFixture.seed(directory: directory)
                }
                #endif
                let loaded = NotebookReplica(directory: directory)
                try await loaded.load()
                let welcome: NotebookWelcomeNote = Bundle.main.preferredLocalizations.first == "de"
                    ? .german : .english
                if loaded.catalogSnapshot == nil {
                    if usesSync && !isPreview { try await loaded.createNotebookForSync() }
                    else { try await loaded.createLocalNotebook() }
                    if offersWelcomeNote {
                        try await loaded.addWelcomeNote(welcome)
                        welcomeNoteID = welcome.id
                    }
                } else {
                    #if DEBUG
                    if case .cloud = mode, offersWelcomeNote,
                       try await loaded.addMissingWelcomeNote(welcome) {
                        welcomeNoteID = welcome.id
                    }
                    #endif
                }
                #if DEBUG
                try await NotebookUITestFixture.seedIfRequested(
                    loaded, isPreview: isPreview, directory: directory,
                    documentsDirectory: documentsDirectory
                )
                #endif
                // Fresh and existing notebooks are writable before account
                // discovery or any network request.
                replica = loaded
            }
            if usesSync, let replica {
                lastSuccessfulSync = nil
                if let scope = try? NotebookSyncCoordinator.boundScope(
                    for: replica, likeScope: syncStorage == .s3 ? "s3://" : ""),
                   let notebookID = replica.catalogSnapshot?.notebookID {
                    loadLastSuccessfulSync(scope: scope, notebookID: notebookID)
                }
            }
            #if DEBUG
            if isPreviewCloudCleanupFixture {
                snapshotMaintenanceStatus = SyncSnapshotMaintenanceStatus(
                    lastSuccessfulCleanup: nil, maximumSnapshotsPerDocument: 10,
                    retainedSnapshotBytes: 100, hasPendingCleanup: true,
                    skippedRecordCount: previewSkippedRecordCount
                )
            }
            if isPreviewSyncStatusFixture,
               let state = ProcessInfo.processInfo.environment[
                "MEH_NOTEBOOK_SYNC_SAVE_STATE"
               ], ["waiting", "failed", "prolonged"].contains(state),
               !didSeedPreviewRetryFixture {
                let now = Date()
                let deadline = now.addingTimeInterval(120)
                notebookTransport = NotebookSyncStatusPreviewTransport(
                    runID: directory.lastPathComponent,
                    retryNotBefore: deadline
                )
                syncRetryNotBefore = deadline
                let error: any Error = state == "failed"
                    ? LocalNoteSaveFailure(underlyingError: POSIXError(.ENOSPC))
                    : SyncError.localSaveRequired
                recordSyncFailure(error, retryWillOccurAutomatically: true)
                if state == "prolonged" {
                    syncWaitStartedAt = now.addingTimeInterval(-61)
                }
                didSeedPreviewRetryFixture = true
            }
            if isPreviewRetryFixture, !didSeedPreviewRetryFixture {
                let retryNotBefore = Date().addingTimeInterval(previewRetryDelay)
                notebookTransport = NotebookSyncStatusPreviewTransport(
                    runID: directory.lastPathComponent,
                    retryNotBefore: retryNotBefore
                )
                syncRetryNotBefore = retryNotBefore
                let offline = previewRetryTest == "offline"
                recordSyncFailure(
                    URLError(offline ? .notConnectedToInternet : .timedOut),
                    retryWillOccurAutomatically: offline
                )
                didSeedPreviewRetryFixture = true
            }
            if isPreviewUpdateRequirementFixture {
                let error = SyncError.updateRequired(requiredVersion: 3)
                syncHalt = SyncHaltStatus(
                    reason: .updateRequired,
                    underlyingError: error,
                    isRecoverable: false
                )
                recordSyncFailure(
                    error, retryWillOccurAutomatically: false
                )
                recordUpdateRequirement(from: error)
            }
            #endif
            // A local backup can succeed even when the following cloud
            // exchange is delayed or unavailable.
            await runDueBackup()
            startConnectivityMonitoring()
            startAccountAvailabilityMonitoring()
#if DEBUG
            if !isPreviewSyncStatusFixture {
                await refresh(whileLoading: true, manual: manualRetry, trigger: "startup")
            }
#else
            await refresh(whileLoading: true, manual: manualRetry, trigger: "startup")
#endif
            await runDueBackup()
        } catch {
            setRecoveryAction(for: error)
            errorMessage = error.localizedDescription
        }
    }

    func recoverCatalog() async {
        await recover(.catalog)
    }

    func recoverPendingIssue() async {
        guard let recoveryAction else { return }
        await recover(recoveryAction.kind)
    }

    private func recover(_ kind: RecoveryAction.Kind) async {
        guard !isResetPending else { return }
        guard !isLoading, !isRefreshing else { return }
        // Claim activation ownership before the first suspension so Start and
        // recovery cannot concurrently mutate the same durable files.
        isLoading = true
        do {
            switch kind {
            case .catalog:
                let recovering = replica ?? NotebookReplica(directory: directory)
                try await recovering.recoverCatalogFromPrevious()
                replica = recovering
            }
            recoveryAction = nil
            errorMessage = nil
            isLoading = false
            await refresh()
        } catch {
            isLoading = false
            setRecoveryAction(for: error)
            errorMessage = error.localizedDescription
        }
    }

#if os(macOS)
    /// Brings another running copy of this app to the front and quits this
    /// one. Returns false when no such copy is running.
    static func handOffToRunningCopy() -> Bool {
        let current = NSRunningApplication.current
        guard let identifier = current.bundleIdentifier,
              let other = NSRunningApplication.runningApplications(
                withBundleIdentifier: identifier
              ).first(where: {
                  $0.processIdentifier != current.processIdentifier
                      && !$0.isTerminated
              })
        else { return false }
        other.activate()
        NSApplication.shared.terminate(nil)
        return true
    }
    #endif

    private var syncTime: Duration { syncClock.elapsed() }

    /// Whether a timer or a started task will refresh later. Tests use this
    /// to prove that nothing more can happen without a new trigger.
    var hasPendingRefresh: Bool {
        startingRefreshes > 0 || scheduledRefresh.map { !$0.isCancelled } ?? false
    }

    private func startRefresh(_ work: @escaping @MainActor () async -> Void) {
        startingRefreshes += 1
        Task {
            await work()
            startingRefreshes -= 1
        }
    }

    func noteDidEdit() {
        cancelSnapshotMaintenance()
        guard !isResetPending, automaticSync, usesSync else { return }
        syncSchedule.noteEdited(at: syncTime)
        armScheduledRefresh()
    }

    /// Syncs unsynced edits soon instead of after the idle delay, for
    /// moments when the person is clearly done typing: leaving a note,
    /// hiding the keyboard, ticking a checkbox, or switching apps on Mac.
    func editingDidFinish(trigger: String) {
        Task { await syncFinishedEditing(trigger: trigger) }
    }

    func syncFinishedEditing(trigger: String) async {
        guard !isResetPending, automaticSync, usesSync else { return }
        let finishedAt = syncTime
        // Sync sends what's on disk, so save the open notes first.
        try? await replica?.flushOpenNotes()
        guard !isResetPending, automaticSync,
              syncSchedule.finishEditing(at: syncTime, editedBefore: finishedAt)
        else { return }
        pendingSyncTrigger = trigger
        armScheduledRefresh()
    }

    func requestAutomaticRefresh(trigger: String) {
        guard !isResetPending, automaticSync else { return }
        scheduleRefresh(trigger: trigger)
    }

    var allowsBackgroundSync: Bool {
        usesSync && automaticSync && !isResetPending
    }

    /// One sync pass that also asks the server for changes a silent push
    /// may have missed. It runs as its own task, so a background wake that
    /// expires leaves the pass to finish at the next launch instead of
    /// cancelling it midway.
    func syncInBackground() async {
        guard allowsBackgroundSync else { return }
        if replica == nil {
            // Startup's first pass checks the server with a new transport.
            if !isLoading { startRefresh { await self.start() } }
        } else {
            pendingServerCheck = true
            // Joins a running pass as an immediate follow-up.
            startRefresh { await self.refresh(trigger: "background task") }
        }
        while isLoading || isRefreshing || hasPendingRefresh {
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
        }
    }

    func contentDidSave(trigger: String = "saved content or catalog update") {
        guard !isResetPending, !isPreview else { return }
        scheduleRefresh(trigger: trigger)
    }

    /// Adds a note to the default New Note folder without a window, for
    /// the Create Note shortcut. The system may have launched the app just
    /// for this, so it opens the notebook first.
    func createNote(
        text: String, name: String?,
        authorize: @escaping @MainActor (UUID) throws -> Void = { _ in }
    ) async throws -> UUID {
        // One at a time, so two quick runs can't pick the same name.
        let previous = noteCreation
        let creation = Task {
            _ = try? await previous?.value
            return try await addNote(text: text, name: name, authorize: authorize)
        }
        noteCreation = creation
        let id = try await creation.value
        automationDidSave("note created by automation")
        return id
    }

    func findNotes(_ query: String) async throws -> [NotebookSearchResult] {
        let corpus = try await openedReplica().searchCorpus()
        let results = await Self.search(corpus, for: query)
        try Task.checkCancellation()
        return activeResults(results, notebook: corpus.notebookID)
    }

    // Keep cancellation from the caller visible to the per-note search loop.
    @concurrent nonisolated private static func search(
        _ corpus: NotebookSearchCorpus, for query: String
    ) async -> [NotebookSearchResult] {
        corpus.search(query)
    }

    func activeResults(_ results: [NotebookSearchResult], notebook: UUID) -> [NotebookSearchResult] {
        guard let replica, replica.catalogSnapshot?.notebookID == notebook, !isResetPending
        else { return [] }
        let active = Set(replica.placements.lazy.filter {
            $0.item.kind == .note && !$0.isInTrash && !$0.item.isPermanentlyDeleted
        }.map { $0.item.id })
        return results.filter { active.contains($0.id) }
    }

    func readNote(_ id: UUID) async throws -> String {
        guard let text = try await openedReplica().noteTextPrefix(for: id, characterLimit: .max)
        else { throw NotebookReplicaError.noteUnavailable(id) }
        return text
    }

    func appendNote(
        _ id: UUID, text: String, authorize: @MainActor (UUID) throws -> Void = { _ in }
    ) async throws {
        let replica = try await openedReplica()
        let session = try await replica.openNote(id)
        guard let notebook = replica.catalogSnapshot?.notebookID,
              replica.linkNotes.contains(where: { $0.id == id }), session.isEditingEnabled
        else { throw NotebookReplicaError.noteUnavailable(id) }
        try authorize(notebook)
        // Insert into the live document without replacing concurrent edits.
        try session.replaceText(in: NSRange(location: session.text.utf16.count, length: 0),
                                with: text)
        try await session.flush()
        automationDidSave("note appended by automation")
    }

    private func automationDidSave(_ trigger: String) {
        contentDidSave(trigger: trigger)
        if !isForeground, usesSync, automaticSync { syncCreatedNote(trigger: trigger) }
    }

    /// Without an active window nothing schedules sync, and the system may
    /// suspend the app as soon as the action returns. Waiting for sync in
    /// the action could run past its time limit on a slow network, so this
    /// syncs afterwards and keeps the app running until no refresh is left.
    private func syncCreatedNote(trigger: String) {
        #if os(iOS)
        var lease = UIBackgroundTaskIdentifier.invalid
        let end = {
            guard lease != .invalid else { return }
            UIApplication.shared.endBackgroundTask(lease)
            lease = .invalid
        }
        lease = UIApplication.shared.beginBackgroundTask(
            withName: "Sync note from Shortcuts", expirationHandler: end)
        #else
        let end = {}
        #endif
        Task {
            while isLoading { try? await Task.sleep(for: .milliseconds(50)) }
            await refresh(trigger: trigger)
            // A refresh that was already running syncs the note in a
            // follow-up.
            while isRefreshing || hasPendingRefresh {
                try? await Task.sleep(for: .milliseconds(50))
            }
            end()
        }
    }

    private func addNote(
        text: String, name: String?, authorize: @MainActor (UUID) throws -> Void
    ) async throws -> UUID {
        let replica = try await openedReplica()
        let parentID = replica.defaultNewNoteParentID
        let siblingNames = replica.placements.compactMap { placement in
            placement.parentID == parentID && !placement.isInTrash
                ? placement.item.name : nil
        }
        return try await replica.createNote(
            name: NotebookNoteName.newFilename(
                named: name, existingNames: siblingNames),
            text: text, parentID: parentID, authorize: authorize
        )
    }

    private func openedReplica() async throws -> NotebookReplica {
        if replica == nil, !isLoading { Task.immediate { await start() } }
        // `start()` opens the notebook before its first sync, so this
        // doesn't wait for the network.
        while true {
            if let replica { return replica }
            guard isLoading else {
                throw NotebookUnavailableError(reason: errorMessage)
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// The reset is durable before the current workspace stops accepting work.
    /// The next launch removes local files before opening documents or sync.
    func localStorageResetWasScheduled() {
        guard !isResetPending else { return }
        isResetPending = true
        cancelSnapshotMaintenance()
        dropSavedRecordCheck()
        snapshotMaintenanceStatus = nil
        cloudCleanupError = nil
        manualSnapshotCleanupRequested = false
        lastSuccessfulSync = nil
        publicationRetryPending = false
        replica?.suspendLocalEditsForPendingReset()
        scheduledRefresh?.cancel()
        scheduledRefresh = nil
        storagePollTask?.cancel()
        storagePollTask = nil
        syncSchedule.clearPending()
        needsAnotherRefresh = false
        needsImmediateRefresh = false
        needsManualRefresh = false
        cloudActivityTask?.cancel()
        cloudActivityTask = nil
        accountAvailabilityTask?.cancel()
        accountAvailabilityTask = nil
        pendingAccountRecheck = false
        connectivityMonitor?.cancel()
        connectivityMonitor = nil
        transportGeneration = UUID()
        attachmentSync?.stop()
        attachmentSync = nil
        attachmentSyncPreparation = nil
        if let transport = notebookTransport as? any HaltableSyncTransport {
            Task { await transport.retire() }
        }
    }

    private func scheduleRefresh(trigger: String, notBefore: Date? = nil) {
        cancelSnapshotMaintenance()
        guard !isResetPending, !isChangingStorage else { return }
        if isSyncUpdateRequired {
            Task { await publishCopies() }
            return
        }
        pendingSyncTrigger = trigger
        syncSchedule.request(at: syncTime)
        armScheduledRefresh(notBefore: notBefore)
    }

    private func armScheduledRefresh(notBefore: Date? = nil) {
        guard !isResetPending, !isChangingStorage else { return }
        guard !isSyncUpdateRequired else { return }
        guard let policyDelay = syncSchedule.delay(at: syncTime) else { return }
        scheduledRefresh?.cancel()
        guard isForeground || !usesSync || !automaticSync else { return }
        let now = syncClock.now()
        let retryDelay = Duration.seconds(max(
            0, (notBefore ?? syncRetryNotBefore ?? now).timeIntervalSince(now)
        ))
        // Recheck the transport's monotonic cooldown periodically so a
        // corrected calendar cannot strand a previously scheduled refresh.
        let delay = max(policyDelay, min(retryDelay, .seconds(60)))
        let deadline = syncTime + delay
        let sleepUntil = syncClock.sleepUntil
        scheduledRefresh = Task { @MainActor [weak self] in
            do { try await sleepUntil(deadline) }
            catch { return }
            guard let self, !Task.isCancelled else { return }
            scheduledRefresh = nil
            if usesSync && !automaticSync {
                syncSchedule.clearPending()
                await publishCopies()
            } else { await refresh(trigger: pendingSyncTrigger) }
        }
    }

    func sceneActivityChanged(id: UUID, isActive: Bool) {
        sceneActivityChanged(id: id, phase: isActive ? .active : .inactive)
    }

    func sceneActivityChanged(id: UUID, phase: SceneActivityPhase) {
        guard sceneActivityPhases[id] != phase else { return }
        sceneActivityPhases[id] = phase
        if phase == .active {
            activeSceneIDs.insert(id)
        } else {
            activeSceneIDs.remove(id)
        }
        if usesSync {
            syncEventLog.record("scene phase changed: " + phase.rawValue, counts: [
                "active_scenes": activeSceneIDs.count
            ])
        }
        updateForegroundActivity()
        #if os(iOS)
        if phase == .background {
            Task { await syncEventLog.flush() }
        }
        #endif
    }

    func sceneDidClose(id: UUID) {
        shownFiles[id] = nil
        let wasKnown = sceneActivityPhases.removeValue(forKey: id) != nil
        activeSceneIDs.remove(id)
        if usesSync, wasKnown {
            syncEventLog.record("scene closed", counts: [
                "active_scenes": activeSceneIDs.count
            ])
        }
        updateForegroundActivity()
    }

    private func updateForegroundActivity() {
        let newForeground = !activeSceneIDs.isEmpty
        let changed = isForeground != newForeground
        isForeground = newForeground
        if changed, newForeground, usesSync, isRefreshing,
           let startedRefreshAt {
            let elapsed = (syncClock.elapsed() - startedRefreshAt).components
            let milliseconds = elapsed.seconds * 1_000
                + elapsed.attoseconds / 1_000_000_000_000_000
            let phase = sync?.status == .syncing
                ? sync?.progress?.phase.rawValue ?? "preparing"
                : preparationProgress?.phase.rawValue ?? "preparing"
            syncEventLog.record("foreground resumed unfinished sync: "
                + phase, counts: [
                    "elapsed_ms": Int(milliseconds)
                ])
        }
        if changed, !newForeground { cancelSnapshotMaintenance() }
        if changed, newForeground, !isResetPending, !automaticSync,
           manualSnapshotCleanupRequested {
            // A requested cleanup remains authorized across suspension even
            // when ordinary automatic sync is turned off. Receive first again.
            startRefresh { await self.refresh(manual: true, trigger: "resume requested cleanup") }
        }
        guard !isResetPending, automaticSync, changed else { return }
        if newForeground {
            cancelSnapshotMaintenance()
            snapshotMaintenanceStatus = nil
            cloudCleanupError = nil
            pendingAccountRecheck = true
            pendingServerCheck = true
            requestAutomaticRefresh(trigger: "foreground activation")
        } else {
            // App retry timers stop here. CloudKit pushes and the scheduled
            // background task can sync until the next activation.
            scheduledRefresh?.cancel()
            scheduledRefresh = nil
            storagePollTask?.cancel()
            storagePollTask = nil
            if usesSync {
                #if os(iOS)
                // Ask before the final exchange, which may not finish in time.
                if self === Self.shared { NotebookSyncBackgroundScheduler.scheduleNext() }
                #endif
                startRefresh {
                    do { try await self.replica?.flushOpenNotes() }
                    catch { self.errorMessage = error.localizedDescription; return }
                    await self.refresh(trigger: "background transition")
                }
            }
        }
    }

    func remoteNotificationRegistrationDidSucceed() {
        notificationRegistrationError = nil
        syncEventLog.record("remote notification registration succeeded")
    }

    func remoteNotificationRegistrationDidFail(_ error: any Error) {
        notificationRegistrationError = String(localized: "Automatic change notifications are unavailable. Opening the app or using Sync Now still checks for changes.")
        syncEventLog.record("remote notification registration failed: "
            + NotebookSyncEventLog.errorCode(error))
    }

    private func startConnectivityMonitoring() {
        guard usesSync, automaticSync, connectivityMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let status = path.status
            Task { @MainActor in
                guard let self else { return }
                let previous = self.previousConnectivity
                self.previousConnectivity = status
                guard status == .satisfied, previous != nil, previous != .satisfied else { return }
                self.syncEventLog.record("network connection restored")
                if self.isForeground { self.scheduleRefresh(trigger: "network restored") }
            }
        }
        monitor.start(queue: DispatchQueue(label: "meh.notebook.connectivity"))
        connectivityMonitor = monitor
    }

    private func startAccountAvailabilityMonitoring() {
        guard let notification = mode.accountChangedNotification, automaticSync,
              accountAvailabilityTask == nil else { return }
        // No transport exists when first account discovery fails. Observe
        // availability independently, so signing in can finish first joining.
        accountAvailabilityTask = Task { @MainActor [weak self] in
            for await _ in NotificationCenter.default.notifications(named: notification) {
                guard !Task.isCancelled else { return }
                self?.cloudAccountAvailabilityChanged()
            }
        }
    }

    func cloudAccountAvailabilityChanged() {
        guard !isResetPending else { return }
        cancelSnapshotMaintenance()
        snapshotMaintenanceStatus = nil
        cloudCleanupError = nil
        guard automaticSync else { return }
        pendingAccountRecheck = true
        searchScopeGeneration += 1
        syncEventLog.record("iCloud account availability changed")
        if isForeground { requestAutomaticRefresh(trigger: "iCloud account availability changed") }
    }

    func refresh(
        whileLoading: Bool = false, manual: Bool = false, trigger: String = "recovery"
    ) async {
        guard !isResetPending, !isChangingStorage else { return }
        guard whileLoading || !isLoading else { return }
        guard let replica else { return }
        if manual { pendingServerCheck = true }
        // While the user decides about another notebook in the storage, only
        // a manual pass reads it again; each one lists the whole folder.
        if isSyncUpdateRequired || (!manual && storageMismatch != nil) {
            // Publishing the copies serves the pending request.
            syncSchedule.clearPending()
            try? await replica.cleanupDeletedContent()
            await publishCopies()
            return
        }
        await updateRetryDeadline()
        if !manual, !whileLoading,
           let deadline = syncRetryNotBefore, deadline > syncClock.now() {
            if isForeground { scheduleRefresh(trigger: trigger, notBefore: deadline) }
            return
        }
        guard !isRefreshing else {
            if manual { showSyncCheck = true }
            if usesSync { syncEventLog.record("refresh coalesced: " + trigger) }
            needsAnotherRefresh = true
            needsImmediateRefresh = needsImmediateRefresh || manual || !isForeground
            needsManualRefresh = needsManualRefresh || manual
            return
        }
        scheduledRefresh?.cancel()
        scheduledRefresh = nil
        storagePollTask?.cancel()
        storagePollTask = nil
        syncSchedule.clearPending()
        plannedRetryDate = nil
        plannedRetryUptime = nil
        plannedRetryDelay = nil
        isRefreshing = true
        let maintenance = snapshotMaintenanceTask
        cancelSnapshotMaintenance()
        await maintenance?.value
        guard !isResetPending else { isRefreshing = false; return }
        startedRefreshAt = syncClock.elapsed()
        // The app may enter the background after this exchange starts, so
        // acquire the lease for every refresh that owns the exchange.
        beginBackgroundExecutionIfNeeded()
        var failure: (any Error)?
        defer {
            endBackgroundExecution()
            isRefreshing = false
            startedRefreshAt = nil
            if !needsAnotherRefresh { scheduleSnapshotMaintenance() }
            scheduleSavedRecordCheck()
            if needsAnotherRefresh {
                needsAnotherRefresh = false
                if needsImmediateRefresh {
                    let manual = needsManualRefresh
                    needsImmediateRefresh = false
                    needsManualRefresh = false
                    startRefresh {
                        await self.refresh(manual: manual, trigger: "coalesced follow-up")
                    }
                } else {
                    contentDidSave(trigger: "coalesced follow-up")
                }
            }
        }
        if usesSync {
            syncEventLog.record("refresh started: " + (manual ? "manual" : trigger))
            let refreshStarted = syncClock.now()
            beginSyncPresentation(manual: manual)
            var hasBinding = false
            do {
                syncEventLog.record("notebook transport preparing")
                let recheckAccount = pendingAccountRecheck
                pendingAccountRecheck = false
                try await prepareNotebookTransport(recoverIfHalted: manual,
                                                   recheckAccount: recheckAccount)
                guard !isResetPending else {
                    endSyncPresentation()
                    return
                }
                syncEventLog.record("notebook transport ready")
                guard let notebookTransport else {
                    throw SyncError.unavailable(
                        String(localized: "Notebook sync setup has not completed.")
                    )
                }
                if pendingServerCheck,
                   let active = notebookTransport as? any ActiveSyncTransport {
                    // The transport keeps the request until a check succeeds.
                    pendingServerCheck = false
                    await active.requestServerCheck()
                }
                let coordinator = sync ?? NotebookSyncCoordinator(
                    replica: replica,
                    transport: notebookTransport,
                    diagnosticLog: syncEventLog
                )
                sync = coordinator
                hasBinding = try coordinator.hasDurableBinding()
                if hasBinding, let notebookID = replica.catalogSnapshot?.notebookID {
                    loadLastSuccessfulSync(
                        scope: notebookTransport.scope, notebookID: notebookID
                    )
                }
                guard !isResetPending else {
                    endSyncPresentation()
                    return
                }
                syncSetupError = nil
                await coordinator.synchronize()
                failure = coordinator.lastError
                hasBinding = (try? coordinator.hasDurableBinding()) == true
                if case .exchanged(let date) = coordinator.status, hasBinding,
                   let notebookID = replica.catalogSnapshot?.notebookID {
                    lastSuccessfulSync = date
                    persistLastSuccessfulSync(
                        date, scope: notebookTransport.scope, notebookID: notebookID
                    )
                }
                if case .failed(let message) = coordinator.status {
                    if !hasBinding { errorMessage = message }
                } else { errorMessage = nil }
            } catch {
                failure = error
                syncEventLog.record("sync setup failed: " + NotebookSyncEventLog.errorCode(error))
                syncSetupError = error.localizedDescription
                setRecoveryAction(for: error)
                if !hasBinding { errorMessage = error.localizedDescription }
            }
            await updateRetryDeadline()
            syncHalt = await (notebookTransport as? any HaltableSyncTransport)?.haltStatus()
            if syncHalt?.reason == .accountChanged {
                lastSuccessfulSync = nil
            }
            // Another failure, such as being offline, says nothing new about
            // which notebook the storage holds, so the choice stays offered.
            if let mismatch = failure as? NotebookStorageMismatch {
                storageMismatch = mismatch
            } else if failure == nil {
                storageMismatch = nil
            }
            if let failure {
                if let syncError = failure as? SyncError,
                   syncError == .scopeChanged || syncError == .identityConflict {
                    lastSuccessfulSync = nil
                }
                recordUpdateRequirement(from: failure)
                if let syncHalt { recordUpdateRequirement(from: syncHalt.underlyingError) }
                let now = syncClock.now()
                // A halt without a known cause, or one that needs no user
                // action, is rebuilt on the next refresh, so schedule one
                // with the usual backoff.
                plannedRetryDate = syncHalt == nil || syncHalt?.reason == .other
                    || syncHalt?.reason == .interrupted
                    ? retryPolicy.retryDate(
                        for: failure, now: now,
                        serverNotBefore: syncRetryNotBefore,
                        always: syncHalt != nil) : nil
                plannedRetryUptime = plannedRetryDate == nil ? nil
                    : syncClock.uptime()
                plannedRetryDelay = plannedRetryDate.map {
                    max(0, $0.timeIntervalSince(now))
                }
                if let deadline = plannedRetryDate {
                    syncRetryNotBefore = deadline
                    if automaticSync, isForeground {
                        scheduleRefresh(trigger: "scheduled retry", notBefore: deadline)
                    }
                }
                recordSyncFailure(
                    failure,
                    retryWillOccurAutomatically: automaticSync && plannedRetryDate != nil
                )
            } else {
                syncFailure = nil
                syncWaitStartedAt = nil
                syncUpdateRequiredVersion = nil
                if hasBinding { synchronizeAttachments() }
                retryPolicy.reset()
                plannedRetryDate = nil
                plannedRetryUptime = nil
                plannedRetryDelay = nil
                if automaticSync, sync?.status == .pending { needsAnotherRefresh = true }
            }
            if publicationRetryPending {
                publicationRetryPending = false
                await schedulePublicationRetry(generation: transportGeneration)
            }
            endSyncPresentation()
            armStoragePoll()
            #if os(iOS)
            // A pass in the background now knows whether changes are left.
            if !isForeground, self === Self.shared { NotebookSyncBackgroundScheduler.scheduleNext() }
            #endif
            syncEventLog.record("refresh ended", counts: [
                "duration_ms": Int(syncClock.now().timeIntervalSince(refreshStarted) * 1_000)
            ])
        }
        do { try await replica.cleanupDeletedContent() }
        catch {
            if usesSync {
                syncEventLog.record("local deletion cleanup failed: "
                    + NotebookSyncEventLog.errorCode(error))
            }
        }
        await publishCopies()
    }

    /// Starts a manual exchange only when the status control is idle and the
    /// retry deadline has elapsed. Repeated taps do not queue follow-up work.
    func requestSyncFromStatus() async {
        guard usesSync, canRetrySync, !isLoading, !isRefreshing,
              !statusSyncRequestInFlight else { return }
        statusSyncRequestInFlight = true
        defer { statusSyncRequestInFlight = false }
        await updateRetryDeadline()
        guard usesSync, canRetrySync, !isLoading, !isRefreshing,
              syncRetryNotBefore.map({ $0 <= syncClock.now() }) ?? true else { return }
        await refresh(manual: true, trigger: "sync status button")
    }

    private func beginSyncPresentation(manual: Bool) {
        isSyncing = true
        showSyncCheck = manual
        slowSyncIndicator?.cancel()
        let slowDeadline = syncTime + .seconds(2)
        let syncClock = syncClock
        slowSyncIndicator = Task { @MainActor in
            do { try await syncClock.sleepUntil(slowDeadline) } catch { return }
            if isSyncing { showSyncCheck = true }
        }
        syncMonitor?.cancel()
        syncMonitor = Task { @MainActor in
            while !Task.isCancelled, isSyncing {
                await updateRetryDeadline()
                do { try await syncClock.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }

    private func beginBackgroundExecutionIfNeeded() {
        #if os(iOS)
        guard backgroundExecution == .invalid else { return }
        backgroundExecution = UIApplication.shared.beginBackgroundTask(
            withName: "Save notebook sync progress"
        ) { [weak self] in
            Task { @MainActor in
                guard let self, self.backgroundExecution != .invalid else { return }
                if self.usesSync {
                    self.syncEventLog.record("background execution lease expired")
                }
                self.endBackgroundExecution()
                await self.syncEventLog.flush()
            }
        }
        if usesSync {
            syncEventLog.record(backgroundExecution == .invalid
                ? "background execution lease unavailable"
                : "background execution lease acquired")
        }
        #endif
    }

    private func endBackgroundExecution() {
        #if os(iOS)
        guard backgroundExecution != .invalid else { return }
        let identifier = backgroundExecution
        backgroundExecution = .invalid
        UIApplication.shared.endBackgroundTask(identifier)
        if usesSync { syncEventLog.record("background execution lease released") }
        #endif
    }

    /// Reports arrive on separate tasks, so ignore late or out-of-order ones.
    private func showPreparationProgress(
        _ completed: Int, of total: Int, for preparation: UUID
    ) {
        guard preparationID == preparation,
              completed >= preparationProgress?.completedUnits ?? 0 else { return }
        preparationProgress = NotebookSyncProgress(
            phase: .verifyingSavedState, receivedRecords: 0,
            completedNotes: 0, totalNotes: 0, lastProgressAt: Date(),
            completedUnits: completed, totalUnits: total
        )
    }

    private func endSyncPresentation() {
        slowSyncIndicator?.cancel()
        syncMonitor?.cancel()
        isSyncing = false
        showSyncCheck = false
    }

    private func recordUpdateRequirement(from error: any Error) {
        guard let syncError = error as? SyncError,
              case .updateRequired(let version) = syncError else { return }
        syncUpdateRequiredVersion = version
        publicationRetryPending = false
        scheduledRefresh?.cancel()
        scheduledRefresh = nil
        syncSchedule.clearPending()
        needsAnotherRefresh = false
        needsImmediateRefresh = false
        needsManualRefresh = false
        plannedRetryDate = nil
        plannedRetryUptime = nil
        plannedRetryDelay = nil
        syncRetryNotBefore = nil
        retryPolicy.reset()
        syncEventLog.record("sync paused: app update required", counts: [
            "required_format_version": Int(clamping: version)
        ])
    }

    private func updateRetryDeadline() async {
        if let plannedRetryUptime, let plannedRetryDelay {
            let elapsed = max(0, syncClock.uptime() - plannedRetryUptime)
            let remaining = max(0, plannedRetryDelay - elapsed)
            plannedRetryDate = remaining > 0
                ? syncClock.now().addingTimeInterval(remaining) : nil
        }
        let notebook = await notebookTransport?.retryNotBefore()
        let now = syncClock.now()
        let deadline = [notebook, plannedRetryDate].compactMap { $0 }
            .filter { $0 > now }.max()
        if deadline != syncRetryNotBefore {
            if let deadline {
                syncEventLog.record("retry cooldown observed", counts: [
                    "remaining_seconds": max(0, Int(ceil(deadline.timeIntervalSince(now))))
                ])
            } else if syncRetryNotBefore != nil {
                syncEventLog.record("retry cooldown elapsed")
            }
        }
        syncRetryNotBefore = deadline
    }

    private func prepareNotebookTransport(recoverIfHalted: Bool,
                                          recheckAccount: Bool = false) async throws {
        let preparation = UUID()
        preparationID = preparation
        defer {
            preparationID = nil
            preparationProgress = nil
        }
        var expectedScope: String?
        var expectedNotebookID: UUID?
        if let existing = notebookTransport {
            guard let haltable = existing as? any HaltableSyncTransport,
                  let halt = await haltable.haltStatus() else { return }
            syncHalt = halt
            // A sign-out is checked again on any refresh, so a missed account
            // notification can't leave it stuck. Building the transport anew
            // still refuses another account.
            let signedOut = halt.underlyingError as? CloudKitSyncTransportError == .signedOut
            let accountRecheck = (recheckAccount || signedOut) && halt.reason == .accountChanged
            // An interruption needs no user action, so any refresh may rebuild.
            // Neither does a halt without a known cause: a relaunch would
            // rebuild the transport from the same saved state.
            // A cause that keeps failing, such as missing iCloud permission,
            // stops being rebuilt automatically; Try Again still does.
            let recover = recoverIfHalted || halt.reason == .interrupted
            let rebuildsUnknown = halt.reason == .other
                && (recoverIfHalted || retryPolicy.mayRetryUnknownFailure)
            guard (recover && halt.isRecoverable) || rebuildsUnknown
                || accountRecheck else {
                throw halt.underlyingError
            }
            // refresh owns the exchange throughout retirement and replacement.
            // Invalidate hints before suspending; old callbacks cannot start a
            // pass against the replacement coordinator.
            transportGeneration = UUID()
            snapshotMaintenanceStatus = nil
            dropSavedRecordCheck()
            cloudCleanupError = nil
            publicationRetryPending = false
            cloudActivityTask?.cancel()
            cloudActivityTask = nil
            await haltable.retire()
            sync = nil
            expectedScope = existing.scope
            if let replica, (try? NotebookSyncCoordinator(replica: replica, transport: existing)
                .hasDurableBinding()) == true {
                expectedNotebookID = replica.catalogSnapshot?.notebookID
            }
            syncEventLog.record("rebuilding halted cloud transport")
            // Retain the retired instance until creation succeeds, so another
            // manual attempt retains both the halt reason and expected scope.
        }
        let transport: any SyncTransport
        if syncStorage == .s3, let s3TransportFactory {
            transport = try await s3TransportFactory()
        } else if let transportFactory {
            transport = try await transportFactory(expectedScope)
        } else {
            switch mode {
            case .cloud where syncStorage == .s3:
                transport = try makeS3Transport()
            case .cloud:
                #if NOTEBOOK_CLOUD_UI_LAB
                guard let scope = cloudUITestScope else { throw SyncError.invalidRecord }
                transport = try await CloudKitSyncTransport.makeIsolatedNotebookLab(
                    containerIdentifier: "iCloud.de.andreas-sk.meh-md",
                    stateDirectory: directory.appending(path: "CloudKit"),
                    runID: scope.runID, automaticallySync: automaticSync,
                    expectedScope: expectedScope, expectedNotebookID: expectedNotebookID
                )
                #else
                transport = try await CloudKitSyncTransport.makeNotebook(
                    containerIdentifier: "iCloud.de.andreas-sk.meh-md",
                    stateDirectory: directory.appending(path: "CloudKit"),
                    automaticallySync: automaticSync,
                    expectedScope: expectedScope,
                    expectedNotebookID: expectedNotebookID,
                    validationProgress: { [weak self] completed, total in
                        Task { @MainActor in
                            self?.showPreparationProgress(
                                completed, of: total, for: preparation
                            )
                        }
                    }
                )
                #endif
            case .development(let endpoint, let name):
                transport = LocalSyncTransport(
                    baseURL: endpoint,
                    workspace: name,
                    protocolVersion: 2
                )
#if DEBUG
            case .preview where isPreviewSyncStatusFixture:
                transport = NotebookSyncStatusPreviewTransport(
                    runID: directory.lastPathComponent
                )
            case .preview where isPreviewInMemorySync:
                transport = NotebookSyncStatusPreviewTransport(
                    runID: directory.lastPathComponent, phaseDelay: .zero
                )
#endif
            default: return
            }
        }
        if let expectedScope, transport.scope != expectedScope {
            await (transport as? any HaltableSyncTransport)?.retire()
            throw SyncError.scopeChanged
        }
        if isResetPending {
            await (transport as? any HaltableSyncTransport)?.retire()
            return
        }
        notebookTransport = unavailableWhenRequested(transport)
        for event in await transport.recoveryEvents() {
            syncEventLog.record(event)
        }
        syncHalt = nil
        let generation = transportGeneration
        if automaticSync, let active = notebookTransport as? any ActiveSyncTransport {
            cloudActivityTask = Task { @MainActor [weak self] in
                for await activity in active.activity {
                    guard !Task.isCancelled, let self,
                          self.transportGeneration == generation else { return }
                    await self.receiveCloudActivity(activity, generation: generation)
                }
            }
        }
    }

    private(set) var searchScopeGeneration = 0

    func receiveCloudActivity(
        _ activity: SyncActivity, generation: UUID? = nil
    ) async {
        guard !isResetPending else { return }
        if let generation, generation != transportGeneration { return }
        switch activity {
        case .remoteChanges(let records, let deletions, let reason):
            syncEventLog.record("cloud \(reason.rawValue) changes delivered", counts: [
                "records": records, "deletions": deletions])
        case .uploadsAcknowledged(let count):
            syncEventLog.record("cloud background uploads acknowledged",
                                counts: ["records": count])
        case .accountChanged:
            searchScopeGeneration += 1
            lastSuccessfulSync = nil
            syncEventLog.record("cloud account changed")
        case .publicationPending:
            guard automaticSync, !isSyncUpdateRequired else { return }
            if isRefreshing {
                publicationRetryPending = true
                return
            }
            await schedulePublicationRetry(generation: transportGeneration)
            return
        case .failed(let message):
            syncEventLog.record("cloud automatic operation failed")
            syncSetupError = message
            let source = notebookTransport
            let halt = await (source as? any HaltableSyncTransport)?.haltStatus()
            let failure = await (source as? any ActiveSyncTransport)?.lastFailure()
            if let generation, generation != transportGeneration { return }
            syncHalt = halt
            if let failure = halt?.underlyingError ?? failure {
                recordUpdateRequirement(from: failure)
                recordSyncFailure(
                    failure,
                    // A failed activity does not schedule an app retry. Do
                    // not infer an engine retry from an arbitrary error code.
                    retryWillOccurAutomatically: false
                )
            }
            await updateRetryDeadline()
            // The engine owns retrying its scheduled failures. Echoing a
            // failed fetch into another exchange can loop permanently.
            return
        }
        // AsyncStream delivery never awaits the CK delegate. This serialized
        // exchange applies the durable inbox to editors.
        guard automaticSync, !isSyncUpdateRequired else { return }
        if isForeground {
            requestAutomaticRefresh(trigger: "cloud activity")
        } else {
            await refresh(trigger: "cloud activity")
        }
    }

    private func schedulePublicationRetry(generation: UUID) async {
        guard !isResetPending, automaticSync, !isSyncUpdateRequired,
              generation == transportGeneration else { return }
        let halt = await (notebookTransport as? any HaltableSyncTransport)?.haltStatus()
        guard !isResetPending, automaticSync, !isSyncUpdateRequired,
              generation == transportGeneration, halt == nil else { return }
        await updateRetryDeadline()
        guard !isResetPending, automaticSync, !isSyncUpdateRequired,
              generation == transportGeneration else { return }
        let failure = SyncError.unavailable(
            String(localized: "The server has not acknowledged all uploaded notes yet.")
        )
        // Coalesced hints share one deadline and one backoff step. A new hint
        // after the retry pass advances the bounded policy if work remains.
        if plannedRetryDate == nil {
            let now = syncClock.now()
            plannedRetryDate = retryPolicy.retryDate(
                for: failure, now: now, serverNotBefore: syncRetryNotBefore
            )
            plannedRetryUptime = syncClock.uptime()
            plannedRetryDelay = plannedRetryDate.map {
                max(0, $0.timeIntervalSince(now))
            }
        }
        await updateRetryDeadline()
        guard !isResetPending, automaticSync, !isSyncUpdateRequired,
              generation == transportGeneration else { return }
        recordSyncFailure(
            failure, retryWillOccurAutomatically: true
        )
        scheduleRefresh(trigger: "cloud publication retry", notBefore: syncRetryNotBefore)
    }

    private func unavailableWhenRequested(
        _ transport: any SyncTransport
    ) -> any SyncTransport {
        #if DEBUG
        if ProcessInfo.processInfo.environment["MEH_SYNC_SIMULATE_OFFLINE"] == "1" {
            return UnavailableDevelopmentTransport(scope: transport.scope)
        }
        #endif
        return transport
    }

    private func setRecoveryAction(for error: Error) {
        guard error as? NotebookReplicaError == .catalogNeedsRecovery else {
            return
        }
        recoveryAction = RecoveryAction(
            title: String(localized: "Recover Notebook Catalog"),
            details: String(localized: "Restore the previous saved catalog. The damaged current catalog will be kept for diagnosis."),
            kind: .catalog
        )
    }

    private var lastSuccessfulSyncURL: URL {
        directory.appending(path: "last-successful-sync.json")
    }

    private func loadLastSuccessfulSync(scope: String, notebookID: UUID) {
        do {
            let data = try Data(contentsOf: lastSuccessfulSyncURL)
            let stored = try JSONDecoder().decode(LastSuccessfulSync.self, from: data)
            guard stored.scope == scope, stored.notebookID == notebookID else {
                lastSuccessfulSync = nil
                syncEventLog.record("last sync timestamp ignored for different identity")
                return
            }
            lastSuccessfulSync = stored.date
        } catch CocoaError.fileReadNoSuchFile {
            lastSuccessfulSync = nil
        } catch {
            lastSuccessfulSync = nil
            syncEventLog.record("last sync timestamp could not be read")
        }
    }

    private func persistLastSuccessfulSync(
        _ date: Date, scope: String, notebookID: UUID
    ) {
        do {
            let data = try JSONEncoder().encode(
                LastSuccessfulSync(date: date, scope: scope, notebookID: notebookID)
            )
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true
            )
            try data.write(to: lastSuccessfulSyncURL, options: .atomic)
        } catch {
            // Sync has already succeeded; a UI timestamp must never fail it.
            syncEventLog.record("last sync timestamp could not be saved")
        }
    }

    private struct LastSuccessfulSync: Codable {
        let date: Date
        let scope: String
        let notebookID: UUID
    }

    // MARK: - Sync storage

    private func makeS3Transport() throws -> S3SyncTransport {
        guard let configuration = s3Configuration else {
            throw S3SyncTransportError.invalidConfiguration(String(localized: "Set up S3 storage in Settings."))
        }
        try configuration.validate()
        guard let credentials = try storageStore.credentials() else {
            throw S3SyncTransportError.missingCredentials
        }
        #if NOTEBOOK_PERFORMANCE_HOST
        throw Self.s3UnavailableInPerformanceHost
        #else
        return S3SyncTransport(
            configuration: configuration, credentials: credentials,
            stateDirectory: directory.appending(path: "S3")
        )
        #endif
    }

    #if NOTEBOOK_PERFORMANCE_HOST
    /// The performance host builds without the AWS SDK and never uses S3.
    private static let s3UnavailableInPerformanceHost =
        S3SyncTransportError.invalidConfiguration("S3 isn't part of the performance host.")
    #endif

    /// Checks S3 settings before they are used. Nothing in the notebook or
    /// its saved sync state changes.
    func checkS3Connection(
        _ configuration: S3SyncConfiguration, credentials: S3Credentials
    ) async throws -> S3ConnectionReport {
        try configuration.validate()
        #if NOTEBOOK_PERFORMANCE_HOST
        throw Self.s3UnavailableInPerformanceHost
        #else
        let transport = S3SyncTransport(
            configuration: configuration, credentials: credentials,
            stateDirectory: FileManager.default.temporaryDirectory
                .appending(path: "meh-s3-check-\(UUID().uuidString)"),
            session: Self.s3CheckSession,
            timeout: 15,
            // Each try may wait the full timeout for an unreachable server.
            maxAttempts: 2
        )
        return try await transport.checkConnection()
        #endif
    }

    /// The check is usually the first request to a server on the local
    /// network. iOS may refuse it while the Local Network prompt is still
    /// open, so the check waits for access instead of failing at once.
    private static let s3CheckSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = true
        configuration.timeoutIntervalForResource = 30
        return URLSession(configuration: configuration)
    }()

    enum StoredNotebook: Equatable {
        /// The storage is empty, or holds this device's notebook.
        case none, same
        /// This device has not synced yet and joins the stored notebook.
        case joins
        /// After switching, the user chooses to combine or use it.
        case different
    }

    /// How a notebook found in a storage relates to this device's notebook.
    func storedNotebook(_ notebookID: UUID?) -> StoredNotebook {
        guard let notebookID else { return .none }
        guard let replica, let local = replica.catalogSnapshot?.notebookID else { return .joins }
        if local == notebookID { return .same }
        // A choice made for another storage does not count here.
        if (try? replica.mayJoinAnotherNotebook(in: "")) == true { return .joins }
        return .different
    }

    /// S3 was set up before, so it can be chosen again without its form.
    var hasSavedS3Settings: Bool { s3Configuration != nil }

    func savedS3Credentials() -> S3Credentials? {
        try? storageStore.credentials()
    }

    func canRestoreFromThisDevice() async -> Bool {
        guard syncStorage == .iCloud, syncHalt?.reason == .unexpectedDeletion,
              let cloud = notebookTransport as? CloudKitSyncTransport,
              let replica else { return false }
        let coordinator = NotebookSyncCoordinator(replica: replica, transport: cloud)
        return await cloud.canRestorePurgedZone && (try? coordinator.hasDurableBinding()) == true
    }

    func restoreToCloud() async throws {
        guard !isChangingStorage, !isResetPending, let replica,
              try !replica.isJoiningAnotherNotebook else {
            throw NotebookStorageChangeError.choiceUnavailable
        }
        isChangingStorage = true
        defer { isChangingStorage = false }
        while isRefreshing || isLoading || startingRefreshes > 0 {
            try await Task.sleep(for: .milliseconds(100))
        }
        guard await canRestoreFromThisDevice(), let transport = notebookTransport else {
            throw NotebookStorageChangeError.choiceUnavailable
        }
        cancelSnapshotMaintenance()
        await snapshotMaintenanceTask?.value
        dropSavedRecordCheck()
        try await backupBeforeChange()
        guard !isResetPending else { throw CancellationError() }
        attachmentSync?.stop()
        try await NotebookSyncCoordinator(replica: replica, transport: transport).restorePurgedZone()
        await retireTransports()
        isChangingStorage = false
        await refresh(manual: true, trigger: "restore after iCloud deletion")
    }

    /// Switches storage while the app runs. Saved progress for each storage
    /// is kept, so switching back resumes where it left off; new S3 settings
    /// start that storage fresh. The first exchange uploads what is missing.
    /// A backup is made first.
    func changeSyncStorage(
        _ storage: NotebookSyncStorage,
        s3 configuration: S3SyncConfiguration? = nil,
        credentials: S3Credentials? = nil,
        goingBack: Bool = false
    ) async throws {
        guard canChooseSyncStorage || s3TransportFactory != nil, !isResetPending else { return }
        if storage.usesS3 {
            guard let configuration = configuration ?? s3Configuration else {
                throw S3SyncTransportError.invalidConfiguration(String(localized: "Set up S3 storage first."))
            }
            try configuration.validate()
            guard try credentials ?? storageStore.credentials() != nil else {
                throw S3SyncTransportError.missingCredentials
            }
        }
        guard !isChangingStorage else { return }
        if try replica?.isJoiningAnotherNotebook == true {
            throw NotebookStorageChangeError.joinInProgress
        }
        // No new exchange may start against the old transports from here on.
        isChangingStorage = true
        defer {
            isChangingStorage = false
            // Resumes the check, or the recovery after a failed one, for the
            // transport this leaves in place.
            scheduleSavedRecordCheck()
        }
        while isRefreshing || isLoading || startingRefreshes > 0 {
            try await Task.sleep(for: .milliseconds(100))
        }
        cancelSnapshotMaintenance()
        await snapshotMaintenanceTask?.value
        dropSavedRecordCheck()
        if replica != nil {
            try await backupBeforeChange()
        }
        let movesS3Folder = storage == .s3 && syncStorage == .s3
            && configuration.map { $0.scope != s3Configuration?.scope } == true
        if let configuration, configuration.scope != s3Configuration?.scope {
            // Before saving, so a failure leaves the old settings in place.
            try removeS3SyncState()
        }
        try removeStaleSyncState(for: storage)
        try replica?.withdrawOtherNotebookChoice()
        if let credentials { try storageStore.saveCredentials(credentials) }
        try storageStore.save(storage: storage, s3: configuration)
        if let configuration { s3Configuration = configuration }
        await retireTransports()
        let previous = syncStorage
        syncStorage = storage
        if goingBack || movesS3Folder {
            // Going back, nothing reached the storage left. A new S3 folder
            // has no earlier storage to return to.
            previousSyncStorage = nil
            recentStorageSwitch = nil
        } else if previous != storage {
            previousSyncStorage = previous
            recentStorageSwitch = (previous, storage)
        }
        storageStore.previousStorage = previousSyncStorage
        storageMismatch = nil
        isChangingStorage = false
        syncEventLog.record("sync storage changed: " + storage.rawValue)
        guard storage != .off else { return }
        startConnectivityMonitoring()
        startAccountAvailabilityMonitoring()
        await refresh(manual: true, trigger: "sync storage changed")
    }

    enum StorageMismatchChoice: Equatable {
        /// Add this device's notes to the stored notebook, in a folder.
        case combine
        /// Use the stored notebook instead of this device's one.
        case useStored
        /// Return to the storage used before the switch.
        case switchBack
    }

    /// The folder that holds this device's notes after combining.
    var combineFolderName: String {
        switch previousSyncStorage {
        case .iCloud: String(localized: "From iCloud")
        case .s3: String(localized: "From S3")
        case .off, nil: String(localized: "From This Device")
        }
    }

    /// Applies the user's choice for a storage that holds another notebook.
    /// Combining and using the stored notebook make a backup first.
    func resolveStorageMismatch(_ choice: StorageMismatchChoice) async throws {
        guard let mismatch = storageMismatch, let replica else {
            throw NotebookStorageChangeError.choiceUnavailable
        }
        if choice == .switchBack {
            try await changeSyncStorage(previousSyncStorage ?? .off, goingBack: true)
            return
        }
        try await backupBeforeChange()
        try await replica.chooseOtherNotebook(
            choice == .combine ? .combine(folderName: combineFolderName) : .replace,
            scope: mismatch.scope, notebookID: mismatch.notebookID
        )
        syncEventLog.record("storage notebook chosen: "
            + (choice == .combine ? "combine" : "use stored"))
        storageMismatch = nil
        syncFailure = nil
        syncSetupError = nil
        await refresh(manual: true, trigger: "storage notebook chosen")
    }

    func dismissStorageSwitchHint() {
        recentStorageSwitch = nil
    }

    /// A storage whose saved progress belongs to another notebook, for
    /// example after combining into a different storage, starts fresh. The
    /// next exchange then finds out which notebook it holds.
    private func removeStaleSyncState(for storage: NotebookSyncStorage) throws {
        guard storage != .off, let replica else { return }
        let scopeFamily = storage == .s3 ? "s3://" : ""
        do {
            _ = try NotebookSyncCoordinator.boundScope(for: replica, likeScope: scopeFamily)
        } catch SyncError.identityConflict {
            let names = storage == .s3
                ? ["notebook-sync-state-s3.json", "notebook-proposal-s3.json"]
                : ["notebook-sync-state.json", "notebook-proposal.json"]
            for name in names {
                let url = directory.appending(path: name)
                if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
            }
            syncEventLog.record("stale sync state removed: " + storage.rawValue)
        }
    }

    private func retireTransports() async {
        transportGeneration = UUID()
        // Before any suspension: a queued download mustn't reach the old
        // storage, and none may start against it meanwhile.
        isRetiringTransports = true
        defer { isRetiringTransports = false }
        attachmentSync?.stop()
        attachmentSync = nil
        attachmentSyncPreparation = nil
        cloudActivityTask?.cancel()
        cloudActivityTask = nil
        storagePollTask?.cancel()
        storagePollTask = nil
        scheduledRefresh?.cancel()
        scheduledRefresh = nil
        cancelSnapshotMaintenance()
        await snapshotMaintenanceTask?.value
        dropSavedRecordCheck()
        if let haltable = notebookTransport as? any HaltableSyncTransport {
            await haltable.retire()
        }
        notebookTransport = nil
        sync = nil
        attachmentSyncError = nil
        syncHalt = nil
        syncFailure = nil
        syncWaitStartedAt = nil
        syncSetupError = nil
        syncUpdateRequiredVersion = nil
        snapshotMaintenanceStatus = nil
        cloudCleanupError = nil
        publicationRetryPending = false
        lastSuccessfulSync = nil
        retryPolicy.reset()
        plannedRetryDate = nil
        plannedRetryUptime = nil
        plannedRetryDelay = nil
        syncRetryNotBefore = nil
    }

    /// Other S3 settings may point at a different notebook, so their sync
    /// starts from scratch. iCloud's saved progress is never touched.
    private func removeS3SyncState() throws {
        let manager = FileManager.default
        for name in ["notebook-sync-state-s3.json", "notebook-proposal-s3.json", "S3"] {
            let url = directory.appending(path: name)
            if manager.fileExists(atPath: url.path) { try manager.removeItem(at: url) }
        }
    }

    private func armStoragePoll() {
        storagePollTask?.cancel()
        storagePollTask = nil
        // While the user decides about another notebook, every pass would
        // read the whole storage again to count its notes.
        guard syncStorage.usesS3, automaticSync, isForeground, !isResetPending,
              !isSyncUpdateRequired, storageMismatch == nil else { return }
        let deadline = syncTime + storagePollInterval
        let sleepUntil = syncClock.sleepUntil
        storagePollTask = Task { @MainActor [weak self] in
            do { try await sleepUntil(deadline) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.storagePollTask = nil
            self.requestAutomaticRefresh(trigger: "S3 change check")
        }
    }

    // MARK: Files

    /// The coordinator for the current storage, made again when the
    /// storage changes. Nil without sync, before the notebook is bound,
    /// or while sync is halted, such as after an account change.
    private func currentAttachmentSync() async throws -> NotebookAttachmentSync? {
        let generation = transportGeneration
        if attachmentSyncGeneration != generation || syncHalt != nil {
            attachmentSync?.stop()
            attachmentSync = nil
            attachmentSyncPreparation = nil
        }
        if let attachmentSync { return attachmentSync }
        guard !isResetPending, !isRetiringTransports, !isSyncUpdateRequired,
              syncHalt == nil, let replica,
              let transport = notebookTransport as? any NotebookAttachmentSyncTransport,
              try sync?.hasDurableBinding() == true
        else { return nil }
        // One coordinator per storage, even for callers that ask at once.
        let preparation = attachmentSyncPreparation ?? Task { @MainActor in
            try NotebookAttachmentSync(
                replica: replica, transport: try await transport.attachmentTransport(),
                scope: transport.scope)
        }
        attachmentSyncPreparation = preparation
        let coordinator: NotebookAttachmentSync
        do {
            coordinator = try await preparation.value
        } catch {
            // The next pass tries again instead of reusing the failure.
            if attachmentSyncPreparation == preparation { attachmentSyncPreparation = nil }
            throw error
        }
        guard generation == transportGeneration, syncHalt == nil,
              !isResetPending, !isRetiringTransports else {
            coordinator.stop()
            return nil
        }
        if attachmentSync == nil {
            // Always looks at every file again on the next exchange.
            coordinator.onQueueStoppedEarly = { [weak self] in self?.alwaysQueuedHeads = nil }
            attachmentSync = coordinator
            attachmentSyncGeneration = generation
        }
        return attachmentSync
    }

    /// Runs beside note sync: a large upload never holds up the next
    /// exchange. Passes coalesce in the coordinator.
    private func synchronizeAttachments() {
        guard let replica, !replica.attachmentDescriptors.isEmpty
            || !replica.deletedAttachmentIDs.isEmpty else { return }
        Task { @MainActor in
            let files: NotebookAttachmentSync?
            do {
                files = try await currentAttachmentSync()
                attachmentSyncError = nil
            } catch {
                attachmentSyncError = error.localizedDescription
                return
            }
            guard let files else { return }
            queueFilesAhead(files)
            // Bytes go only once every device can learn of the deletion.
            await files.synchronize(deletes: sync?.isCatalogAcknowledged() == true)
        }
    }

    private static let fileDownloadsKey = "meh.md.fileDownloads"

    private static var savedFileDownloads: NotebookFileDownloads {
        UserDefaults.standard.string(forKey: fileDownloadsKey)
            .flatMap(NotebookFileDownloads.init(rawValue:)) ?? .withNote
    }

    func setFileDownloads(_ value: NotebookFileDownloads) {
        fileDownloads = value
        UserDefaults.standard.set(value.rawValue, forKey: Self.fileDownloadsKey)
        attachmentSync?.cancelQueuedDownloads(current: value == .whenOpened)
        alwaysQueuedHeads = nil
        downloadFilesAhead()
    }

    /// Whether files that weren't opened download now. Low Data Mode holds
    /// them back, and so does not knowing the network yet; a tap still
    /// downloads.
    var downloadsFilesAhead: Bool {
        fileDownloads != .whenOpened && network.isKnown && !network.isConstrained
    }

    /// The files a scene's open note embeds. They come down with the note
    /// unless the setting or Low Data Mode says to wait. With `adding`,
    /// they join those already shown, as when an embed is typed.
    func showFiles(_ ids: Set<UUID>, inScene sceneID: UUID, adding: Bool = false) {
        let previous = shownFiles[sceneID] ?? []
        let current = adding ? previous.union(ids) : ids
        guard current != previous else { return }
        shownFiles[sceneID] = current.isEmpty ? nil : current
        let added = current.subtracting(previous)
        guard !added.isEmpty, downloadsFilesAhead else { return }
        Task { @MainActor in
            guard let files = try? await currentAttachmentSync(),
                  downloadsFilesAhead, let replica else { return }
            let descriptors = replica.attachmentDescriptors.filter { added.contains($0.id) }
            files.queueDownloads(descriptors, first: true)
        }
    }

    /// A tap on a large file that isn't here, in Low Data Mode.
    func asksBeforeDownloading(_ id: UUID) -> Bool {
        guard network.isConstrained, let replica, !replica.isAttachmentStored(id),
              let descriptor = replica.attachmentDescriptor(for: id) else { return false }
        var threshold: Int64 = 10_000_000
        #if DEBUG
        // Fixtures hold small files only.
        if let bytes = ProcessInfo.processInfo.environment["MEH_DOWNLOAD_ASK_BYTES"]
            .flatMap(Int64.init) { threshold = bytes }
        #endif
        return descriptor.content.byteCount >= threshold
    }

    private func networkChanged() {
        alwaysQueuedHeads = nil
        if network.isConstrained {
            attachmentSync?.cancelQueuedDownloads(current: true)
        } else {
            downloadFilesAhead()
        }
    }

    private func downloadFilesAhead() {
        guard downloadsFilesAhead, replica != nil else { return }
        Task { @MainActor in
            guard let files = try? await currentAttachmentSync() else { return }
            queueFilesAhead(files)
        }
    }

    /// Shown files first, then, for Always, every other file. Always looks
    /// at every file only when the catalog changed since it last did, or a
    /// failure that may pass cut the last attempt short.
    private func queueFilesAhead(_ files: NotebookAttachmentSync) {
        guard downloadsFilesAhead, let replica else { return }
        let shown = shownFiles.values.reduce(into: Set<UUID>()) { $0.formUnion($1) }
        let heads = replica.searchRevision.catalogHeads
        let queuesAll = fileDownloads == .always && alwaysQueuedHeads != heads
        guard !shown.isEmpty || queuesAll else { return }
        let descriptors = replica.attachmentDescriptors
        files.queueDownloads(descriptors.filter { shown.contains($0.id) }, first: true)
        if queuesAll {
            files.queueDownloads(descriptors)
            alwaysQueuedHeads = heads
        }
    }

    /// How many of the notebook's files are on this device, for Always.
    /// Reading every file's size happens away from the main thread.
    func fileDownloadProgress() async -> NotebookFileDownloadProgress? {
        guard let replica else { return nil }
        return await Self.progress(of: replica.attachmentDescriptors, in: replica.attachments)
    }

    @concurrent nonisolated private static func progress(
        of descriptors: [NotebookAttachmentDescriptor], in store: NotebookAttachmentStore
    ) async -> NotebookFileDownloadProgress {
        var progress = NotebookFileDownloadProgress()
        for descriptor in descriptors {
            progress.count += 1
            progress.byteCount += descriptor.content.byteCount
            if store.contains(descriptor) {
                progress.storedCount += 1
            } else {
                progress.missingByteCount += descriptor.content.byteCount
            }
        }
        return progress
    }

    /// Makes a file available on this device, downloading it if needed.
    func downloadAttachment(_ id: UUID, repairing: Bool = false) async throws {
        guard let replica else { throw NotebookReplicaError.notJoined }
        if !repairing && replica.isAttachmentStored(id) { return }
        guard let files = try await currentAttachmentSync() else {
            throw SyncError.unavailable(String(localized:
                "This file isn’t on this device yet. It downloads once sync is connected."))
        }
        try await files.download(id, repairing: repairing)
    }

    private func publishCopies() async {
        guard !isResetPending, !isPreview, replica != nil else { return }
        guard !isPublishingCopies else {
            needsAnotherCopyPublication = true
            return
        }
        isPublishingCopies = true
        defer { isPublishingCopies = false }
        repeat {
            needsAnotherCopyPublication = false
            await publishCopiesOnce()
        } while needsAnotherCopyPublication
    }

    private func publishCopiesOnce() async {
        guard let replica else { return }
        do {
            let output = documentsDirectory.appending(path: "Notebook Copies")
            let publisher = self.publisher ?? NotebookMarkdownPublisher(directory: output)
            self.publisher = publisher
            try await replica.prepareMarkdownCopiesForFirstSync(publisher)
            guard let catalog = replica.catalogSnapshot else { return }
            let placements = replica.placements
            let notes = try await replica.persistedNoteSnapshots()
            try await publisher.publish(
                catalog: catalog,
                placements: placements,
                notes: notes
            )
            copiesURL = output.appending(path: "Markdown")
            copyError = nil
        } catch SyncError.localSaveRequired {
            // A note is still saving. The next publication after sync
            // includes it, and there's nothing the user could do meanwhile.
        } catch { copyError = error.localizedDescription }
    }
}

enum NotebookStorageChangeError: Error, LocalizedError {
    case backupFailed(String)
    case joinInProgress
    case choiceUnavailable

    var errorDescription: String? {
        switch self {
        case .backupFailed(let reason):
            String(localized: "Your notes couldn’t be backed up first, so nothing was changed. \(reason)")
        case .joinInProgress:
            String(localized: "This device is still combining notebooks. Let it finish syncing, then try again.")
        case .choiceUnavailable:
            String(localized: "Sync has changed in the meantime. Check Settings › Sync and try again.")
        }
    }
}

#if NOTEBOOK_CLOUD_UI_LAB
/// Present only in the dedicated interactive lab binary. A missing UUID
/// disables sync rather than selecting the ordinary notebook or cloud zone.
struct NotebookCloudUITestScope {
    let runID: UUID

    init?(runID: String?) {
        guard let runID, let id = UUID(uuidString: runID) else { return nil }
        self.runID = id
    }

    init?(bundle: Bundle) {
        self.init(runID: bundle.object(forInfoDictionaryKey: "MehCloudLabRunID") as? String)
    }

    var directoryComponent: String { "CloudKitUITests/" + runID.uuidString.lowercased() }
}
#endif

struct NotebookUnavailableError: LocalizedError {
    let reason: String?

    var errorDescription: String? {
        reason ?? String(localized: "meh.md couldn’t open your notes.")
    }
}
