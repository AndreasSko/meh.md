import Foundation
import Observation

/// What to do when a storage holds a different notebook than this device.
public enum NotebookOtherNotebookChoice: Equatable, Sendable {
    /// Add this device's notes to the other notebook, in a new folder.
    case combine(folderName: String)
    /// Use the other notebook instead of this device's one.
    case replace
}

public enum NotebookReplicaError: Error, Equatable, LocalizedError {
    case notJoined, busy, catalogNeedsRecovery, catalogUnavailable
    case noteUnavailable(UUID)
    case permanentlyDeleted(UUID)
    case pinLimitReached
    case resetPending

    public var errorDescription: String? {
        switch self {
        case .notJoined:
            String(localized: "This notebook is not ready yet.")
        case .busy:
            String(localized: "The notebook is updating. Try again in a moment.")
        case .catalogNeedsRecovery:
            String(localized: "The notebook catalog needs recovery.")
        case .catalogUnavailable:
            String(localized: "The notebook catalog is unavailable.")
        case .noteUnavailable:
            String(localized: "This note is unavailable.")
        case .permanentlyDeleted:
            String(localized: "This note was permanently deleted.")
        case .pinLimitReached:
            String(localized: "Unpin a note before pinning another.")
        case .resetPending:
            String(localized: "Restart meh.md to finish resetting local storage.")
        }
    }
}

public struct NotebookRecentNote: Equatable, Sendable, Identifiable {
    public let id: UUID
    public let isPinned: Bool
}

public struct NotebookNotePreview: Equatable, Sendable {
    public let text: String
    public let modifiedAt: Date?
}

public enum NotebookDeletionError: Error, Equatable, LocalizedError {
    case invalidSelection
    case notebookIdentityMismatch
    case itemNoLongerInTrash(UUID)

    public var errorDescription: String? {
        switch self {
        case .invalidSelection:
            String(localized: "The permanent deletion selection is invalid.")
        case .notebookIdentityMismatch:
            String(localized: "The deletion selection belongs to another notebook.")
        case .itemNoLongerInTrash:
            String(localized: "An item in the selection is no longer in Trash. Review the selection again.")
        }
    }
}

/// The exact identities shown to the user before permanent deletion. A later
/// child is never added implicitly when this snapshot is executed.
public struct NotebookDeletionSelection: Equatable, Sendable {
    public let notebookID: UUID
    public let ids: Set<UUID>
    public let items: [NotebookItem]
    public let rootID: UUID?

    public var count: Int { ids.count }

    fileprivate init(
        notebookID: UUID,
        ids: Set<UUID>,
        items: [NotebookItem],
        rootID: UUID?
    ) {
        self.notebookID = notebookID
        self.ids = ids
        self.items = items
        self.rootID = rootID
    }
}

/// Owns one local notebook. Only opened notes retain editor sessions; remote
/// updates to unopened notes are merged directly through their file stores.
@MainActor
@Observable
public final class NotebookReplica {
    private struct AcceptedCatalog {
        let record: SyncRecord
        let installed: NotebookCatalogSnapshot
        let deletedIDs: Set<UUID>
    }

    public let directory: URL
    /// The bytes of the notebook's files. See `NotebookAttachmentStore`.
    public let attachments: NotebookAttachmentStore
    public private(set) var catalogSnapshot: NotebookCatalogSnapshot?
    public private(set) var placements: [NotebookPlacement] = []
    /// The active destination for global New Note actions. `nil` means Root.
    public private(set) var defaultNewNoteParentID: UUID?
    public private(set) var templateSources: [NotebookTemplateSource] = []
    public private(set) var templates: [NotebookTemplate] = []
    private var storedTemplateSettings: [UUID: NotebookTemplateSettings] = [:]
    public private(set) var snippetSources: [NotebookSnippetSource] = []
    public private(set) var snippets: [NotebookSnippet] = []
    @ObservationIgnored private var storedSnippetSourceIDs: Set<UUID> = []
    /// One rule may inherit legacy selections without overwriting them.
    private var retiredCalculatorNotes: Set<UUID> = []
    public private(set) var inheritedCalculatorNotes: Set<UUID> = []
    public private(set) var timeCalculatorNoteIDs: Set<UUID> = []
    /// Text rules in list order, a Labs experiment.
    public private(set) var textRules: [NotebookTextRule] = []
    /// For each rule, the notes it was turned on or off in. Other notes
    /// follow the rule's `appliesToAllNotes`.
    public private(set) var textRuleNotes: [UUID: [UUID: Bool]] = [:]
    public private(set) var recentNotes: [NotebookRecentNote] = []
    /// All eligible recent notes, with pins first and no ordinary-note cap.
    public private(set) var allRecentNotes: [NotebookRecentNote] = []
    public private(set) var pinnedRecentCount = 0
    public private(set) var hiddenRecentNoteIDs: Set<UUID> = []
    public private(set) var hasPendingImport: Bool
    public private(set) var localEditsSuspended = false
    public private(set) var deletionCleanupErrorMessage: String?
    private var searchBodyGeneration: UInt64 = 0
    @ObservationIgnored private var catalog: NotebookCatalogDocument?
    @ObservationIgnored private var linkLocationHistory: [UUID: [NotebookLinkLocation]] = [:]
    /// The last round of link upkeep that changed notes or finished a
    /// request. `linkUpdate(for:)` has the result of each request.
    public private(set) var linkUpdate: NotebookLinkUpdate?
    /// Names a move or rename made while it's set, so its caller can find
    /// the links it updated with `linkUpdate(for:)`.
    @TaskLocal public static var linkUpdateRequest: UUID?
    @ObservationIgnored private let linkUpdateStorage: NotebookLinkUpdateStorage
    @ObservationIgnored private var linkJournal: NotebookLinkUpdateJournal?
    @ObservationIgnored private var linkUpdateQueue: Set<UUID> = []
    /// The latest request that moved each note; a rewritten link counts
    /// for the request that moved its target, or else its source.
    @ObservationIgnored private var linkMoveRequests: [UUID: UUID] = [:]
    @ObservationIgnored private var linkUpdateRun: Task<Void, Never>?
    /// Local moves recorded in the journal, and how many of them the
    /// catalog has installed. A check marks a note done only if it ran
    /// against a catalog with every recorded move, and no move came since.
    @ObservationIgnored private var linkMovesRecorded = 0
    @ObservationIgnored private var linkMovesInstalled = 0
    @ObservationIgnored private var linkRetries = 0
    /// Notes that failed and wait for another try, across rounds.
    @ObservationIgnored private var linkRetrying: Set<UUID> = []
    /// What the running round changed so far, per request.
    @ObservationIgnored private var linkUpdateResults: [UUID: (links: Int, notes: Set<UUID>)] = [:]
    @ObservationIgnored private var linkUpdateChanged = false
    /// Links rewritten in an open note that isn't saved yet, with the
    /// request each counts for, so they still count once a later try
    /// saves it.
    @ObservationIgnored private var linkUnsavedRequests: [UUID: [UUID?]] = [:]
    @ObservationIgnored private var finishedLinkUpdates: [NotebookLinkUpdate] = []
    /// Built on first use after each catalog change.
    @ObservationIgnored private var linkLookup:
        (notes: [UUID: NotebookLinkNote], lookup: NotebookLinkResolver.Lookup)?
    @ObservationIgnored private var latestRecentActivityID: UUID?
    @ObservationIgnored private let storage: NotebookCatalogStorage
    @ObservationIgnored private let importStorage: NotebookImportStorage
    @ObservationIgnored private let deletionStorage: NotebookDeletionStorage
    @ObservationIgnored private let offlineJoinStorage: NotebookOfflineJoinStorage
    @ObservationIgnored private var offlineJoinNeedsRestart = false
    @ObservationIgnored private let historyChecker = NotebookHistoryChecker()
    @ObservationIgnored private var acceptedCatalog: AcceptedCatalog?
    @ObservationIgnored private var recordReadCache:
        [UUID: NoteFileStorage.ValidatedSnapshot] = [:]
    /// Each note's file URLs, and its storage while something holds it. A
    /// held storage is shared, so an open note's saves and the sync scans
    /// use the one that knows what it wrote. Storages aren't kept beyond
    /// that: each holds the last bytes it wrote.
    @ObservationIgnored private var noteFiles: [UUID: NoteFiles] = [:]
    @ObservationIgnored private var sessions: [UUID: NoteSession] = [:] {
        didSet { sessionsGeneration &+= 1 }
    }
    /// Changes when a session opens or closes. `searchRevision` reads it, so
    /// its observers also track the editors of sessions opened later.
    private var sessionsGeneration: UInt64 = 0
    @ObservationIgnored private var sessionLoads: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var rememberedDeletions: Set<UUID> = []
    /// Notes whose files the last scan for sync could not read.
    @ObservationIgnored private(set) var unreadableNoteIDs: Set<UUID> = []
    @ObservationIgnored private var loaded = false
    @ObservationIgnored private var writingCatalog = false
    @ObservationIgnored private var writeWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored var importFaultInjector: ((NotebookImportStage) throws -> Void)?
    @ObservationIgnored var deletionFaultInjector: ((NotebookDeletionStage) throws -> Void)?
    @ObservationIgnored var linkLocationFaultInjector: ((NotebookLinkLocationStage) throws -> Void)?
    @ObservationIgnored var catalogWriteSuspension: (@MainActor () async throws -> Void)?
    @ObservationIgnored var offlineJoinFaultInjector:
        (@Sendable (NotebookOfflineJoinStage) throws -> Void)?

    /// A cheap invalidation token for derived search state. Reading it also
    /// observes live editor revisions, so unsaved local typing invalidates a
    /// cached corpus without requiring a second copy of note text.
    public var searchRevision: NotebookSearchRevision {
        _ = sessionsGeneration
        return NotebookSearchRevision(
            notebookID: catalogSnapshot?.notebookID,
            catalogHeads: catalogSnapshot?.heads ?? [],
            bodyGeneration: searchBodyGeneration,
            openNotes: sessions.compactMap { id, session in
                session.editorRevision.map {
                    NotebookSearchRevision.OpenNote(id: id, revision: $0)
                }
            }.sorted { $0.id.uuidString < $1.id.uuidString }
        )
    }

    /// Current active note paths for link authoring and navigation. This is
    /// derived from catalog placements and never reads note bodies.
    public var linkNotes: [NotebookLinkNote] {
        linkTargets.filter { !$0.isFile }
    }

    /// Active notes and files: everything a link can reach.
    public var linkTargets: [NotebookLinkNote] {
        Self.linkTargets(in: placements, history: linkLocationHistory)
    }

    private static func linkTargets(
        in placements: [NotebookPlacement],
        history: [UUID: [NotebookLinkLocation]] = [:]
    ) -> [NotebookLinkNote] {
        let active = placements.filter {
            $0.item.kind != .folder && !$0.isInTrash
                && !$0.item.isPermanentlyDeleted
        }
        let byID = Dictionary(uniqueKeysWithValues: placements.map { ($0.item.id, $0) })
        return active.map { placement in
            let rootID = placement.item.importRootID
            let rootPath = rootID.flatMap { byID[$0] }.flatMap { root in
                root.item.kind == .folder
                    ? Self.linkFullPath(for: root, in: byID)
                    : nil
            }
            return NotebookLinkNote(
                id: placement.item.id,
                name: placement.displayName,
                path: Self.linkPath(for: placement, in: byID),
                rootID: rootID,
                rootPath: rootPath,
                formerLocations: history[placement.item.id] ?? [],
                isFile: placement.item.kind == .attachment)
        }
    }

    public init(directory: URL) {
        self.directory = directory
        attachments = NotebookAttachmentStore(directory: directory.appending(path: "attachments"))
        storage = NotebookCatalogStorage(directory: directory)
        importStorage = NotebookImportStorage(directory: directory)
        deletionStorage = NotebookDeletionStorage(directory: directory)
        offlineJoinStorage = NotebookOfflineJoinStorage(directory: directory)
        linkUpdateStorage = NotebookLinkUpdateStorage(directory: directory)
        hasPendingImport = importStorage.hasPendingImport
    }

    public func suspendLocalEditsForPendingReset() {
        guard !localEditsSuspended else { return }
        localEditsSuspended = true
        for session in sessions.values {
            session.suspendEditingForPendingReset()
        }
    }

    public func load() async throws {
        guard !loaded else { return }
        guard !writingCatalog else { throw NotebookReplicaError.busy }
        writingCatalog = true
        defer {
            writingCatalog = false
            let waiters = writeWaiters
            writeWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
        // Before the catalog is visible, so no download writes into the
        // staging folder this removes.
        await removeAttachmentLeftovers()
        // A journalled first connection must finish before exposing the
        // catalog or loading its identity-bound deletion/import metadata.
        if let transition = try offlineJoinStorage.load()?.transition {
            try await finishOfflineJoin(transition)
        }
        switch await storage.load() {
        case .firstLaunch:
            guard !deletionStorage.hasLedger else {
                throw NotebookReplicaError.catalogUnavailable
            }
        case .current(let snapshot):
            let document = try await Self.prepareCatalog(snapshot: snapshot)
            guard !localEditsSuspended else { throw NotebookReplicaError.resetPending }
            rememberedDeletions = try deletionStorage.load(
                notebookID: document.notebookID
            )
            try install(snapshot, using: document)
            let observed = Set(try document.items()
                .filter(\.isPermanentlyDeleted).map(\.id))
            rememberedDeletions = try deletionStorage.record(
                observed,
                notebookID: document.notebookID
            )
            let represented = Set(try document.items().map(\.id))
            if !rememberedDeletions.intersection(represented)
                .subtracting(observed).isEmpty
            {
                try await persistCatalog(document.fork())
            }
        case .recoveryRequired: throw NotebookReplicaError.catalogNeedsRecovery
        case .blocked: throw NotebookReplicaError.catalogUnavailable
        }
        guard !localEditsSuspended else { throw NotebookReplicaError.resetPending }
        hasPendingImport = importStorage.hasPendingImport
        loaded = true
        tryBestEffortDeletionCleanup()
        if let pending = linkJournal?.pending, !pending.isEmpty {
            checkLinks(in: pending)
        }
    }

    /// Half-done copies and the clones made for Quick Look and uploads.
    /// Stored files stay; see `NotebookAttachmentStore.removeStaging`.
    private func removeAttachmentLeftovers() async {
        let store = attachments
        let leftovers = [attachmentPreviewDirectory, attachmentTransferDirectory]
        await Self.runBlocking {
            store.removeStaging()
            for folder in leftovers { try? FileManager.default.removeItem(at: folder) }
        }
    }

    @concurrent nonisolated static func runBlocking<T: Sendable>(
        _ work: @Sendable () throws -> T
    ) async rethrows -> T {
        try work()
    }

    // MARK: Attachments

    /// Copies of files named for display, which Quick Look and sharing
    /// need. Cleared at launch.
    var attachmentPreviewDirectory: URL { directory.appending(path: "attachment-previews") }
    /// Clones of files being uploaded. Cleared at launch.
    var attachmentTransferDirectory: URL { directory.appending(path: "attachment-transfers") }

    public func attachmentDescriptor(for id: UUID) -> NotebookAttachmentDescriptor? {
        guard let placement = placements.first(where: { $0.item.id == id }),
              let content = placement.item.attachment else { return nil }
        return NotebookAttachmentDescriptor(id: id, content: content)
    }

    /// Every attachment not permanently deleted, including those in Trash.
    public var attachmentDescriptors: [NotebookAttachmentDescriptor] {
        placements.compactMap { placement in
            placement.item.attachment.map {
                NotebookAttachmentDescriptor(id: placement.item.id, content: $0)
            }
        }
    }

    /// Attachments marked permanently deleted, whose bytes may still be
    /// in the sync storage.
    public var deletedAttachmentIDs: Set<UUID> {
        Set(((try? catalog?.items()) ?? []).filter {
            $0.kind == .attachment && $0.isPermanentlyDeleted
        }.map(\.id))
    }

    public func isAttachmentStored(_ id: UUID) -> Bool {
        attachmentDescriptor(for: id).map(attachments.contains) ?? false
    }

    /// Stores a downloaded file after checking it holds the expected bytes.
    /// A file whose item went away meanwhile is removed again.
    public func acceptAttachment(
        at url: URL, descriptor: NotebookAttachmentDescriptor
    ) async throws {
        try await acceptAttachment(at: url, descriptor: descriptor, afterCopy: nil)
    }

    /// `afterCopy` lets tests delete the item while the bytes are copied.
    func acceptAttachment(
        at url: URL, descriptor: NotebookAttachmentDescriptor,
        afterCopy: (@MainActor () async throws -> Void)?
    ) async throws {
        guard !localEditsSuspended else { throw localEditSuspensionError }
        guard attachmentDescriptor(for: descriptor.id) == descriptor else {
            throw NotebookReplicaError.noteUnavailable(descriptor.id)
        }
        let store = attachments
        do {
            try await Self.runBlocking {
                try store.storeDownload(url, for: descriptor)
            }
            try await afterCopy?()
        } catch {
            // The final rename can race deletion cleanup and succeed even
            // when syncing the directory then fails.
            if rememberedDeletions.contains(descriptor.id) {
                try? store.remove(descriptor.id)
            }
            throw error
        }
        if attachmentDescriptor(for: descriptor.id) != descriptor {
            try? store.remove(descriptor.id)
            throw NotebookReplicaError.noteUnavailable(descriptor.id)
        }
    }

    /// A copy named like the item, as Quick Look and Share need. It is a
    /// clone, so it takes no extra space, and made anew each time, so
    /// markup saved in Quick Look never stands in for the file.
    public func attachmentPreviewURL(for id: UUID) async throws -> URL {
        guard let descriptor = attachmentDescriptor(for: id),
              let placement = placements.first(where: { $0.item.id == id })
        else { throw NotebookReplicaError.noteUnavailable(id) }
        let folder = attachmentPreviewDirectory.appending(path: id.uuidString)
        let url = folder.appending(path: placement.displayName)
        let store = attachments
        try await Self.runBlocking {
            try? FileManager.default.removeItem(at: folder)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try store.clone(descriptor, to: url)
        }
        return url
    }

    /// Decode a fresh, immutable snapshot off the main actor. The `sending`
    /// result transfers exclusive ownership back for main-actor projection.
    @concurrent nonisolated private static func prepareCatalog(
        snapshot: NotebookCatalogSnapshot
    ) async throws -> sending NotebookCatalogDocument {
        try NotebookCatalogDocument(snapshot: snapshot)
    }

    /// Validates off the main actor: a record the validation cache doesn't
    /// hold is read in full.
    @concurrent nonisolated private static func validate(_ record: SyncRecord) async throws {
        try record.validate()
    }

    /// Validates an incoming catalog record off the main actor. The caller
    /// owns the catalog validation read.
    @concurrent nonisolated private static func prepareCatalog(
        record: SyncRecord
    ) async throws -> sending NotebookCatalogDocument {
        try record.validatedCatalog()
    }

    /// Items marked permanently deleted in exactly `snapshot`. Uses the
    /// installed catalog only when it holds that version: a deletion made
    /// since then must not be included.
    func permanentlyDeletedIDs(in snapshot: NotebookCatalogSnapshot) async throws -> Set<UUID> {
        if let catalog, catalog.notebookID == snapshot.notebookID,
            catalog.heads == snapshot.heads
        {
            return Set(try catalog.items().filter(\.isPermanentlyDeleted).map(\.id))
        }
        return Set(try await Self.prepareCatalog(snapshot: snapshot).items()
            .filter(\.isPermanentlyDeleted).map(\.id))
    }

    public var deletedIDs: Set<UUID> {
        get throws {
            guard let catalog else { return rememberedDeletions }
            return rememberedDeletions.union(try catalog.itemKindsAndDeletions().deleted)
        }
    }

    /// Local-only initialization is explicit. Network joining must use a
    /// durable proposal and the canonical seed instead of this method.
    public func createLocalNotebook() async throws {
        try await load()
        guard catalog == nil else { return }
        try await saveCatalog(NotebookCatalogDocument())
    }

    /// Open immediately, with a durable receipt proving that this catalog
    /// has never belonged to another cloud notebook or account.
    public func createNotebookForSync() async throws {
        try await load()
        try await withCatalogWrite {
            guard self.catalog == nil else { return }
            for name in NotebookSyncState.fileNames {
                let stateURL = self.directory.appending(path: name)
                guard FileManager.default.fileExists(atPath: stateURL.path) else { continue }
                let state = try JSONDecoder().decode(NotebookSyncState.self,
                                                     from: Data(contentsOf: stateURL))
                guard state.version == 2, state.notebookID == nil else {
                    throw NotebookReplicaError.catalogUnavailable
                }
            }
            let receipt: NotebookOfflineJoinReceipt
            if let retained = try self.offlineJoinStorage.load() {
                guard retained.transition == nil else {
                    throw NotebookOfflineJoinError.needsRestart
                }
                receipt = retained
            } else {
                receipt = NotebookOfflineJoinReceipt(
                    initial: SyncRecord(catalog: try NotebookCatalogDocument().snapshot()))
                // Save the same identity before creating the catalog, so an
                // interrupted first local save never creates a second root.
                try self.offlineJoinStorage.save(receipt)
            }
            guard let initial = receipt.initial.catalogSnapshot else {
                throw NotebookOfflineJoinError.invalidReceipt
            }
            try await self.persistCatalog(NotebookCatalogDocument(snapshot: initial))
        }
    }

    /// Fresh notebooks start with the shared welcome note. Call it once,
    /// right after creating the notebook and before any other edit.
    public func addWelcomeNote(_ note: NotebookWelcomeNote = .english) async throws {
        _ = try await addWelcomeNote(note, unlessSeen: false)
    }

    /// Development builds add the welcome note to notebooks created before
    /// it existed. A deleted welcome note stays deleted.
    public func addMissingWelcomeNote(_ note: NotebookWelcomeNote = .english) async throws -> Bool {
        try await addWelcomeNote(note, unlessSeen: true)
    }

    private func addWelcomeNote(_ note: NotebookWelcomeNote, unlessSeen: Bool) async throws -> Bool {
        try await withCatalogWrite {
            guard let catalog = self.catalog else { throw NotebookReplicaError.notJoined }
            if unlessSeen {
                let ids = Set(NotebookWelcomeNote.versions.map(\.id))
                guard self.rememberedDeletions.isDisjoint(with: ids),
                      try !catalog.items().contains(where: { ids.contains($0.id) }) else { return false }
            }
            let next = try catalog.fork()
            try next.add(id: note.id, kind: .note,
                         name: note.name)
            try await self.noteStorage(note.id)
                .save(note.snapshot())
            try await self.persistCatalog(next)
            return true
        }
    }

    private func isUntouchedWelcomeNote(_ note: NotebookWelcomeNote) async throws -> Bool {
        if let session = sessions[note.id] { try await session.flush() }
        guard case .current(let snapshot) = await noteStorage(note.id)
            .load(reusing: nil).result else { return false }
        return snapshot.heads == note.heads
    }

    /// Whether this catalog may take on another notebook's identity in the
    /// given storage: on its first sync, or after the user chose to combine
    /// or replace it there. Otherwise it only merges with its own notebook.
    public func mayJoinAnotherNotebook(
        in scope: String? = nil, notebookID: UUID? = nil
    ) throws -> Bool {
        guard let receipt = try offlineJoinStorage.load() else { return false }
        guard let choice = receipt.choice else { return true }
        guard scope == nil || choice.scope == scope else { return false }
        // The user chose about the notebook they were shown, not one that
        // replaced it in the storage since.
        guard let chosen = choice.notebookID, let notebookID else { return true }
        return chosen == notebookID
    }

    /// A join with another notebook started and must finish before the
    /// device can change storage.
    public var isJoiningAnotherNotebook: Bool {
        get throws { try offlineJoinStorage.load()?.transition != nil }
    }

    /// Records the user's choice for a storage that holds a different
    /// notebook. The next exchange with that storage applies it; nothing
    /// changes before then. A choice for another storage is replaced.
    public func chooseOtherNotebook(
        _ kind: NotebookOtherNotebookChoice, scope: String, notebookID: UUID? = nil
    ) async throws {
        try await withCatalogWrite {
            guard let local = self.catalog else { throw NotebookReplicaError.notJoined }
            if let retained = try self.offlineJoinStorage.load() {
                guard retained.transition == nil else {
                    throw NotebookOfflineJoinError.needsRestart
                }
                if retained.choice == nil {
                    // An unsynced notebook joins automatically anyway.
                    return
                }
            }
            let choice: NotebookOfflineJoinReceipt.Choice
            switch kind {
            case .combine(let folderName):
                choice = .init(kind: .combine, scope: scope, folderName: folderName,
                               notebookID: notebookID)
            case .replace:
                choice = .init(kind: .replace, scope: scope, folderName: "Notes",
                               notebookID: notebookID)
            }
            var receipt = NotebookOfflineJoinReceipt(initial: SyncRecord(catalog: local.snapshot()))
            receipt.choice = choice
            try self.offlineJoinStorage.save(receipt)
        }
    }

    /// Drops a choice that was not applied, for example after switching to
    /// another storage. A started join cannot be withdrawn.
    public func withdrawOtherNotebookChoice() throws {
        guard let receipt = try offlineJoinStorage.load(),
              receipt.choice != nil, receipt.transition == nil else { return }
        try offlineJoinStorage.remove()
    }

    func validateOfflineJoinScope(_ scope: String) throws {
        if let transition = try offlineJoinStorage.load()?.transition,
           transition.scope != scope { throw SyncError.scopeChanged }
    }

    /// Catalogs with an established binding use normal strict acceptance.
    /// Only an offline-first receipt can authorize importing an unrelated
    /// catalog, and it is committed to one account before any files change.
    func hasOtherNotebookChoice(for scope: String) throws -> Bool {
        try offlineJoinStorage.load()?.choice?.scope == scope
    }

    func acceptFirstSyncSeed(
        _ record: SyncRecord, latest: SyncRecord? = nil, scope: String
    ) async throws {
        try record.validate()
        guard let incoming = record.catalogSnapshot else { throw SyncError.invalidRecord }
        let latestSnapshot = try latest.map { latest -> NotebookCatalogSnapshot in
            try latest.validate()
            guard let snapshot = latest.catalogSnapshot,
                  snapshot.notebookID == incoming.notebookID else { throw SyncError.invalidRecord }
            return snapshot
        } ?? incoming
        guard let current = catalogSnapshot, current.notebookID != incoming.notebookID,
              var receipt = try offlineJoinStorage.load() else {
            try await acceptSeed(record)
            return
        }
        try await withCatalogWrite {
            if let transition = receipt.transition {
                guard transition.scope == scope,
                      transition.destination.notebookID == incoming.notebookID else {
                    throw SyncError.identityConflict
                }
                try await self.finishOfflineJoin(transition)
                return
            }
            guard let local = self.catalog,
                  let initial = receipt.initial.catalogSnapshot,
                  initial.notebookID == local.notebookID,
                  initial.heads.isSubset(of: local.historyHeads),
                  receipt.choice.map({ $0.scope == scope }) ?? true else {
                throw SyncError.identityConflict
            }
            // The import recovery UI remains available offline. Let it
            // finish or discard a pending import before changing identity.
            guard !self.hasPendingImport else { throw NotebookImportError.pendingImportExists }
            let canonical = try NotebookCatalogDocument(
                snapshot: receipt.choice == nil ? incoming : latestSnapshot)
            // Match only copies with the same history. Keep edits to a
            // different language as a separate note, never merge translations.
            let localIDs = Set(try local.items().map(\.id))
            let remoteIDs = Set(try canonical.items().map(\.id))
            var omitted = Set<UUID>()
            for note in NotebookWelcomeNote.versions where localIDs.contains(note.id) {
                if remoteIDs.contains(note.id) {
                    omitted.insert(note.id)
                } else if try await self.isUntouchedWelcomeNote(note) {
                    omitted.insert(note.id)
                }
            }
            let joined: NotebookCatalogDocument
            var deleted = try self.deletedIDs
            if receipt.choice != nil {
                // What this device deleted applies to its own notebook only.
                // Shared items, such as the welcome note, stay in the other.
                deleted.subtract(try canonical.items().map(\.id))
            }
            switch receipt.choice?.kind {
            case nil:
                joined = try canonical.forkJoiningOfflineNotebook(local, omitting: omitted)
                guard deleted.subtracting(omitted)
                    .isDisjoint(with: try canonical.items().map(\.id)) else {
                    throw SyncError.identityConflict
                }
            case .combine:
                joined = try canonical.forkCombining(
                    local, omitting: omitted, intoFolderNamed: receipt.choice!.folderName)
            case .replace:
                // The other notebook is used as it is. This device's notes
                // stay in its backup and in the storage it used before.
                joined = try canonical.fork()
            }
            let transition = NotebookOfflineJoinReceipt.Transition(
                scope: scope, source: SyncRecord(catalog: local.snapshot()),
                destination: SyncRecord(catalog: joined.snapshot()), deletedIDs: deleted)
            receipt.transition = transition
            do {
                try self.offlineJoinStorage.save(receipt)
                try self.offlineJoinFaultInjector?(.journalSaved)
                try await self.finishOfflineJoin(transition)
            } catch {
                // A partially installed identity cannot accept catalog edits
                // against its old root. Reopening completes the durable plan.
                if (try? self.offlineJoinStorage.load())?.transition != nil {
                    self.offlineJoinNeedsRestart = true
                    self.localEditsSuspended = true
                    let sessions = Array(self.sessions.values)
                    for session in sessions { session.suspendEditingForFirstSyncRecovery() }
                    for session in sessions { await session.waitForPendingSave() }
                    throw NotebookOfflineJoinInterrupted(underlyingError: error)
                }
                throw error
            }
        }
    }

    private func finishOfflineJoin(_ transition: NotebookOfflineJoinReceipt.Transition) async throws {
        try offlineJoinStorage.validateBinding(for: transition)
        guard let sourceID = transition.source.notebookID,
              let destinationID = transition.destination.notebookID else {
            throw NotebookOfflineJoinError.invalidReceipt
        }
        try importStorage.rebindForOfflineJoin(from: sourceID, to: destinationID)
        try offlineJoinFaultInjector?(.importsRebound)
        let choosesNotebook = (try? offlineJoinStorage.load())?.choice != nil
        try deletionStorage.rebindForOfflineJoin(
            from: sourceID, to: destinationID, retaining: transition.deletedIDs,
            exactly: choosesNotebook)
        try offlineJoinFaultInjector?(.deletionsRebound)
        let installed = try await storage.installOfflineJoin(
            transition, afterStage: offlineJoinFaultInjector ?? { _ in })
        rememberedDeletions = try deletionStorage.load(notebookID: destinationID)
        try install(installed)
        try offlineJoinFaultInjector?(.catalogInstalled)
    }

    /// Clearing the receipt follows the coordinator's durable account binding.
    /// A crash before clearing it replays the same plan, never another import.
    func completeFirstSyncJoin(scope: String, notebookID: UUID) throws {
        guard let receipt = try offlineJoinStorage.load(),
              let installed = catalogSnapshot else { return }
        if let transition = receipt.transition {
            guard transition.scope == scope,
                  transition.destination.notebookID == notebookID else {
                throw SyncError.scopeChanged
            }
            try offlineJoinStorage.saveBinding(transition)
        } else {
            guard receipt.initial.notebookID == notebookID,
                  receipt.initial.snapshot.heads.isSubset(of:
                    try NotebookCatalogDocument(snapshot: installed).historyHeads) else {
                throw SyncError.identityConflict
            }
        }
        guard installed.notebookID == notebookID else { throw SyncError.identityConflict }
        try offlineJoinFaultInjector?(.bindingSaved)
        try offlineJoinStorage.remove()
    }

    /// Derived copies and immutable backups may still carry the identity
    /// minted before first sync. This receipt never authorizes account moves.
    public func firstSyncLocalNotebookID() throws -> UUID? {
        guard let snapshot = catalogSnapshot, let catalog else { return nil }
        // Reuse the validated live document. Rebuilding it for every copy
        // publication would undo main's catalog decoding optimization.
        return try offlineJoinStorage.localNotebookID(before: snapshot) { catalog.historyHeads }
    }

    public func prepareMarkdownCopiesForFirstSync(_ publisher: NotebookMarkdownPublisher) async throws {
        guard let snapshot = catalogSnapshot,
              let sourceID = try firstSyncLocalNotebookID() else { return }
        try await publisher.adoptFirstSyncNotebook(from: sourceID, to: snapshot.notebookID)
    }

    public func templateSettings(for id: UUID) -> NotebookTemplateSettings {
        storedTemplateSettings[id] ?? NotebookTemplateSettings()
    }

    public func isTemplateSource(_ id: UUID) -> Bool {
        templateSources.contains { $0.id == id }
    }

    public func setTemplateSource(_ id: UUID, enabled: Bool) async throws {
        try await withCatalogWrite {
            guard let catalog = self.catalog else { throw NotebookReplicaError.notJoined }
            let next = try catalog.fork()
            try next.setTemplateSource(id, enabled: enabled)
            try await self.persistCatalog(next)
        }
    }

    /// The notebook format this device's catalog requires.
    var catalogFormat: UInt64 {
        get throws {
            guard let catalog else { throw NotebookReplicaError.notJoined }
            return try catalog.schemaVersion
        }
    }

    /// Raises the catalog's format. Sync publishes the catalog and the
    /// storage's format requirement together.
    func raiseCatalogFormat(to version: UInt64) async throws {
        try await withCatalogWrite {
            guard let catalog = self.catalog else { throw NotebookReplicaError.notJoined }
            guard try catalog.schemaVersion < version else { return }
            let next = try catalog.fork()
            try next.raiseSchemaVersion(to: version)
            _ = try await self.persistCatalog(next)
        }
    }

    public func isSnippetSource(_ id: UUID) -> Bool {
        snippetSources.contains { $0.id == id }
    }

    public func setSnippetSource(_ id: UUID, enabled: Bool) async throws {
        try await withCatalogWrite {
            guard let catalog = self.catalog else { throw NotebookReplicaError.notJoined }
            let next = try catalog.fork()
            try next.setSnippetSource(id, enabled: enabled)
            try await self.persistCatalog(next)
        }
    }

    /// An inherited or explicitly managed note stays under rule control
    /// even when the user turns that rule off.
    public func usesCalculatorRule(in note: UUID) -> Bool {
        if retiredCalculatorNotes.contains(note) { return false }
        if inheritedCalculatorNotes.contains(note) { return true }
        return textRules.contains { rule in
            rule.isTimeCalculator && (textRuleNotes[rule.id]?[note] != nil
                || (rule.isEnabled && rule.appliesToAllNotes))
        }
    }

    public func setTimeCalculator(_ id: UUID, enabled: Bool) async throws {
        try await withCatalogWrite {
            guard let catalog = self.catalog else { throw NotebookReplicaError.notJoined }
            let next = try catalog.fork()
            try next.setTimeCalculator(id, enabled: enabled)
            try await self.persistCatalog(next)
        }
    }

    /// Adds a text rule, or saves changes to one.
    public func saveTextRule(_ rule: NotebookTextRule) async throws {
        try await withCatalogWrite {
            guard let catalog = self.catalog else { throw NotebookReplicaError.notJoined }
            let next = try catalog.fork()
            try next.setTextRule(rule)
            try await self.persistCatalog(next)
        }
    }

    /// Adds a rule at the end of the list. Its place is chosen inside the
    /// write, so rules added meanwhile don't share it.
    public func addTextRule(_ rule: NotebookTextRule, importingTimeCalculator: Bool = false) async throws {
        try await withCatalogWrite {
            guard let catalog = self.catalog else { throw NotebookReplicaError.notJoined }
            let next = try catalog.fork()
            var added = rule
            added.order = (try next.textRuleMetadata().rules.map(\.order).max() ?? -1) + 1
            try next.setTextRule(added)
            if importingTimeCalculator {
                try next.inheritTimeCalculatorNotes(added.id)
            }
            try await self.persistCatalog(next)
        }
    }

    /// Changes a rule as it is now in the catalog, so a field changed
    /// meanwhile, perhaps on another device, isn't written back.
    public func updateTextRule(
        _ id: UUID, _ change: @escaping (inout NotebookTextRule) throws -> Void
    ) async throws {
        try await withCatalogWrite {
            guard let catalog = self.catalog else { throw NotebookReplicaError.notJoined }
            let next = try catalog.fork()
            guard var rule = try next.textRuleMetadata().rules.first(where: { $0.id == id })
            else { throw NotebookCatalogError.itemNotFound }
            try change(&rule)
            try next.setTextRule(rule)
            try await self.persistCatalog(next)
        }
    }

    public func deleteTextRule(_ id: UUID) async throws {
        try await withCatalogWrite {
            guard let catalog = self.catalog else { throw NotebookReplicaError.notJoined }
            let next = try catalog.fork()
            try next.deleteTextRule(id)
            try await self.persistCatalog(next)
        }
    }

    /// Puts the rules in this order, keeping rules missing from `ids` after
    /// them.
    public func reorderTextRules(_ ids: [UUID]) async throws {
        try await withCatalogWrite {
            guard let catalog = self.catalog else { throw NotebookReplicaError.notJoined }
            let next = try catalog.fork()
            let rules = try next.textRuleMetadata().rules
            let ordered = ids.compactMap { id in rules.first { $0.id == id } }
                + rules.filter { !ids.contains($0.id) }
            for (index, var rule) in ordered.enumerated() {
                rule.order = Double(index)
                try next.setTextRule(rule)
            }
            try await self.persistCatalog(next)
        }
    }

    /// Turns a rule that runs only in chosen notes on or off for one note.
    public func setTextRule(_ ruleID: UUID, note noteID: UUID, enabled: Bool) async throws {
        try await withCatalogWrite {
            guard let catalog = self.catalog else { throw NotebookReplicaError.notJoined }
            let next = try catalog.fork()
            try next.setTextRule(ruleID, note: noteID, enabled: enabled)
            try await self.persistCatalog(next)
        }
    }

    /// Read the latest source body without opening or flushing an editor.
    public func snippetText(_ id: UUID) async throws -> String {
        try Task.checkCancellation()
        await waitForWrites()
        let notebookID = catalogSnapshot?.notebookID
        guard snippets.contains(where: { $0.id == id }) else {
            throw NotebookSnippetError.sourceUnavailable
        }
        let text: String
        if let session = sessions[id] {
            if let load = sessionLoads[id] { await load.value }
            guard session.isEditingEnabled else {
                throw NotebookReplicaError.noteUnavailable(id)
            }
            text = session.text
        } else {
            guard case .current(let snapshot) = await noteStorage(id).load(),
                  snapshot.noteID == id else {
                throw NotebookReplicaError.noteUnavailable(id)
            }
            let decode = Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                let document = try NoteDocument(snapshot: snapshot)
                try Task.checkCancellation()
                return try document.text
            }
            text = try await withTaskCancellationHandler {
                try await decode.value
            } onCancel: {
                decode.cancel()
            }
        }
        try Task.checkCancellation()
        guard notebookID == catalogSnapshot?.notebookID,
              snippets.contains(where: { $0.id == id }) else {
            throw NotebookSnippetError.sourceUnavailable
        }
        return text
    }

    public func setTemplateSettings(_ settings: NotebookTemplateSettings, for id: UUID) async throws {
        try await withCatalogWrite {
            guard let catalog = self.catalog else { throw NotebookReplicaError.notJoined }
            let next = try catalog.fork()
            try next.setTemplateSettings(settings, for: id)
            try await self.persistCatalog(next)
        }
    }

    public func createNoteFromTemplate(
        _ id: UUID, name: String? = nil,
        destination: NotebookTemplateDestination? = nil,
        date: Date = Date(), timeZone: TimeZone = .current,
        locale: Locale = .autoupdatingCurrent
    ) async throws -> UUID {
        try await withCatalogWrite {
            guard let catalog = self.catalog else { throw NotebookReplicaError.notJoined }
            try self.ensureAlive(id)
            // The durable deletion ledger may be newer than the catalog after
            // a failed catalog save. Recheck eligibility against visible items.
            let eligible = try catalog.templateMetadata().projection(self.placements).templates
            guard let template = eligible.first(where: { $0.id == id }) else {
                throw NotebookTemplateError.sourceUnavailable
            }
            let text: String
            if let session = self.sessions[id] {
                if let load = self.sessionLoads[id] { await load.value }
                guard session.isEditingEnabled, let snapshot = session.currentSnapshot,
                      snapshot.noteID == id else { throw NotebookReplicaError.noteUnavailable(id) }
                text = try NoteDocument(snapshot: snapshot).text
            } else {
                switch await self.noteStorage(id).load() {
                case .current(let snapshot) where snapshot.noteID == id:
                    text = try NoteDocument(snapshot: snapshot).text
                default: throw NotebookReplicaError.noteUnavailable(id)
                }
            }
            let parentID: UUID?
            switch destination ?? template.effectiveSettings.destination {
            case .inherit: parentID = try catalog.defaultNewNoteParentID()
            case .root: parentID = nil
            case .folder(let folderID):
                guard self.placements.contains(where: {
                    $0.item.id == folderID && $0.item.kind == .folder && !$0.isInTrash
                        && !$0.item.isPermanentlyDeleted
                }) else { throw NotebookTemplateError.destinationUnavailable }
                parentID = folderID
            }
            let proposedName: String
            if let name {
                proposedName = try NotebookTemplateFilename.literal(name)
            } else {
                proposedName = try NotebookTemplateFilename.preview(
                    pattern: template.effectiveSettings.filenamePattern,
                    templateName: template.name, date: date, timeZone: timeZone)
            }
            let existing = self.placements.filter { !$0.isInTrash && $0.parentID == parentID }
                .flatMap { [$0.item.name, $0.displayName] }
            let uniqueName = NotebookTemplateFilename.unique(proposedName, existing: existing)
            let body = NotebookSnippetText.expand(
                text: text, title: NotebookTemplateFilename.stem(uniqueName),
                date: date, timeZone: timeZone, locale: locale)
            let note = try NoteDocument(text: body)
            let next = try catalog.fork()
            try next.add(id: note.noteID, kind: .note, name: uniqueName, parentID: parentID)
            try await self.noteStorage(note.noteID).save(note.snapshot())
            try await self.persistCatalog(next)
            return note.noteID
        }
    }

    public func createNote(
        name: String, text: String = "", parentID: UUID? = nil,
        position: NotebookCreationPosition = .append,
        authorize: @MainActor (UUID) throws -> Void = { _ in }
    ) async throws -> UUID {
        try await withCatalogWrite {
            guard let catalog = self.catalog else { throw NotebookReplicaError.notJoined }
            // The catalog may have been replaced while waiting for the write lock.
            try authorize(catalog.notebookID)
            let next = try catalog.fork()
            let note = try NoteDocument(text: text)
            // Validate metadata before writing the body. Persist the body before
            // its catalog reference; interrupted operations may leave an orphan.
            try next.add(
                id: note.noteID, kind: .note, name: name,
                parentID: parentID, position: position)
            try await self.noteStorage(note.noteID).save(note.snapshot())
            try await self.persistCatalog(next)
            return note.noteID
        }
    }

    #if DEBUG
    /// One step of a fixture note's past. A typed step adds its inserted text
    /// one character every ten seconds, so History's details list each.
    public struct FixtureEdit: Sendable {
        public let date: Date
        public let text: String
        public let isTyped: Bool

        public init(date: Date, text: String, isTyped: Bool = false) {
            self.date = date
            self.text = text
            self.isTyped = isTyped
        }
    }

    /// History fixtures need edits on past days, which normal editing cannot
    /// create.
    public func createNote(
        name: String, history: [FixtureEdit], parentID: UUID? = nil
    ) async throws -> UUID {
        guard !history.isEmpty else {
            return try await createNote(name: name, parentID: parentID)
        }
        return try await createNotes([
            FixtureNote(name: name, history: history, parentID: parentID)
        ])[0]
    }

    public struct FixtureNote: Sendable {
        public let name: String
        public let history: [FixtureEdit]
        public let parentID: UUID?

        public init(name: String, history: [FixtureEdit], parentID: UUID? = nil) {
            precondition(!history.isEmpty, "A fixture note needs its first text")
            self.name = name
            self.history = history
            self.parentID = parentID
        }
    }

    /// Adds many fixture notes in one catalog write. Every write saves the
    /// whole catalog, so one write per note made seeding hundreds of notes
    /// take minutes.
    public func createNotes(_ notes: [FixtureNote]) async throws -> [UUID] {
        let documents = try notes.map { try Self.fixtureDocument($0.history) }
        return try await withCatalogWrite {
            guard let catalog = self.catalog else { throw NotebookReplicaError.notJoined }
            let next = try catalog.fork()
            try next.add(zip(notes, documents).map {
                (id: $1.noteID, kind: .note, name: $0.name, parentID: $0.parentID)
            })
            for document in documents {
                try await self.noteStorage(document.noteID).save(document.snapshot())
            }
            try await self.persistCatalog(next)
            return documents.map(\.noteID)
        }
    }

    /// A catalog edit another device made, for fixtures.
    public enum FixtureCatalogEdit: Sendable {
        case rename(UUID, String)
        case move(UUID, to: UUID?)
        case permanentlyDelete(UUID)
    }

    /// Fixtures need conflicts, which only devices editing at the same time
    /// create. Each list of edits runs on its own copy of the catalog, as if
    /// on its own device, and the copies are then merged.
    public func applyConcurrentEdits(_ devices: [[FixtureCatalogEdit]]) async throws {
        try await withCatalogWrite {
            guard let catalog = self.catalog else { throw NotebookReplicaError.notJoined }
            let merged = try catalog.fork()
            for edits in devices {
                let device = try catalog.fork()
                for edit in edits {
                    switch edit {
                    case .rename(let id, let name): try device.rename(id, to: name)
                    case .move(let id, let parentID): try device.move(id, to: parentID)
                    case .permanentlyDelete(let id): try device.markPermanentlyDeleted([id])
                    }
                }
                try merged.merge(device)
            }
            try await self.persistCatalog(merged)
        }
    }

    private static func fixtureDocument(_ history: [FixtureEdit]) throws -> NoteDocument {
        let first = history[0]
        let note = try NoteDocument(
            text: first.text,
            metadata: NoteMetadata(createdAt: first.date, modifiedAt: first.date)
        )
        for edit in history.dropFirst() {
            guard edit.isTyped else {
                try note.replaceAll(with: edit.text, at: edit.date)
                continue
            }
            let old = Array((try note.text).utf16)
            let new = Array(edit.text.utf16)
            let prefix = zip(old, new).prefix { $0 == $1 }.count
            let count = new.count - old.count
            guard count > 0, old[prefix...].elementsEqual(new[(prefix + count)...]) else {
                preconditionFailure("A typed fixture edit must only insert text")
            }
            let inserted = String(decoding: new[prefix ..< prefix + count], as: UTF16.self)
            var location = prefix
            for (offset, character) in inserted.enumerated() {
                let value = String(character)
                try note.replaceUTF16(
                    range: NSRange(location: location, length: 0), with: value,
                    at: edit.date.addingTimeInterval(Double(offset) * 10)
                )
                location += value.utf16.count
            }
        }
        return note
    }
    #endif

    public func createNoteInDefaultFolder(
        name: String, text: String = ""
    ) async throws -> UUID {
        try await withCatalogWrite {
            guard let catalog = self.catalog else { throw NotebookReplicaError.notJoined }
            let next = try catalog.fork()
            let note = try NoteDocument(text: text)
            try next.add(
                id: note.noteID, kind: .note, name: name,
                parentID: catalog.defaultNewNoteParentID()
            )
            try await self.noteStorage(note.noteID).save(note.snapshot())
            try await self.persistCatalog(next)
            return note.noteID
        }
    }

    public func setDefaultNewNoteParentID(_ id: UUID?) async throws {
        try await withCatalogWrite {
            guard let catalog = self.catalog else { throw NotebookReplicaError.notJoined }
            let next = try catalog.fork()
            try next.setDefaultNewNoteParentID(id)
            try await self.persistCatalog(next)
        }
    }

    public func createFolder(
        name: String, parentID: UUID? = nil,
        position: NotebookCreationPosition = .append
    ) async throws -> UUID {
        try await withCatalogWrite {
            guard let catalog = self.catalog else { throw NotebookReplicaError.notJoined }
            let next = try catalog.fork()
            let id = try next.add(
                kind: .folder, name: name, parentID: parentID, position: position)
            try await self.persistCatalog(next)
            return id
        }
    }

    public func importMarkdown(
        _ plan: NotebookImportPlan, parentID: UUID? = nil
    ) async throws {
        guard let catalog else { throw NotebookReplicaError.notJoined }
        guard !hasPendingImport, !importStorage.hasPendingImport else {
            hasPendingImport = true
            throw NotebookImportError.pendingImportExists
        }
        try validate(plan, against: catalog)
        try validateImportDestination(parentID, in: catalog)
        guard !plan.entries.isEmpty else { return }
        let snapshots: [NoteSnapshot] = try plan.entries.compactMap { entry in
            guard entry.kind == .note, let text = entry.text else { return nil }
            return try NoteDocument(
                noteID: entry.id, text: text,
                metadata: NoteMetadata(
                    createdAt: entry.createdAt, modifiedAt: entry.modifiedAt)
            ).snapshot()
        }
        let journal = NotebookImportJournal(
            notebookID: catalog.notebookID,
            plan: plan,
            snapshots: snapshots,
            destinationParentID: parentID
        )

        try await withCatalogWrite {
            do {
                for snapshot in snapshots {
                    switch await self.noteStorage(snapshot.noteID).load() {
                    case .firstLaunch:
                        break
                    case .current, .recoveryRequired, .blocked:
                        throw NotebookImportError.bodyConflict(snapshot.noteID)
                    }
                }
                try self.importStorage.create(journal)
                self.hasPendingImport = true
                try self.importFaultInjector?(.journalSaved)
                try await self.finishImport(journal)
            } catch {
                self.hasPendingImport = self.importStorage.hasPendingImport
                throw error
            }
        }
    }

    /// A name nothing else in the folder uses, as in `IMG_1 (2).jpg`, so
    /// a file added beside others never shows under a collision name.
    public func availableName(
        for name: String, in parentID: UUID?, alsoTaken: [String] = []
    ) -> String {
        let occupied = Set((placements.filter { !$0.isInTrash && $0.parentID == parentID }
            .flatMap { [$0.item.name, $0.displayName] } + alsoTaken)
            .map(NotebookName.collisionKey))
        guard occupied.contains(NotebookName.collisionKey(name)) else { return name }
        let pathExtension = (name as NSString).pathExtension
        let tail = pathExtension.isEmpty || pathExtension.utf8.count > 200
            ? "" : "." + pathExtension
        let stem = String(name.dropLast(tail.count))
        var number = 2
        while true {
            let suffix = " (\(number))" + tail
            var trimmed = stem
            while trimmed.utf8.count + suffix.utf8.count > 255 { trimmed.removeLast() }
            let candidate = trimmed + suffix
            if !occupied.contains(NotebookName.collisionKey(candidate)) { return candidate }
            number += 1
        }
    }

    /// Removes the copied files of an import that failed before it was
    /// saved. A saved import keeps them, so it can resume.
    public func discardUnsavedImport(_ plan: NotebookImportPlan) {
        if (try? importStorage.load())?.plan.id == plan.id { return }
        for entry in plan.entries where entry.kind == .attachment
            && !placements.contains(where: { $0.item.id == entry.id }) {
            try? attachments.remove(entry.id)
        }
    }

    public func resumePendingImport() async throws {
        guard catalog != nil else { throw NotebookReplicaError.notJoined }
        try await withCatalogWrite {
            do {
                let journal = try self.importStorage.load()
                self.hasPendingImport = true
                _ = try self.validateJournal(journal)
                try await self.finishImport(journal)
            } catch {
                self.hasPendingImport = self.importStorage.hasPendingImport
                throw error
            }
        }
    }

    public func setAsidePendingImport() async throws -> URL {
        try await withCatalogWrite {
            do {
                let destination = try self.importStorage.setAside { url in
                    try self.importFaultInjector?(.journalSetAside(url))
                }
                self.hasPendingImport = false
                return destination
            } catch {
                self.hasPendingImport = self.importStorage.hasPendingImport
                throw error
            }
        }
    }

    public func rename(_ id: UUID, to name: String) async throws {
        let moved = try await withCatalogWrite {
            try self.ensureAlive(id)
            let next = try self.catalog!.fork()
            try next.rename(id, to: name)
            if self.placements.contains(where: {
                $0.item.id == id && $0.item.kind == .note && !$0.isInTrash
            }) {
                try next.recordRecentActivity(for: id)
            }
            return try await self.persistCatalog(next, local: true)
        }
        updateLinks(after: moved)
    }

    public var canPinInRecents: Bool { pinnedRecentCount < 5 }

    public func isLatestRecentActivity(_ id: UUID) -> Bool {
        latestRecentActivityID == id
    }

    public func isPinnedInRecents(_ id: UUID) -> Bool {
        recentNotes.contains { $0.id == id && $0.isPinned }
    }

    public func canPinInRecents(_ id: UUID) -> Bool {
        canPinInRecents && !isHiddenFromRecents(id) && placements.contains {
            $0.item.id == id && $0.item.kind == .note &&
                !$0.isInTrash && !$0.item.isPermanentlyDeleted
        }
    }

    public func isHiddenFromRecents(_ id: UUID) -> Bool {
        hiddenRecentNoteIDs.contains(id)
    }

    public func setHiddenFromRecents(_ hidden: Bool, for id: UUID) async throws {
        try await withCatalogWrite {
            guard let catalog = self.catalog else { throw NotebookReplicaError.notJoined }
            guard self.placements.contains(where: {
                $0.item.id == id && $0.item.kind == .note &&
                    !$0.isInTrash && !$0.item.isPermanentlyDeleted
            }) else { throw NotebookReplicaError.noteUnavailable(id) }
            guard self.isHiddenFromRecents(id) != hidden else { return }
            let next = try catalog.fork()
            try next.setHiddenFromRecents(hidden, for: id)
            try next.clearRecents(for: [id])
            if !hidden {
                // Explicitly showing a note adds it back immediately.
                try next.recordRecentActivity(for: id)
            }
            try await self.persistCatalog(next)
        }
    }

    public func setPinnedInRecents(_ pinned: Bool, for id: UUID) async throws {
        try await withCatalogWrite {
            guard let catalog = self.catalog else { throw NotebookReplicaError.notJoined }
            guard self.placements.contains(where: {
                $0.item.id == id && $0.item.kind == .note &&
                    !$0.isInTrash && !$0.item.isPermanentlyDeleted
            }) else { throw NotebookReplicaError.noteUnavailable(id) }
            let wasPinned = self.isPinnedInRecents(id)
            guard wasPinned != pinned else { return }
            if pinned && self.isHiddenFromRecents(id) {
                throw NotebookReplicaError.noteUnavailable(id)
            }
            if pinned && !self.canPinInRecents {
                throw NotebookReplicaError.pinLimitReached
            }
            let next = try catalog.fork()
            try next.setPinnedInRecents(pinned, for: id)
            let previousRecentNotes = self.recentNotes
            let previousAllRecentNotes = self.allRecentNotes
            let previousPinnedCount = self.pinnedRecentCount
            let previousActivityID = self.latestRecentActivityID
            try self.updateRecentProjection(from: next, placements: self.placements)
            do {
                try await self.persistCatalog(next)
            } catch {
                self.recentNotes = previousRecentNotes
                self.allRecentNotes = previousAllRecentNotes
                self.pinnedRecentCount = previousPinnedCount
                self.latestRecentActivityID = previousActivityID
                throw error
            }
        }
    }

    /// Call on a local text edit. Repeated keystrokes in the newest note do
    /// not create catalog writes; opening a note alone has no effect.
    public func recordRecentActivity(for id: UUID) async throws {
        try await withCatalogWrite {
            guard let catalog = self.catalog else { throw NotebookReplicaError.notJoined }
            guard self.placements.contains(where: {
                $0.item.id == id && $0.item.kind == .note &&
                    !$0.isInTrash && !$0.item.isPermanentlyDeleted
            }) else { throw NotebookReplicaError.noteUnavailable(id) }
            if self.isHiddenFromRecents(id) || self.latestRecentActivityID == id { return }
            let next = try catalog.fork()
            try next.recordRecentActivity(for: id)
            try await self.persistCatalog(next)
        }
    }

    public func move(_ id: UUID, to parentID: UUID?) async throws {
        let moved = try await withCatalogWrite {
            try self.ensureAlive(id)
            let next = try self.catalog!.fork()
            try next.move(id, to: parentID)
            return try await self.persistCatalog(next, local: true)
        }
        updateLinks(after: moved)
    }

    /// Read the durable sibling order without opening editor sessions.
    public func orderedChildren(
        parentID: UUID?, inTrash: Bool = false
    ) -> [NotebookPlacement] {
        NotebookOrdering.orderedChildren(
            placements, parentID: parentID, inTrash: inTrash)
    }

    public func reorder(
        _ ids: [UUID], parentID: UUID?, before: UUID?
    ) async throws {
        try await withCatalogWrite {
            guard let catalog = self.catalog else {
                throw NotebookReplicaError.notJoined
            }
            let next = try catalog.fork()
            try next.reorder(ids, parentID: parentID, before: before)
            try await self.persistCatalog(next)
        }
    }

    /// Sorting materializes a new manual order; it never installs a live rule.
    public func sortChildren(
        parentID: UUID?, by order: NotebookSortOrder
    ) async throws {
        try await withCatalogWrite {
            guard let catalog = self.catalog else {
                throw NotebookReplicaError.notJoined
            }
            // A recovered display root is not a stored child of this folder.
            // Keep it visible for repair, but do not assign an unused rank.
            let children = self.orderedChildren(parentID: parentID)
                .filter { $0.item.parentID == parentID }
            var dates: [UUID: NoteMetadata] = [:]
            if order != .nameAscending && order != .nameDescending {
                for child in children where child.item.kind == .note {
                    let id = child.item.id
                    if let session = self.sessions[id] {
                        if let load = self.sessionLoads[id] { await load.value }
                        try await session.flush()
                        // A separate storage read can lag behind live edits
                        // received after flush returns to the main actor.
                        guard let snapshot = session.currentSnapshot,
                              snapshot.noteID == id else {
                            throw NotebookReplicaError.noteUnavailable(id)
                        }
                        dates[id] = try NoteDocument(snapshot: snapshot).metadata
                        continue
                    }
                    switch await self.noteStorage(id).load() {
                    case .current(let snapshot):
                        guard snapshot.noteID == id else {
                            throw NotebookReplicaError.noteUnavailable(id)
                        }
                        dates[id] = try NoteDocument(snapshot: snapshot).metadata
                    case .firstLaunch:
                        // Catalogs may arrive before bodies. Unknown dates
                        // sort last without creating or recovering a note.
                        dates[id] = NoteMetadata(createdAt: nil, modifiedAt: nil)
                    case .recoveryRequired, .blocked:
                        throw NotebookReplicaError.noteUnavailable(id)
                    }
                }
            }
            let sorted = children.sorted { left, right in
                // Folders first. Notes and files mix; files have no dates.
                if (left.item.kind == .folder) != (right.item.kind == .folder) {
                    return left.item.kind == .folder
                }
                if left.item.kind != .folder {
                    let leftDate: Date?
                    let rightDate: Date?
                    switch order {
                    case .createdNewest, .createdOldest:
                        leftDate = dates[left.item.id]?.createdAt
                        rightDate = dates[right.item.id]?.createdAt
                    case .modifiedNewest, .modifiedOldest:
                        leftDate = dates[left.item.id]?.modifiedAt
                        rightDate = dates[right.item.id]?.modifiedAt
                    case .nameAscending, .nameDescending:
                        leftDate = nil
                        rightDate = nil
                    }
                    if leftDate != rightDate {
                        guard let leftDate else { return false }
                        guard let rightDate else { return true }
                        return order == .createdNewest || order == .modifiedNewest
                            ? leftDate > rightDate : leftDate < rightDate
                    }
                }
                let comparison = left.displayName.localizedStandardCompare(right.displayName)
                if comparison == .orderedSame {
                    return left.item.id.uuidString < right.item.id.uuidString
                }
                return order == .nameDescending
                    ? comparison == .orderedDescending : comparison == .orderedAscending
            }
            let next = try catalog.fork()
            try next.reorder(sorted.map(\.item.id), parentID: parentID, before: nil)
            try await self.persistCatalog(next)
        }
    }

    public func setTrashed(_ id: UUID, _ trashed: Bool) async throws {
        try await withCatalogWrite {
            try self.ensureAlive(id)
            let next = try self.catalog!.fork()
            try next.setTrashed(id, trashed)
            if trashed {
                let former = Set(self.placements.filter {
                    !$0.isInTrash && $0.item.kind == .note
                }.map { $0.item.id })
                let now = Set(try next.placements().filter {
                    !$0.isInTrash && $0.item.kind == .note
                }.map { $0.item.id })
                try next.clearRecents(for: former.subtracting(now))
            } else if self.placements.first(where: { $0.item.id == id })?.item.kind == .note {
                // As in restoreItems: a restored note returns to Recents.
                try next.recordRecentActivity(for: id)
            }
            try await self.persistCatalog(next)
        }
    }

    /// Move a prevalidated selection with a single durable catalog write.
    /// Descendants of selected folders keep their existing ancestry.
    public func moveItems(
        _ ids: [UUID], to parentID: UUID?
    ) async throws -> NotebookBrowserUndo? {
        try await placeItems(ids, to: parentID, before: nil)
    }

    /// Places a normalized selection before a sibling or at the folder's end.
    /// Moving across folders and changing order commit in one durable write.
    /// Invalid or stale identities reject the whole selection; an unchanged
    /// placement performs no write and returns no undo receipt.
    public func placeItems(
        _ ids: [UUID], to parentID: UUID?, before: UUID?,
        expecting expectations: [NotebookBrowserPlacementExpectation]? = nil,
        notebookID: UUID? = nil
    ) async throws -> NotebookBrowserUndo? {
        let (undo, moved) = try await withCatalogWrite {
            guard let catalog = self.catalog else {
                throw NotebookReplicaError.notJoined
            }
            let next = try catalog.fork()
            let undo = try next.placeItems(
                ids, to: parentID, before: before,
                expecting: expectations, notebookID: notebookID)
            let changed = next.heads != catalog.heads
            return (undo, changed ? try await self.persistCatalog(next, local: true) : [])
        }
        updateLinks(after: moved)
        return undo
    }

    public func trashItems(_ ids: [UUID]) async throws -> NotebookBrowserUndo {
        try await withCatalogWrite {
            guard let catalog = self.catalog else {
                throw NotebookReplicaError.notJoined
            }
            let next = try catalog.fork()
            let undo = try next.trashItems(ids)
            let former = Set(self.placements.filter {
                !$0.isInTrash && $0.item.kind == .note
            }.map { $0.item.id })
            let now = Set(try next.placements().filter {
                !$0.isInTrash && $0.item.kind == .note
            }.map { $0.item.id })
            try next.clearRecents(for: former.subtracting(now))
            try await self.persistCatalog(next)
            return undo
        }
    }

    /// Restore a validated selection in one durable write. Selected children
    /// whose parent remains in Trash return to the notebook root.
    public func restoreItems(_ ids: [UUID]) async throws {
        guard !ids.isEmpty else { return }
        try await withCatalogWrite {
            guard let catalog = self.catalog else {
                throw NotebookReplicaError.notJoined
            }
            let selected = Set(ids)
            let trashIDs = Set(self.placements.filter(\.isInTrash).map(\.item.id))
            for id in selected where !trashIDs.contains(id) {
                throw NotebookDeletionError.itemNoLongerInTrash(id)
            }
            let next = try catalog.fork()
            for id in selected { try next.setTrashed(id, false) }
            let placements = try next.placements()
            let byID = Dictionary(uniqueKeysWithValues: placements.map { ($0.item.id, $0) })
            for placement in placements where selected.contains(placement.item.id)
                && placement.isInTrash {
                var parent = placement.parentID
                var hasSelectedAncestor = false
                while let id = parent {
                    if selected.contains(id), byID[id]?.isInTrash == true {
                        hasSelectedAncestor = true
                        break
                    }
                    parent = byID[id]?.parentID
                }
                if !hasSelectedAncestor { try next.move(placement.item.id, to: nil) }
            }
            // Trash clears a note's Recents entry. Restoring it is fresh
            // activity, so the note comes back to Recents; notes inside a
            // restored folder stay out, so a folder doesn't flood Recents.
            for id in selected.sorted(by: { $0.uuidString < $1.uuidString })
            where byID[id]?.item.kind == .note {
                try next.recordRecentActivity(for: id)
            }
            try await self.persistCatalog(next)
        }
    }

    /// A guarded compensating change. Unrelated remote edits remain intact.
    /// The returned receipt can redo the operation, subject to the same guards.
    public func undoBrowserChange(
        _ receipt: NotebookBrowserUndo
    ) async throws -> NotebookBrowserUndo {
        let (redo, moved) = try await withCatalogWrite {
            guard let catalog = self.catalog else {
                throw NotebookReplicaError.notJoined
            }
            let next = try catalog.fork()
            let redo = try next.undoBrowserChange(receipt)
            let former = Set(self.placements.filter {
                !$0.isInTrash && $0.item.kind == .note
            }.map { $0.item.id })
            let now = Set(try next.placements().filter {
                !$0.isInTrash && $0.item.kind == .note
            }.map { $0.item.id })
            try next.clearRecents(for: former.subtracting(now))
            return (redo, try await self.persistCatalog(next, local: true))
        }
        updateLinks(after: moved)
        return redo
    }

    /// Capture all items currently shown in Trash, or one Trash subtree. The
    /// returned IDs are the complete destructive scope presented for review.
    public func deletionSelection(
        rootID: UUID? = nil
    ) throws -> NotebookDeletionSelection {
        try deletionSelection(rootIDs: rootID.map { [$0] })
    }

    /// Captures the union of selected Trash subtrees, without duplicates.
    /// A nil selection means all Trash; an empty selection means no items.
    public func deletionSelection(
        rootIDs: [UUID]?
    ) throws -> NotebookDeletionSelection {
        guard let catalog else { throw NotebookReplicaError.notJoined }
        let trash = placements.filter(\.isInTrash)
        let byID = Dictionary(uniqueKeysWithValues: trash.map { ($0.item.id, $0) })
        let selectedIDs: Set<UUID>
        if let rootIDs {
            for id in rootIDs where byID[id] == nil {
                throw NotebookDeletionError.itemNoLongerInTrash(id)
            }
            var descendants = Set(rootIDs)
            var changed = true
            while changed {
                let before = descendants.count
                for placement in trash where placement.parentID.map(descendants.contains) == true {
                    descendants.insert(placement.item.id)
                }
                changed = descendants.count != before
            }
            selectedIDs = descendants
        } else {
            selectedIDs = Set(trash.map(\.item.id))
        }
        let items = trash
            .filter { selectedIDs.contains($0.item.id) }
            .sorted { left, right in
                if left.displayName != right.displayName {
                    return left.displayName.localizedStandardCompare(right.displayName)
                        == .orderedAscending
                }
                return left.item.id.uuidString < right.item.id.uuidString
            }
            .map(\.item)
        return NotebookDeletionSelection(
            notebookID: catalog.notebookID,
            ids: selectedIDs,
            items: items,
            rootID: rootIDs?.count == 1 ? rootIDs?.first : nil
        )
    }

    /// Persist the exact confirmed identities before removing any local body.
    /// Cleanup failures remain retryable and do not undo durable markers.
    public func permanentlyDelete(
        _ selection: NotebookDeletionSelection
    ) async throws {
        try await withCatalogWrite {
            guard let catalog = self.catalog else {
                throw NotebookReplicaError.notJoined
            }
            guard selection.notebookID == catalog.notebookID else {
                throw NotebookDeletionError.notebookIdentityMismatch
            }
            guard selection.ids == Set(selection.items.map(\.id)) else {
                throw NotebookDeletionError.invalidSelection
            }

            let items = Dictionary(uniqueKeysWithValues: try catalog.items().map {
                ($0.id, $0)
            })
            let trashIDs = Set(self.placements.filter(\.isInTrash).map(\.item.id))
            for id in selection.ids {
                guard let item = items[id] else {
                    throw NotebookDeletionError.invalidSelection
                }
                guard item.isPermanentlyDeleted || trashIDs.contains(id) else {
                    throw NotebookDeletionError.itemNoLongerInTrash(id)
                }
            }

            self.rememberedDeletions = try self.deletionStorage.record(
                selection.ids,
                notebookID: catalog.notebookID
            )
            self.applyRememberedDeletions()
            try self.deletionFaultInjector?(.ledgerSaved)

            let next = try catalog.fork()
            try next.markPermanentlyDeleted(selection.ids)
            try await self.persistCatalog(next)
            try self.deletionFaultInjector?(.catalogSaved)
            await self.drainDeletedSessions(selection.ids)
            self.tryBestEffortDeletionCleanup()
        }
    }

    /// Retry cleanup after a permissions or filesystem failure. The durable
    /// deletion ledger remains authoritative whether this succeeds or throws.
    public func cleanupDeletedContent() async throws {
        try await withCatalogWrite {
            do {
                guard !self.rememberedDeletions.isEmpty else {
                    self.deletionCleanupErrorMessage = nil
                    return
                }
                try await self.reconcileDeletionLedgerIntoCatalog()
                await self.drainDeletedSessions(self.rememberedDeletions)
                try self.performDeletionCleanup()
                self.deletionCleanupErrorMessage = nil
            } catch {
                self.deletionCleanupErrorMessage = Self.message(for: error)
                throw error
            }
        }
    }

    /// Record permanent intent received through synchronization.
    func markPermanentlyDeleted(_ ids: Set<UUID>) async throws {
        try await withCatalogWrite {
            guard let catalog = self.catalog else { throw NotebookReplicaError.notJoined }
            let next = try catalog.fork()
            try next.markPermanentlyDeleted(ids)
            try await self.persistCatalog(next)
        }
    }

    public func openNote(
        _ id: UUID,
        allowingRecovery: Bool = false
    ) async throws -> NoteSession {
        guard !localEditsSuspended else { throw localEditSuspensionError }
        await waitForWrites()
        guard !localEditsSuspended else { throw localEditSuspensionError }
        try ensureAlive(id)
        guard try catalog!.items().contains(where: { $0.id == id && $0.kind == .note }) else {
            throw NotebookReplicaError.noteUnavailable(id)
        }
        if let session = sessions[id] {
            if let load = sessionLoads[id] { await load.value }
            try ensureAlive(id)
            guard session.isEditingEnabled || allowingRecovery && session.canAttemptRecovery else {
                throw NotebookReplicaError.noteUnavailable(id)
            }
            return session
        }
        let session = NoteSession(
            storage: ExistingNotebookNoteStorage(expectedID: id, base: noteStorage(id)))
        // Register before suspension so a received update joins this same
        // session instead of creating an independent writer for the file.
        sessions[id] = session
        let load = Task { await session.load() }
        sessionLoads[id] = load
        await load.value
        sessionLoads[id] = nil
        if localEditsSuspended {
            session.suspendEditingForPendingReset()
            throw NotebookReplicaError.resetPending
        }
        if try deletedIDs.contains(id) {
            session.markPermanentlyDeleted()
            throw NotebookReplicaError.permanentlyDeleted(id)
        }
        guard session.isEditingEnabled || allowingRecovery && session.canAttemptRecovery else {
            sessions[id] = nil
            throw NotebookReplicaError.noteUnavailable(id)
        }
        return session
    }

    public func recoverCatalogFromPrevious() async throws {
        guard !loaded || catalog == nil else { return }
        guard !writingCatalog else { throw NotebookReplicaError.busy }
        writingCatalog = true
        defer {
            writingCatalog = false
            let waiters = writeWaiters
            writeWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }

        let snapshot: NotebookCatalogSnapshot
        switch await storage.load() {
        case .current(let current):
            snapshot = current
        case .recoveryRequired(let recovery):
            snapshot = try await storage.recover(recovery)
        case .firstLaunch, .blocked:
            throw NotebookReplicaError.catalogUnavailable
        }
        let recovered = try NotebookCatalogDocument(snapshot: snapshot)
        rememberedDeletions.formUnion(try deletionStorage.load(
            notebookID: recovered.notebookID
        ))
        try await persistCatalog(NotebookCatalogDocument(snapshot: snapshot))
        loaded = true
        tryBestEffortDeletionCleanup()
    }

    public func persistedNoteSnapshots() async throws -> [NoteSnapshot] {
        try await records().compactMap { record in
            record.kind == .note ? record.snapshot : nil
        }
    }

    /// Reads a bounded source prefix without opening an editor or recording
    /// activity. Existing editor text takes precedence over the stored body.
    /// The full document is decoded transiently, never retained as a session.
    public func noteTextPrefix(
        for id: UUID,
        characterLimit: Int = 1_280
    ) async throws -> String? {
        try await notePreview(for: id, characterLimit: characterLimit)?.text
    }

    /// Like `noteTextPrefix`, plus when the note last changed.
    public func notePreview(
        for id: UUID,
        characterLimit: Int = 1_280
    ) async throws -> NotebookNotePreview? {
        try Task.checkCancellation()
        await waitForWrites()
        let notebookID = catalogSnapshot?.notebookID
        guard characterLimit > 0, placements.contains(where: {
            $0.item.id == id && $0.item.kind == .note && !$0.isInTrash
                && !$0.item.isPermanentlyDeleted
        }) else { return nil }
        let preview: NotebookNotePreview?
        if let session = sessions[id] {
            if let load = sessionLoads[id] { await load.value }
            preview = session.isEditingEnabled
                ? NotebookNotePreview(
                    text: String(session.text.prefix(characterLimit)),
                    modifiedAt: session.modifiedAt
                ) : nil
        } else if case .current(let snapshot) = await noteStorage(id).load(),
                  snapshot.noteID == id {
            let decode = Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                let document = try NoteDocument(snapshot: snapshot)
                try Task.checkCancellation()
                return NotebookNotePreview(
                    text: String(try document.text.prefix(characterLimit)),
                    modifiedAt: try? document.metadata.modifiedAt
                )
            }
            preview = try await withTaskCancellationHandler {
                try await decode.value
            } onCancel: {
                decode.cancel()
            }
        } else {
            preview = nil
        }
        try Task.checkCancellation()
        guard notebookID == catalogSnapshot?.notebookID,
              placements.contains(where: {
                  $0.item.id == id && !$0.isInTrash && !$0.item.isPermanentlyDeleted
              }) else { return nil }
        return preview
    }

    /// Capture searchable note text without flushing edits or opening editor
    /// sessions. Open sessions are authoritative; unopened notes are decoded
    /// from their local stores away from the main actor.
    public func searchCorpus() async throws -> NotebookSearchCorpus {
        await waitForWrites()
        guard let catalog else { throw NotebookReplicaError.notJoined }
        let notebookID = catalog.notebookID
        let active = placements.filter {
            $0.item.kind == .note && !$0.isInTrash && !$0.item.isPermanentlyDeleted
        }
        let placementsByID = Dictionary(uniqueKeysWithValues: placements.map {
            ($0.item.id, $0)
        })
        var entries: [NotebookSearchCorpus.Entry] = []
        var unavailableCount = 0

        for placement in active {
            try Task.checkCancellation()
            let text: String?
            if let session = sessions[placement.item.id] {
                if let load = sessionLoads[placement.item.id] { await load.value }
                text = session.isEditingEnabled ? session.text : nil
            } else {
                switch await noteStorage(placement.item.id).load() {
                case .current(let snapshot):
                    if snapshot.noteID == placement.item.id {
                        text = try await Task.detached(priority: .userInitiated) {
                            try Task.checkCancellation()
                            return try NoteDocument(snapshot: snapshot).text
                        }.value
                    } else {
                        text = nil
                    }
                case .firstLaunch, .recoveryRequired, .blocked:
                    text = nil
                }
            }
            if text == nil { unavailableCount += 1 }
            entries.append(NotebookSearchCorpus.Entry(
                id: placement.item.id,
                title: Self.searchTitle(from: placement.displayName),
                path: Self.searchPath(for: placement, in: placementsByID),
                text: text ?? ""
            ))
            await Task.yield()
        }
        return NotebookSearchCorpus(
            notebookID: notebookID,
            entries: entries,
            unavailableCount: unavailableCount
        )
    }

    /// Read current note text and structural paths for link resolution without
    /// creating editor sessions. Missing bodies are reported by ID and never
    /// represented as empty text. Files come along as link targets, without
    /// text.
    public func linkCorpus() async throws -> NotebookLinkCorpus {
        await waitForWrites()
        guard catalog != nil else { throw NotebookReplicaError.notJoined }
        let startingCatalogHeads = catalogSnapshot?.heads
        let descriptors = linkTargets
        var notes: [NotebookLinkNote] = []
        var texts: [UUID: String] = [:]
        var unavailable = Set<UUID>()
        var editorRevisions: [UUID: Data] = [:]
        for descriptor in descriptors {
            try Task.checkCancellation()
            guard !descriptor.isFile else {
                notes.append(descriptor)
                continue
            }
            let id = descriptor.id
            let text: String?
            if let session = sessions[id] {
                if let load = sessionLoads[id] { await load.value }
                text = session.isEditingEnabled ? session.text : nil
                if let revision = session.editorRevision {
                    editorRevisions[id] = revision
                }
            } else {
                switch await noteStorage(id).load() {
                case .current(let snapshot) where snapshot.noteID == id:
                    text = try? await Task.detached(priority: .userInitiated) {
                        try Task.checkCancellation()
                        return try NoteDocument(snapshot: snapshot).text
                    }.value
                case .firstLaunch, .current, .recoveryRequired, .blocked:
                    text = nil
                }
            }
            if let text { texts[id] = text } else { unavailable.insert(id) }
            notes.append(descriptor)
        }
        guard catalogSnapshot?.heads == startingCatalogHeads else {
            throw NotebookReplicaError.busy
        }
        return NotebookLinkCorpus(
            notes: notes, texts: texts, unavailableIDs: unavailable,
            editorRevisions: editorRevisions)
    }

    func acceptSeed(_ record: SyncRecord) async throws {
        try await withCatalogWrite {
            if try await self.canReuseAcceptedCatalog(record) { return }
            // Failed validation or persistence cannot establish reusable trust.
            self.acceptedCatalog = nil
            if let catalog = self.catalog, let installed = self.catalogSnapshot,
                record.catalogSnapshot == installed, catalog.heads == installed.heads
            {
                // Often this device's own catalog coming back. There is
                // nothing to read or merge, but persisting still applies
                // deletions from the ledger and saves the catalog.
                try await Self.validate(record)
                try await self.persistCatalog(try catalog.fork())
            } else {
                let incoming = try await Self.prepareCatalog(record: record)
                if let catalog = self.catalog {
                    let next = try catalog.fork()
                    try next.merge(incoming)
                    let mergedLocations = Dictionary(uniqueKeysWithValues:
                        Self.linkTargets(in: try next.placements()).map { ($0.id, $0) })
                    // A concurrent losing name/parent may have been used to author
                    // offline links. Preserve every observed remote location even
                    // if this replica's current placement wins the merge.
                    let remoteFormerLocations = Self.linkTargets(in: try incoming.placements())
                        .filter { remote in
                            guard let current = mergedLocations[remote.id] else { return false }
                            return remote.location != current.location
                        }
                    try next.recordLinkLocations(remoteFormerLocations)
                    let former = Set(self.placements.filter {
                        !$0.isInTrash && $0.item.kind == .note
                            && !$0.item.isPermanentlyDeleted
                    }.map { $0.item.id })
                    let now = Set(try next.placements().filter {
                        !$0.isInTrash && $0.item.kind == .note
                            && !$0.item.isPermanentlyDeleted
                    }.map { $0.item.id })
                    try next.clearRecents(for: former.subtracting(now))
                    let history = Dictionary(uniqueKeysWithValues:
                        self.linkTargets.map { ($0.id, $0.formerLocations) })
                    let moved = try await self.persistCatalog(next)
                    // A note whose text arrived first may hold merged
                    // rewrites, and a note another device moved may hold
                    // relative links to notes this device moved.
                    var check = now.subtracting(former)
                    let inCharge = Set(self.linkJournal.map { Array($0.inCharge.keys) } ?? [])
                    if !inCharge.isEmpty { check.formUnion(moved) }
                    // A name another device gave a note this device moved
                    // may already be in other notes' links.
                    if self.linkTargets.contains(where: {
                        inCharge.contains($0.id) && history[$0.id] != $0.formerLocations
                    }) {
                        check.formUnion(self.linkNotes.map(\.id))
                    }
                    self.checkLinks(in: check)
                } else {
                    try await self.persistCatalog(incoming)
                }
            }
            if let installed = self.catalogSnapshot,
                record.snapshot.data.count + installed.data.count <= 16 * 1_024 * 1_024
            {
                self.acceptedCatalog = AcceptedCatalog(
                    record: record, installed: installed,
                    deletedIDs: self.rememberedDeletions
                )
            }
        }
        let deleted = try deletedIDs
        await drainDeletedSessions(deleted)
        tryBestEffortDeletionCleanup()
    }

    /// Called only while the catalog write guard spans the storage await.
    private func canReuseAcceptedCatalog(_ record: SyncRecord) async throws -> Bool {
        let candidate = acceptedCatalog
        var copiesMatch = false
        if let candidate,
            candidate.record == record,
            candidate.installed == catalogSnapshot,
            candidate.deletedIDs == rememberedDeletions
        {
            copiesMatch = await storage.matchesDurableCopies(of: candidate.installed)
        }

        guard let installed = catalogSnapshot else { return false }
        // Refresh even when the disk copies or record differ: fallback must
        // derive tombstones from the fresh ledger before persisting a catalog.
        let durableDeletedIDs = try deletionStorage.load(notebookID: installed.notebookID)
        let newlyDeleted = durableDeletedIDs.subtracting(rememberedDeletions)
        if !newlyDeleted.isEmpty {
            rememberedDeletions.formUnion(newlyDeleted)
            applyRememberedDeletions()
        }
        guard let candidate, copiesMatch,
            candidate.installed == catalogSnapshot,
            candidate.deletedIDs == rememberedDeletions,
            durableDeletedIDs == candidate.deletedIDs
        else { return false }
        return true
    }

    func apply(_ record: SyncRecord) async throws {
        try await Self.validate(record)
        guard let catalog, record.protocolVersion == 2,
            record.notebookID == catalog.notebookID
        else { throw SyncError.identityConflict }
        if record.kind == .catalog {
            try await acceptSeed(record)
            return
        }
        let id = record.snapshot.noteID
        if let kind = try catalog.itemKindsAndDeletions().kinds[id], kind != .note {
            throw SyncError.identityConflict
        }
        if try deletedIDs.contains(id) { return }
        guard record.isChanges else {
            try await applyNote(record)
            try await applyHeldChanges(for: id)
            return
        }
        guard try await applyChanges(record) else {
            // The changes it builds on arrive in another record. Kept on
            // disk, so the page that brought it can still be marked done.
            // Written like a note file, so deleting the note can't miss it.
            try await withCatalogWrite {
                guard try !self.deletedIDs.contains(id) else { return }
                try await Self.hold(record, in: self.heldChangesDirectory(for: id))
            }
            return
        }
        try await applyHeldChanges(for: id)
    }

    /// Applies a change record where the note is: in its open editor, or in
    /// its stored file. False while the changes it builds on are missing.
    private func applyChanges(_ record: SyncRecord) async throws -> Bool {
        let id = record.snapshot.noteID
        if let session = sessions[id] {
            if let load = sessionLoads[id] { await load.value }
            if try deletedIDs.contains(id) { return true }
            if sessions[id] === session {
                // Rare states with their own handling of a full note.
                func asFullNote() async throws -> Bool {
                    guard let catalog, let full = try await fullNote(from: record) else {
                        return false
                    }
                    try await applyNote(SyncRecord(snapshot: full, notebookID: catalog.notebookID))
                    return true
                }
                guard session.isEditingEnabled, !session.isWaitingForRemoteBody,
                      !session.canAttemptRecovery else { return try await asFullNote() }
                do {
                    guard try await session.applyRemoteChanges(record) else { return false }
                } catch SyncError.localSaveRequired {
                    // The note was reloaded or stopped being editable meanwhile.
                    return try await asFullNote()
                }
                try await session.flush()
                checkLinks(in: [id])
                return true
            }
        }
        let applied: Bool? = try await withCatalogWrite {
            if try self.deletedIDs.contains(id) { return true }
            return try await self.noteStorage(id).applyChanges(record)
        }
        // Skipped like a full copy for a damaged note, so sync receives it
        // again once the note is readable.
        guard let applied else { throw NotebookReplicaError.noteUnavailable(id) }
        guard applied else { return false }
        searchBodyGeneration &+= 1
        checkLinks(in: [id])
        return true
    }

    /// Change records waiting for the changes they build on.
    private func heldChangesDirectory(for id: UUID) -> URL {
        directory.appending(path: "notes/\(id.uuidString)/changes")
    }

    /// The stored note with a change record's changes, or nil while the
    /// note or the changes it builds on aren't stored yet. Throws for a
    /// note file that can't be read, as for an unopened note.
    private func fullNote(from record: SyncRecord) async throws -> NoteSnapshot? {
        let id = record.snapshot.noteID
        switch await noteStorage(id).load() {
        case .current(let stored):
            return try await Self.applying(changes: record, to: stored)
        case .firstLaunch:
            return nil
        case .blocked(let failure) where failure.current == .absent && failure.previous == .absent:
            return nil
        case .recoveryRequired, .blocked:
            throw NotebookReplicaError.noteUnavailable(id)
        }
    }

    @concurrent nonisolated private static func applying(
        changes record: SyncRecord, to stored: NoteSnapshot
    ) async throws -> NoteSnapshot? {
        try NoteDocument.applying(changes: record, to: stored)
    }

    @concurrent nonisolated private static func hold(_ record: SyncRecord, in directory: URL) async throws {
        try SyncFileIO.replace(
            JSONEncoder().encode(record), at: directory.appending(path: "\(record.id).json"))
    }

    @concurrent nonisolated private static func heldChanges(in directory: URL) async -> [URL] {
        (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "json" }.sorted { $0.path < $1.path }) ?? []
    }

    /// Held change records that turned out damaged on disk, as paths in
    /// this notebook. Kept on disk until sync has started the replay that
    /// receives them again, so quitting in between doesn't lose them.
    var damagedHeldChanges: Set<String> {
        (try? JSONDecoder().decode(
            Set<String>.self, from: Data(contentsOf: damagedHeldChangesURL))) ?? []
    }

    /// Keeps a path whose file couldn't be removed, so a later replay
    /// tries again.
    func removeDamagedHeldChanges(_ paths: Set<String>) throws {
        let removed = paths.filter { path in
            let url = directory.appending(path: path)
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                return !FileManager.default.fileExists(atPath: url.path)
            }
            return true
        }
        try writeDamagedHeldChanges(damagedHeldChanges.subtracting(removed))
    }

    private var damagedHeldChangesURL: URL {
        directory.appending(path: "damaged-held-changes.json")
    }

    private func writeDamagedHeldChanges(_ paths: Set<String>) throws {
        if paths.isEmpty {
            try? FileManager.default.removeItem(at: damagedHeldChangesURL)
        } else {
            try SyncFileIO.replace(JSONEncoder().encode(paths), at: damagedHeldChangesURL)
        }
    }

    /// Applies held change records whose base has arrived since. One can
    /// unlock another, so this repeats until none applies.
    private func applyHeldChanges(for id: UUID) async throws {
        let folder = heldChangesDirectory(for: id)
        var files = await Self.heldChanges(in: folder)
        var progressed = true
        while progressed && !files.isEmpty {
            progressed = false
            for file in files {
                guard let data = try? Data(contentsOf: file),
                      let record = try? JSONDecoder().decode(SyncRecord.self, from: data),
                      record.isChanges, record.snapshot.noteID == id,
                      "\(record.id).json" == file.lastPathComponent,
                      (try? await Self.validate(record)) != nil else {
                    // Damaged on disk. Sync removes it once it has started
                    // the replay that receives the record again.
                    try writeDamagedHeldChanges(damagedHeldChanges.union([
                        "notes/\(id.uuidString)/changes/\(file.lastPathComponent)"]))
                    files.removeAll { $0 == file }
                    continue
                }
                // One held before a Replace join belongs to the notebook
                // that was replaced, and is dropped.
                if record.notebookID == catalog?.notebookID {
                    do {
                        guard try await applyChanges(record) else { continue }
                    } catch SyncError.invalidRecord {
                        // The record itself is damaged; a replay brings the same.
                    }
                }
                try? FileManager.default.removeItem(at: file)
                files.removeAll { $0 == file }
                progressed = true
            }
        }
    }

    private func applyNote(_ record: SyncRecord) async throws {
        let id = record.snapshot.noteID
        if let session = sessions[id] {
            if let load = sessionLoads[id] { await load.value }
            if try deletedIDs.contains(id) { return }
            // Opening may remove an unavailable session while the load above
            // suspends us. In that case, use the unopened-note writer below.
            if sessions[id] === session {
                if session.isWaitingForRemoteBody {
                    try await withCatalogWrite {
                        if session.isWaitingForRemoteBody {
                            try await session.installFirstRemoteBody(record.snapshot)
                        } else if session.isEditingEnabled {
                            // Another receiver installed the first body while
                            // we waited for the serialized writer.
                            try session.mergeRemote(record.snapshot)
                            try await session.flush()
                        } else {
                            throw NotebookReplicaError.noteUnavailable(id)
                        }
                    }
                } else if session.canAttemptRecovery {
                    // An open note that could not be loaded is repaired like
                    // an unopened one, then shown again.
                    let repaired = try await withCatalogWrite {
                        try await session.repair(from: record.snapshot) {
                            try await self.noteStorage(id).merge(record.snapshot)
                        }
                    }
                    guard repaired else { throw NotebookReplicaError.noteUnavailable(id) }
                    searchBodyGeneration &+= 1
                } else {
                    guard session.isEditingEnabled else {
                        throw NotebookReplicaError.noteUnavailable(id)
                    }
                    try await session.mergeRemoteInBackground(record.snapshot)
                    try await session.flush()
                }
                checkLinks(in: [id])
                return
            }
        }
        // Unopened note writes must not overlap an open/load or another
        // download. A single MainActor operation guard serializes this path;
        // the merge itself runs on the note's storage actor.
        try await withCatalogWrite {
            guard try await self.noteStorage(id).merge(record.snapshot) else {
                throw NotebookReplicaError.noteUnavailable(id)
            }
        }
        searchBodyGeneration &+= 1
        checkLinks(in: [id])
    }

    /// Flush editing sessions without starting a network exchange.
    public func flushOpenNotes() async throws {
        for session in Array(sessions.values) where session.isEditingEnabled {
            try await session.flush()
        }
    }

    func records(
        includeUnlisted: Bool = false,
        progress: (@MainActor @Sendable (Int, Int) -> Void)? = nil
    ) async throws -> [SyncRecord] {
        let scan = try await scanRecords(includeUnlisted: includeUnlisted, progress: progress)
        return includeUnlisted ? scan.all : scan.listed
    }

    /// One scan of the stored notes. `all` holds what
    /// `records(includeUnlisted:)` returns, and `listed` what `records()`
    /// returns from the same reads.
    func scanRecords(
        includeUnlisted: Bool,
        progress: (@MainActor @Sendable (Int, Int) -> Void)? = nil
    ) async throws -> (all: [SyncRecord], listed: [SyncRecord]) {
        await waitForWrites()
        try await withCatalogWrite {
            try await self.reconcileDeletionLedgerIntoCatalog()
        }
        guard let catalog else { throw NotebookReplicaError.notJoined }
        var brokenSessions: Set<UUID> = []
        for (id, session) in sessions where !(try deletedIDs.contains(id)) {
            if let load = sessionLoads[id] { await load.value }
            if session.isWaitingForRemoteBody { continue }
            // A note that needs recovery has nothing to save, and must not
            // keep every other note from syncing.
            if session.needsRecovery {
                brokenSessions.insert(id)
                continue
            }
            try await session.flush()
        }
        let deleted = try deletedIDs
        let listed = Set(try catalog.items().filter { $0.kind == .note }.map(\.id))
        var records: [SyncRecord] = []
        var unreadable = brokenSessions
        var nextCache: [UUID: NoteFileStorage.ValidatedSnapshot] = [:]
        var cachedBytes = 0
        let ids = try await Self.storedNoteIDs(in: directory).filter {
            !deleted.contains($0) && (includeUnlisted || listed.contains($0))
        }
        let total = ids.count + 1 // The catalog is appended after note bodies.
        let progressInterval = max(1, (total + 99) / 100)
        progress?(0, total)
        var loads: [ScannedNote] = []
        for (index, id) in ids.enumerated() {
            if index.isMultiple(of: Self.scanWindow) {
                loads = await scanWindow(
                    ids[index..<min(index + Self.scanWindow, ids.count)],
                    notebookID: catalog.notebookID)
            }
            let loaded = loads[index % Self.scanWindow]
            switch loaded.result {
            case .current(let snapshot):
                guard snapshot.noteID == id else { throw SyncError.identityConflict }
                // Its open editor could not load it, so received versions
                // cannot be applied either.
                if brokenSessions.contains(id) { break }
                records.append(loaded.record!)
                // Keep one bounded set of successfully decoded current files.
                // The next scan still reads bytes, even on a cache hit. Using
                // a stable subset avoids LRU thrashing on larger notebooks.
                let cost = snapshot.data.count + snapshot.heads.count * 128
                if let validated = loaded.validated, nextCache.count < 1_024,
                    cost <= 32 * 1_024 * 1_024 - cachedBytes
                {
                    nextCache[id] = validated
                    cachedBytes += cost
                }
            case .firstLaunch: break
            case .recoveryRequired, .blocked: unreadable.insert(id)
            }
            let completed = index + 1
            if completed == 1 || completed.isMultiple(of: progressInterval) {
                progress?(completed, total)
            }
        }
        // Bodies before metadata reduces missing-content intervals but the
        // receiver must remain correct for either arrival order.
        let catalogRecord = SyncRecord(catalog: catalogSnapshot!)
        var listedRecords = records.filter { listed.contains($0.snapshot.noteID) }
        listedRecords.append(catalogRecord)
        records.append(catalogRecord)
        recordReadCache = nextCache
        unreadableNoteIDs = unreadable
        progress?(total, total)
        return (records, listedRecords)
    }

    private struct ScannedNote: Sendable {
        let result: NoteLoadResult
        let validated: NoteFileStorage.ValidatedSnapshot?
        let record: SyncRecord?
    }

    /// Notes a scan reads at once. Each file has its own storage actor, so
    /// reading and hashing them in parallel leaves every result unchanged.
    private static let scanWindow = 16

    /// Loads these notes concurrently and returns them in the given order.
    private func scanWindow(
        _ ids: ArraySlice<UUID>, notebookID: UUID
    ) async -> [ScannedNote] {
        let jobs = ids.map { (noteStorage($0), recordReadCache[$0]) }
        return await withTaskGroup(of: (Int, ScannedNote).self) { group in
            for (offset, job) in jobs.enumerated() {
                group.addTask {
                    (offset, await Self.scan(job.0, reusing: job.1, notebookID: notebookID))
                }
            }
            var results = [ScannedNote?](repeating: nil, count: jobs.count)
            for await (offset, note) in group { results[offset] = note }
            return results.map { $0! }
        }
    }

    @concurrent nonisolated private static func scan(
        _ storage: NoteFileStorage,
        reusing previous: NoteFileStorage.ValidatedSnapshot?,
        notebookID: UUID
    ) async -> ScannedNote {
        let loaded = await storage.load(reusing: previous)
        var record: SyncRecord?
        if case .current(let snapshot) = loaded.result {
            record = SyncRecord(snapshot: snapshot, notebookID: notebookID)
        }
        return ScannedNote(result: loaded.result, validated: loaded.validated, record: record)
    }

    func containsHistory(
        _ checkpoints: [String: Set<String>],
        deleted: Set<UUID>,
        scanProgress: (@MainActor @Sendable (Int, Int) -> Void)? = nil,
        progress: (@MainActor @Sendable (Int, Int) -> Void)? = nil
    ) async throws -> Bool {
        try await checkHistory(
            checkpoints, deleted: deleted, scanProgress: scanProgress, progress: progress
        ).contains
    }

    /// `containsHistory`, plus the records its scan read.
    func checkHistory(
        _ checkpoints: [String: Set<String>],
        deleted: Set<UUID>,
        scanProgress: (@MainActor @Sendable (Int, Int) -> Void)? = nil,
        progress: (@MainActor @Sendable (Int, Int) -> Void)? = nil
    ) async throws -> (contains: Bool, scan: (all: [SyncRecord], listed: [SyncRecord])) {
        let scan = try await scanRecords(includeUnlisted: true, progress: scanProgress)
        let records = scan.all
        // This scan read every record's heads from its own bytes, and a
        // document's heads are part of its history. Only checkpoints that
        // differ from them need the full history.
        let heads = Dictionary(uniqueKeysWithValues: records.map {
            ($0.documentKey, $0.snapshot.heads)
        })
        var unmatched = checkpoints.filter { heads[$0.key] != $0.value }
        // A note this device saved since knows the versions its save
        // replaced, which usually include the checkpoint.
        let byKey = Dictionary(uniqueKeysWithValues: records.map { ($0.documentKey, $0) })
        for (key, checkpoint) in unmatched {
            guard let record = byKey[key], record.kind == .note,
                  await noteStorage(record.snapshot.noteID).knownHistory(
                      of: record.snapshot.data, contains: checkpoint) == true
            else { continue }
            unmatched[key] = nil
        }
        let contains = try await historyChecker.containsHistory(
            unmatched, records: records, deleted: deleted, progress: progress
        )
        return (contains, scan)
    }

    func rememberDeletions(_ ids: Set<UUID>) async throws {
        try await withCatalogWrite {
            guard let catalog = self.catalog else {
                self.rememberedDeletions.formUnion(ids)
                self.applyRememberedDeletions()
                return
            }
            self.rememberedDeletions = try self.deletionStorage.record(
                ids,
                notebookID: catalog.notebookID
            )
            self.applyRememberedDeletions()
            try await self.reconcileDeletionLedgerIntoCatalog()
            await self.drainDeletedSessions(self.rememberedDeletions)
            self.tryBestEffortDeletionCleanup()
        }
    }

    func noteStorage(_ id: UUID) -> NoteFileStorage {
        if let storage = noteFiles[id]?.storage { return storage }
        let files = noteFiles[id] ?? NoteFiles(
            directory: directory.appending(path: "notes/\(id.uuidString)"))
        let storage = NoteFileStorage(
            currentURL: files.currentURL, previousURL: files.previousURL)
        files.storage = storage
        noteFiles[id] = files
        return storage
    }

    private final class NoteFiles {
        let currentURL: URL
        let previousURL: URL
        weak var storage: NoteFileStorage?

        init(directory: URL) {
            let storage = NoteFileStorage(directory: directory)
            currentURL = storage.currentURL
            previousURL = storage.previousURL
        }
    }

    /// Notes the catalog lists, and how many of them have no local body.
    func catalogNoteCounts() async throws -> (listed: Int, withoutBody: Int) {
        guard let catalog else { throw NotebookReplicaError.notJoined }
        let listed = Set(try catalog.items().filter {
            $0.kind == .note && !$0.isPermanentlyDeleted
        }.map(\.id))
        let stored = try await Self.storedNoteIDs(in: directory)
        return (listed.count, listed.subtracting(stored).count)
    }

    /// The notes with a folder on disk, in the order of their UUID strings.
    @concurrent nonisolated private static func storedNoteIDs(
        in directory: URL
    ) async throws -> [UUID] {
        let url = directory.appending(path: "notes")
        do {
            return try FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: nil
            )
            .compactMap { UUID(uuidString: $0.lastPathComponent) }
            // Uppercase hex digits sort like the bytes they stand for, so
            // comparing bytes keeps the order without building strings.
            .sorted { lhs, rhs in
                withUnsafeBytes(of: lhs.uuid) { left in
                    withUnsafeBytes(of: rhs.uuid) { right in
                        left.lexicographicallyPrecedes(right)
                    }
                }
            }
        } catch CocoaError.fileReadNoSuchFile { return [] }
    }

    private func ensureAlive(_ id: UUID) throws {
        guard let catalog else { throw NotebookReplicaError.notJoined }
        guard try catalog.items().contains(where: { $0.id == id }) else {
            throw NotebookCatalogError.itemNotFound
        }
        if try deletedIDs.contains(id) { throw NotebookReplicaError.permanentlyDeleted(id) }
    }

    private func validate(
        _ plan: NotebookImportPlan,
        against catalog: NotebookCatalogDocument
    ) throws {
        guard Set(plan.entries.map(\.id)).count == plan.entries.count else {
            throw NotebookImportError.invalidPlan
        }
        let entries = Dictionary(uniqueKeysWithValues: plan.entries.map { ($0.id, $0) })
        for entry in plan.entries {
            do { try NotebookName.validate(entry.name) } catch {
                throw NotebookImportError.invalidPlan
            }
            guard entry.isWellFormed else { throw NotebookImportError.invalidPlan }
            if let parentID = entry.parentID {
                guard let parent = entries[parentID], parent.kind == .folder else {
                    throw NotebookImportError.invalidPlan
                }
            }
        }
        for entry in plan.entries {
            guard entry.createdAt.map({ $0.noteTimestamp != nil }) ?? true,
                entry.modifiedAt.map({ $0.noteTimestamp != nil }) ?? true
            else { throw NotebookImportError.invalidPlan }
            var seen = Set<UUID>()
            var parentID = entry.parentID
            while let id = parentID {
                guard seen.insert(id).inserted, id != entry.id,
                    let parent = entries[id]
                else { throw NotebookImportError.invalidPlan }
                parentID = parent.parentID
            }
        }
        let existing = Set(try catalog.items().map(\.id))
        if let conflict = plan.entries.first(where: { existing.contains($0.id) }) {
            throw NotebookImportError.identityConflict(conflict.id)
        }

    }

    private func validateJournal(
        _ journal: NotebookImportJournal
    ) throws -> [UUID: NoteSnapshot] {
        do {
            let placeholder = try NotebookCatalogDocument()
            try validate(journal.plan, against: placeholder)
        } catch {
            throw NotebookImportError.corruptJournal
        }
        var snapshots: [UUID: NoteSnapshot] = [:]
        for snapshot in journal.snapshots {
            guard snapshots.updateValue(snapshot, forKey: snapshot.noteID) == nil else {
                throw NotebookImportError.corruptJournal
            }
        }
        let noteEntries = journal.plan.entries.filter { $0.kind == .note }
        guard snapshots.count == journal.snapshots.count,
            Set(noteEntries.map(\.id)) == Set(snapshots.keys)
        else { throw NotebookImportError.corruptJournal }
        for entry in noteEntries {
            guard let stored = snapshots[entry.id],
                let document = try? NoteDocument(snapshot: stored),
                let text = try? document.text,
                let metadata = try? document.metadata,
                let expectedText = entry.text,
                text.utf8.elementsEqual(expectedText.utf8),
                metadata.createdAt == entry.createdAt?.noteTimestamp,
                metadata.modifiedAt == entry.modifiedAt?.noteTimestamp
            else { throw NotebookImportError.corruptJournal }
        }
        return snapshots
    }

    private func finishImport(_ journal: NotebookImportJournal) async throws {
        let snapshots = try validateJournal(journal)
        let latest = try await latestCatalogForImport()
        guard latest.notebookID == journal.notebookID else {
            throw NotebookImportError.notebookIdentityMismatch
        }
        let existing = Dictionary(uniqueKeysWithValues: try latest.items().map { ($0.id, $0) })
        let present = journal.plan.entries.filter { existing[$0.id] != nil }
        if !present.isEmpty {
            guard present.count == journal.plan.entries.count else {
                throw NotebookImportError.catalogConflict
            }
            for entry in journal.plan.entries {
                guard existing[entry.id]?.kind == entry.kind else {
                    throw NotebookImportError.identityConflict(entry.id)
                }
            }
            for entry in journal.plan.entries where entry.kind == .note {
                guard let item = existing[entry.id],
                    let staged = snapshots[entry.id]
                else { throw NotebookImportError.corruptJournal }
                if item.isPermanentlyDeleted { continue }
                if let session = sessions[entry.id] {
                    if let load = sessionLoads[entry.id] { await load.value }
                    guard session.isEditingEnabled else {
                        throw NotebookImportError.bodyConflict(entry.id)
                    }
                    try await session.flush()
                }
                try await verifyImportedBody(staged, id: entry.id)
            }
            try install(latest.snapshot())
            try importStorage.remove()
            hasPendingImport = false
            return
        }

        try validateImportDestination(journal.destinationParentID, in: latest)
        for entry in journal.plan.entries where entry.kind == .note {
            guard let staged = snapshots[entry.id] else {
                throw NotebookImportError.corruptJournal
            }
            let bodyStorage = noteStorage(entry.id)
            switch await bodyStorage.load() {
            case .firstLaunch:
                try importFaultInjector?(.beforeBody(entry.id))
                try await bodyStorage.save(staged)
                try importFaultInjector?(.bodySaved(entry.id))
            case .current(let current):
                try verifyImportedBody(current, contains: staged, id: entry.id)
            case .recoveryRequired, .blocked:
                throw NotebookImportError.bodyConflict(entry.id)
            }
        }

        // Files were copied in when the import was chosen.
        for entry in journal.plan.entries where entry.kind == .attachment {
            guard let descriptor = entry.attachment, attachments.contains(descriptor) else {
                throw NotebookImportError.corruptJournal
            }
        }
        let next = try latest.forkAddingImportEntries(
            journal.plan.entries, destinationParentID: journal.destinationParentID
        )
        try importFaultInjector?(.beforeCatalog)
        do {
            try await persistCatalog(next)
        } catch is NotebookCatalogStorageError {
            throw NotebookImportError.catalogConflict
        }
        try importFaultInjector?(.catalogSaved)
        try importStorage.remove()
        hasPendingImport = false
    }

    private func verifyImportedBody(
        _ staged: NoteSnapshot,
        id: UUID
    ) async throws {
        switch await noteStorage(id).load() {
        case .current(let current):
            try verifyImportedBody(current, contains: staged, id: id)
        case .firstLaunch, .recoveryRequired, .blocked:
            throw NotebookImportError.bodyConflict(id)
        }
    }

    private func verifyImportedBody(
        _ current: NoteSnapshot,
        contains staged: NoteSnapshot,
        id: UUID
    ) throws {
        guard current.noteID == id,
            let document = try? NoteDocument(snapshot: current),
            staged.heads.isSubset(of: document.historyHeads)
        else { throw NotebookImportError.bodyConflict(id) }
    }

    private func latestCatalogForImport() async throws -> NotebookCatalogDocument {
        guard let current = catalog else { throw NotebookReplicaError.notJoined }
        guard case .current(let snapshot) = await storage.load() else {
            throw NotebookImportError.catalogConflict
        }
        let latest = try NotebookCatalogDocument(snapshot: snapshot)
        guard current.notebookID == latest.notebookID,
            current.heads.isSubset(of: latest.historyHeads)
        else { throw NotebookImportError.catalogConflict }
        return latest
    }

    private func validateImportDestination(
        _ parentID: UUID?, in catalog: NotebookCatalogDocument
    ) throws {
        guard let parentID else { return }
        guard try catalog.placements().contains(where: {
            $0.item.id == parentID && $0.item.kind == .folder && !$0.isInTrash
                && !$0.item.isPermanentlyDeleted
        }) else { throw NotebookImportError.catalogConflict }
    }

    private func waitForWrites() async {
        while writingCatalog {
            await withCheckedContinuation { writeWaiters.append($0) }
        }
    }

    /// True inside a catalog write, so a nested write fails instead of
    /// waiting for itself.
    @TaskLocal private static var holdsCatalogWrite = false

    private func saveCatalog(_ next: NotebookCatalogDocument) async throws {
        try await withCatalogWrite { try await self.persistCatalog(next) }
    }

    /// Serializes catalog and unopened-note writes. Callers wait their turn,
    /// so a user edit during a sync download no longer fails as busy.
    private func withCatalogWrite<T>(
        _ operation: () async throws -> T
    ) async throws -> T {
        guard !Self.holdsCatalogWrite else { throw NotebookReplicaError.busy }
        guard !localEditsSuspended else { throw localEditSuspensionError }
        await waitForWrites()
        guard !localEditsSuspended else { throw localEditSuspensionError }
        writingCatalog = true
        defer {
            writingCatalog = false
            let waiters = writeWaiters
            writeWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
        return try await Self.$holdsCatalogWrite.withValue(true) {
            try await operation()
        }
    }

    // MARK: Link upkeep

    /// After a local move or rename, rewrites the links that reach the moved
    /// notes only through their former place, in every note, and the links
    /// inside the moved notes. It runs in the background; `linkUpdate`
    /// reports the result.
    private func updateLinks(after moved: Set<UUID>) {
        guard !moved.isEmpty, let pending = linkJournal?.pending else { return }
        if let request = Self.linkUpdateRequest {
            for id in moved { linkMoveRequests[id] = request }
            if linkUpdateResults[request] == nil { linkUpdateResults[request] = (0, []) }
        }
        checkLinks(in: pending)
    }

    /// The links a move or rename made under `request` updated, once its
    /// round of upkeep finished.
    public func linkUpdate(for request: UUID) -> NotebookLinkUpdate? {
        finishedLinkUpdates.last { $0.request == request }
    }

    /// Whether a move or rename made under `request` started link upkeep.
    public func isUpdatingLinks(for request: UUID) -> Bool {
        linkUpdateResults[request] != nil || linkUpdate(for: request) != nil
    }

    /// Records a local move before the catalog saves it, so a relaunch
    /// finishes the upkeep. If the save fails, the recorded places don't
    /// match the catalog and the entries are dropped.
    private func recordLocalMoves(
        _ moved: [(from: NotebookLinkLocation, to: NotebookLinkNote)],
        checking ids: some Sequence<UUID>, notebookID: UUID
    ) {
        var journal = linkJournal?.notebookID == notebookID ? linkJournal!
            : linkUpdateStorage.load(notebookID: notebookID)
        for (from, note) in moved {
            let to = note.location
            var charge = NotebookLinkCharge(
                location: to, renamed: from.name != to.name,
                moved: from.path != to.path || from.rootID != to.rootID
                    || from.rootPath != to.rootPath)
            // Changing again what this device changed before adds to it.
            if let earlier = journal.inCharge[note.id], earlier.location == from {
                charge.renamed = charge.renamed || earlier.renamed
                charge.moved = charge.moved || earlier.moved
            }
            journal.moving[note.id] = charge
        }
        journal.pending.formUnion(ids)
        linkMovesRecorded += 1
        linkJournal = journal
        try? linkUpdateStorage.save(journal)
    }

    /// The move didn't reach the catalog: this device isn't in charge of
    /// it, and checks no longer wait for it.
    private func dropFailedLocalMoves() {
        linkMovesInstalled = linkMovesRecorded
        guard linkJournal?.moving.isEmpty == false else { return }
        linkJournal?.moving = [:]
        if let linkJournal { try? linkUpdateStorage.save(linkJournal) }
    }

    /// A note this device moved stops being its job once another device
    /// moves it, or it leaves the notebook.
    private func releaseLinksMovedElsewhere(notebookID: UUID) {
        // Installs hold the catalog write, so every recorded move has been
        // installed or has failed by now.
        linkMovesInstalled = linkMovesRecorded
        if linkJournal?.notebookID != notebookID {
            linkJournal = linkUpdateStorage.load(notebookID: notebookID)
        }
        guard var journal = linkJournal,
              !journal.inCharge.isEmpty || !journal.moving.isEmpty else { return }
        let locations = Dictionary(uniqueKeysWithValues: linkTargets.map { ($0.id, $0.location) })
        var inCharge: [UUID: NotebookLinkCharge] = [:]
        for id in Set(journal.inCharge.keys).union(journal.moving.keys) {
            guard let current = locations[id] else { continue }
            inCharge[id] = journal.moving[id]?.kept(at: current)
                ?? journal.inCharge[id]?.kept(at: current)
        }
        journal.moving = [:]
        journal.inCharge = inCharge
        guard journal != linkJournal else { return }
        linkJournal = journal
        try? linkUpdateStorage.save(journal)
    }

    /// Queues notes for link upkeep. Notes received from other devices are
    /// checked too: for links this device is in charge of, and for the
    /// leftovers of two devices rewriting the same link.
    private func checkLinks(in ids: Set<UUID>) {
        linkUpdateQueue.formUnion(ids)
        guard linkUpdateRun == nil else { return }
        // Called inside a catalog write, the upkeep must not inherit it, or
        // its own writes would fail as nested.
        linkUpdateRun = Self.$holdsCatalogWrite.withValue(false) {
            Task { [weak self] in await self?.drainLinkUpdates() }
        }
    }

    /// Waits until queued link upkeep has finished.
    func linkUpdatesFinished() async {
        while let run = linkUpdateRun { await run.value }
    }

    private func drainLinkUpdates() async {
        var processed = 0
        var failed: Set<UUID> = []
        while let id = linkUpdateQueue.popFirst() {
            guard !localEditsSuspended, catalog != nil else {
                linkUpdateQueue.removeAll()
                break
            }
            do {
                let (changed, requests) = try await updateLinks(in: id)
                linkRetrying.remove(id)
                linkUpdateChanged = linkUpdateChanged || changed
                for request in requests.compactMap({ $0 }) where linkUpdateResults[request] != nil {
                    linkUpdateResults[request]!.links += 1
                    linkUpdateResults[request]!.notes.insert(id)
                }
            } catch {
                // Stays pending, and is tried again below.
                failed.insert(id)
                linkRetrying.insert(id)
                continue
            }
            processed += 1
            if processed.isMultiple(of: 100), let linkJournal {
                try? linkUpdateStorage.save(linkJournal)
            }
        }
        if let linkJournal { try? linkUpdateStorage.save(linkJournal) }
        linkUpdateRun = nil
        // While notes wait for another try, their links may still count,
        // also when a round for other notes ends meanwhile.
        if linkRetries >= 5 { linkRetrying.removeAll() }
        guard linkRetrying.isEmpty else {
            // Notes rewritten meanwhile sync now; the counts wait.
            if linkUpdateChanged {
                linkUpdateChanged = false
                linkUpdate = NotebookLinkUpdate(request: nil, links: 0, noteIDs: [])
            }
            if !linkUpdateQueue.isEmpty { checkLinks(in: []) }
            // Without new failures, a retry is already on its way.
            if !failed.isEmpty { retryLinkUpdates(failed) }
            return
        }
        let results = linkUpdateResults.map {
            NotebookLinkUpdate(request: $0.key, links: $0.value.links, noteIDs: $0.value.notes)
        }
        linkUpdateResults.removeAll()
        finishedLinkUpdates = Array((finishedLinkUpdates + results).suffix(20))
        if linkUpdateChanged || !results.isEmpty {
            linkUpdate = results.last ?? NotebookLinkUpdate(request: nil, links: 0, noteIDs: [])
        }
        linkUpdateChanged = false
        if !linkUpdateQueue.isEmpty { checkLinks(in: []) }
        retryLinkUpdates(failed)
    }

    /// A note that couldn't be checked, for example while a sync download
    /// held its file, is tried a few more times, then on the next launch.
    private func retryLinkUpdates(_ failed: Set<UUID>) {
        guard !failed.isEmpty else {
            if linkRetrying.isEmpty { linkRetries = 0 }
            return
        }
        guard linkRetries < 5 else {
            // Given up until the next launch, which starts with `pending`.
            linkRetries = 0
            return
        }
        linkRetries += 1
        let delay = Duration.seconds(1 << linkRetries)
        Task { [weak self] in
            try? await Task.sleep(for: delay)
            self?.checkLinks(in: failed)
        }
    }

    private var currentLinkLookup: (notes: [UUID: NotebookLinkNote],
                                    lookup: NotebookLinkResolver.Lookup) {
        if let linkLookup { return linkLookup }
        let notes = linkTargets
        let result = (Dictionary(uniqueKeysWithValues: notes.map { ($0.id, $0) }),
                      NotebookLinkResolver.Lookup(notes: notes))
        linkLookup = result
        return result
    }

    /// The request a link rewritten in `source` to reach `target` counts
    /// for: the one that moved its target, or else its source, while that
    /// request's round is still open.
    private func linkRequest(target: UUID, source: UUID) -> UUID? {
        [linkMoveRequests[target], linkMoveRequests[source]]
            .compactMap { $0 }.first { linkUpdateResults[$0] != nil }
    }

    /// Link upkeep for one note. An open note changes through its session,
    /// so the editor shows it; any other note changes in its file. A note
    /// whose text isn't here yet stays pending until it arrives. Returns
    /// the request each rewritten link counts for.
    private func updateLinks(in id: UUID) async throws -> (changed: Bool, requests: [UUID?]) {
        let generation = linkMovesRecorded
        let settled = linkMovesInstalled == generation
        func done() {
            if settled, linkMovesInstalled == generation, linkMovesRecorded == generation {
                linkJournal?.pending.remove(id)
            }
        }
        // Files hold no links; only links to them change.
        guard let target = currentLinkLookup.notes[id], !target.isFile else {
            done()
            return (false, [])
        }
        if let session = sessions[id] {
            if let load = sessionLoads[id] { await load.value }
            guard sessions[id] === session, session.isEditingEnabled else { return (false, []) }
            // The catalog may have changed while the session loaded.
            let (notes, lookup) = currentLinkLookup
            let inCharge = Set(linkJournal.map { Array($0.inCharge.keys) } ?? [])
            guard notes[id] != nil else {
                done()
                return (false, [])
            }
            let changed = try session.updateLinks { document in
                let result = try document.updateLinks(
                    noteID: id, notes: notes, lookup: lookup, inCharge: inCharge)
                linkUnsavedRequests[id, default: []] += result.targets.map {
                    linkRequest(target: $0, source: id)
                }
                return result.changed
            }
            // Done only once it's saved, also when an earlier try changed
            // the session but couldn't save it.
            try await session.flush()
            let requests = linkUnsavedRequests.removeValue(forKey: id) ?? []
            done()
            return (changed || !requests.isEmpty, requests)
        }
        let (notes, lookup) = currentLinkLookup
        let inCharge = Set(linkJournal.map { Array($0.inCharge.keys) } ?? [])
        // A first look without the write lock; most notes need nothing.
        guard case .current(let snapshot) = await noteStorage(id).load(),
              snapshot.noteID == id else { return (false, []) }
        guard try await Self.updatedLinks(
            in: snapshot, id: id, notes: notes, lookup: lookup, inCharge: inCharge) != nil
        else {
            done()
            return (false, [])
        }
        enum Locked { case opened, checked(changed: Bool, requests: [UUID?]) }
        let locked: Locked = try await withCatalogWrite {
            // The note may have opened, changed or gone meanwhile.
            guard self.sessions[id] == nil else { return .opened }
            let (notes, lookup) = self.currentLinkLookup
            let inCharge = Set(self.linkJournal.map { Array($0.inCharge.keys) } ?? [])
            guard notes[id] != nil else { return .checked(changed: false, requests: []) }
            // It was readable a moment ago; a failure now is tried again.
            guard case .current(let snapshot) = await self.noteStorage(id).load(),
                  snapshot.noteID == id else { throw NotebookReplicaError.noteUnavailable(id) }
            guard let updated = try await Self.updatedLinks(
                in: snapshot, id: id, notes: notes, lookup: lookup, inCharge: inCharge)
            else { return .checked(changed: false, requests: []) }
            guard try await self.noteStorage(id).merge(updated.snapshot) else {
                throw NotebookReplicaError.noteUnavailable(id)
            }
            self.searchBodyGeneration &+= 1
            return .checked(changed: true, requests: updated.targets.map {
                self.linkRequest(target: $0, source: id)
            })
        }
        switch locked {
        case .opened:
            // Go through its session instead.
            linkUpdateQueue.insert(id)
            return (false, [])
        case .checked(let changed, let requests):
            done()
            return (changed, requests)
        }
    }

    @concurrent nonisolated private static func updatedLinks(
        in snapshot: NoteSnapshot, id: UUID, notes: [UUID: NotebookLinkNote],
        lookup: NotebookLinkResolver.Lookup, inCharge: Set<UUID>
    ) async throws -> (snapshot: NoteSnapshot, targets: [UUID])? {
        let document = try NoteDocument(snapshot: snapshot)
        let result = try document.updateLinks(
            noteID: id, notes: notes, lookup: lookup, inCharge: inCharge)
        return result.changed ? (document.snapshot(), result.targets) : nil
    }

    /// Returns the notes whose place changed.
    @discardableResult
    private func persistCatalog(
        _ next: NotebookCatalogDocument, local: Bool = false
    ) async throws -> Set<UUID> {
        try await catalogWriteSuspension?()
        guard !localEditsSuspended else { throw NotebookReplicaError.resetPending }
        let represented = Set(try next.items().map(\.id))
        let alreadyDeleted = Set(try next.items().filter(\.isPermanentlyDeleted).map(\.id))
        let missing = rememberedDeletions.intersection(represented).subtracting(alreadyDeleted)
        if !missing.isEmpty { try next.markPermanentlyDeleted(missing) }
        let durableIDs = Set(try next.items()
            .filter(\.isPermanentlyDeleted).map(\.id))
        rememberedDeletions = try deletionStorage.record(
            rememberedDeletions.union(durableIDs),
            notebookID: next.notebookID
        )
        let nextLinkNotes = Dictionary(uniqueKeysWithValues:
            Self.linkTargets(in: try next.placements()).map { ($0.id, $0) })
        let changedLocations = linkTargets.filter { previous in
            guard let current = nextLinkNotes[previous.id] else { return false }
            return previous.location != current.location
        }
        // Keep old locations beside the structural change in the same CRDT
        // document and durable save, so old links keep working. Link upkeep
        // rewrites them in note bodies afterwards.
        try next.recordLinkLocations(changedLocations)
        let recorded = local && !changedLocations.isEmpty
        if recorded {
            // Any note may link to a moved one.
            recordLocalMoves(changedLocations.compactMap { previous in
                nextLinkNotes[previous.id].map { (previous.location, $0) }
            }, checking: nextLinkNotes.values.filter { !$0.isFile }.map(\.id),
               notebookID: next.notebookID)
        }
        do {
            try linkLocationFaultInjector?(.beforeCatalogSave)
            let snapshot = next.snapshot()
            try await storage.save(snapshot)
            guard !localEditsSuspended else { throw NotebookReplicaError.resetPending }
            try install(snapshot, using: next)
        } catch {
            if recorded { dropFailedLocalMoves() }
            throw error
        }
        try linkLocationFaultInjector?(.catalogSaved)
        return Set(changedLocations.map(\.id))
    }

    private func install(_ snapshot: NotebookCatalogSnapshot) throws {
        let document = try NotebookCatalogDocument(snapshot: snapshot)
        try install(snapshot, using: document)
    }

    private func install(
        _ snapshot: NotebookCatalogSnapshot,
        using document: NotebookCatalogDocument
    ) throws {
        guard document.notebookID == snapshot.notebookID,
            document.heads == snapshot.heads else {
            throw NotebookCatalogError.identityMismatch
        }
        // Any metadata change or recovery requires full acceptance again.
        acceptedCatalog = nil
        let nextPlacements = try document.placements().filter {
            !rememberedDeletions.contains($0.item.id)
        }
        catalog = document
        catalogSnapshot = snapshot
        linkLocationHistory = try document.historicalLinkLocations()
        linkLookup = nil
        placements = nextPlacements
        let templateMetadata = try document.templateMetadata()
        let templateProjection = templateMetadata.projection(nextPlacements)
        templateSources = templateProjection.sources
        templates = templateProjection.templates
        storedTemplateSettings = templateMetadata.settings
        let snippetMetadata = try document.snippetMetadata()
        let snippetProjection = snippetMetadata.projection(nextPlacements)
        snippetSources = snippetProjection.sources
        snippets = snippetProjection.snippets
        storedSnippetSourceIDs = snippetMetadata.sources
        let notes = Set(nextPlacements.lazy.filter { $0.item.kind == .note }.map(\.item.id))
        timeCalculatorNoteIDs = try document.timeCalculatorNoteIDs().intersection(notes)
        let textRuleMetadata = try document.textRuleMetadata()
        if textRules != textRuleMetadata.rules { textRules = textRuleMetadata.rules }
        retiredCalculatorNotes = notes.intersection(textRuleMetadata.retiredCalculatorNotes)
        inheritedCalculatorNotes = notes.intersection(textRuleMetadata.calculatorOwners.keys)
        let textRuleNotes = textRuleMetadata.notes.mapValues {
            $0.filter { notes.contains($0.key) }
        }
        if self.textRuleNotes != textRuleNotes { self.textRuleNotes = textRuleNotes }
        defaultNewNoteParentID = try document.defaultNewNoteParentID()
        try updateRecentProjection(from: document, placements: nextPlacements)
        searchBodyGeneration &+= 1
        for id in try deletedIDs { sessions[id]?.markPermanentlyDeleted() }
        releaseLinksMovedElsewhere(notebookID: document.notebookID)
    }

    private var localEditSuspensionError: any Error {
        offlineJoinNeedsRestart ? NotebookOfflineJoinError.needsRestart : NotebookReplicaError.resetPending
    }

    private func updateRecentProjection(
        from document: NotebookCatalogDocument,
        placements: [NotebookPlacement]
    ) throws {
        let states = try document.recentStates()
        hiddenRecentNoteIDs = Set(states.compactMap { $0.value.hidden ? $0.key : nil })
        let active = Set(placements.filter {
            $0.item.kind == .note && !$0.isInTrash && !$0.item.isPermanentlyDeleted
                && !hiddenRecentNoteIDs.contains($0.item.id)
        }.map { $0.item.id })
        typealias Entry = (UUID, NotebookCatalogDocument.RecentState)
        func activityAscending(_ left: Entry, _ right: Entry) -> Bool {
            let lhs = left.1.activityOrder ?? 0, rhs = right.1.activityOrder ?? 0
            if lhs != rhs { return lhs < rhs }
            return (left.1.activityActionID?.uuidString ?? "", left.0.uuidString)
                < (right.1.activityActionID?.uuidString ?? "", right.0.uuidString)
        }
        let pinned = active.compactMap { id -> Entry? in
            guard let state = states[id], state.pinned else { return nil }
            return (id, state)
        }.sorted {
            let lhs = $0.1.pinOrder ?? 0, rhs = $1.1.pinOrder ?? 0
            if lhs != rhs { return lhs < rhs }
            return ($0.1.pinActionID?.uuidString ?? "", $0.0.uuidString)
                < ($1.1.pinActionID?.uuidString ?? "", $1.0.uuidString)
        }
        let activity = active.compactMap { id -> Entry? in
            guard let state = states[id], state.activityOrder != nil else { return nil }
            return (id, state)
        }
        let ordinary = activity.filter { !$0.1.pinned }.sorted { activityAscending($1, $0) }
        latestRecentActivityID = activity.max(by: activityAscending)?.0
        pinnedRecentCount = pinned.count
        allRecentNotes = pinned.map { NotebookRecentNote(id: $0.0, isPinned: true) }
            + ordinary.map {
                NotebookRecentNote(id: $0.0, isPinned: false)
            }
        // Concurrent pins can exceed the local pin limit and must all remain
        // visible. Ordinary notes fill the remaining compact slots.
        recentNotes = Array(allRecentNotes.prefix(max(5, pinned.count)))
    }

    private func applyRememberedDeletions() {
        for id in rememberedDeletions { sessions[id]?.markPermanentlyDeleted() }
        placements.removeAll { rememberedDeletions.contains($0.item.id) }
        // Refresh even if recording the catalog marker subsequently fails.
        // Removing a registered ancestor also removes its inherited templates.
        let metadata = NotebookTemplateMetadata(
            sources: Set(templateSources.map(\.id)), settings: storedTemplateSettings)
        let projection = metadata.projection(placements)
        templateSources = projection.sources
        templates = projection.templates
        let snippetsProjection = NotebookSnippetMetadata(
            sources: storedSnippetSourceIDs).projection(placements)
        snippetSources = snippetsProjection.sources
        snippets = snippetsProjection.snippets
        timeCalculatorNoteIDs.subtract(rememberedDeletions)
        retiredCalculatorNotes.subtract(rememberedDeletions)
        inheritedCalculatorNotes.subtract(rememberedDeletions)
        textRuleNotes = textRuleNotes.mapValues { $0.filter { !rememberedDeletions.contains($0.key) } }
        searchBodyGeneration &+= 1
    }

    private func drainDeletedSessions(_ ids: Set<UUID>) async {
        for id in ids.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let session = sessions[id] else { continue }
            session.markPermanentlyDeleted()
            if let load = sessionLoads[id] { await load.value }
            session.markPermanentlyDeleted()
            await session.waitForPendingSave()
            session.discardPermanentlyDeletedContent()
        }
    }

    private func tryBestEffortDeletionCleanup() {
        do {
            try performDeletionCleanup()
            deletionCleanupErrorMessage = nil
        } catch {
            deletionCleanupErrorMessage = Self.message(for: error)
        }
    }

    private func performDeletionCleanup() throws {
        guard !rememberedDeletions.isEmpty,
            let notebookID = catalog?.notebookID
        else { return }
        try deletionStorage.cleanupNoteDirectories(
            rememberedDeletions,
            afterStage: { try deletionFaultInjector?($0) }
        )
        // One listing instead of a call per deleted item, most of which are
        // notes. A file that can't be removed doesn't stop the rest; its
        // error is reported once the other steps ran.
        var attachmentFailure: (any Error)?
        var names: [String] = []
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: attachments.directory.path)
        } catch CocoaError.fileReadNoSuchFile {
            // No file was ever stored.
        } catch {
            attachmentFailure = error
        }
        let stored = Set(names.compactMap(UUID.init(uuidString:)))
        for id in stored.intersection(rememberedDeletions) {
            do { try attachments.remove(id) } catch { attachmentFailure = attachmentFailure ?? error }
        }
        let previews = Set(((try? FileManager.default.contentsOfDirectory(
            atPath: attachmentPreviewDirectory.path)) ?? []).compactMap(UUID.init(uuidString:)))
        for id in previews.intersection(rememberedDeletions) {
            try? FileManager.default.removeItem(
                at: attachmentPreviewDirectory.appending(path: id.uuidString))
        }
        for id in rememberedDeletions {
            sessions[id] = nil
            sessionLoads[id] = nil
            recordReadCache[id] = nil
        }
        try importStorage.scrub(
            deletedIDs: rememberedDeletions,
            notebookID: notebookID
        )
        hasPendingImport = importStorage.hasPendingImport
        try NotebookSyncCoordinator.removeLegacyProposalBody(in: directory)
        try deletionFaultInjector?(.importJournalsScrubbed)
        if let attachmentFailure { throw attachmentFailure }
    }

    private func reconcileDeletionLedgerIntoCatalog() async throws {
        guard let catalog else { throw NotebookReplicaError.notJoined }
        let represented = Set(try catalog.items().map(\.id))
        let deleted = Set(try catalog.items()
            .filter(\.isPermanentlyDeleted).map(\.id))
        let missing = rememberedDeletions.intersection(represented)
            .subtracting(deleted)
        if !missing.isEmpty { try await persistCatalog(catalog.fork()) }
    }

    private static func message(for error: Error) -> String {
        let message = error.localizedDescription.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        return message.isEmpty ? String(describing: error) : message
    }

    private static func searchTitle(from filename: String) -> String {
        let lowercase = filename.lowercased(with: Locale(identifier: "en_US_POSIX"))
        let extensionLength: Int
        if lowercase.hasSuffix(".markdown") {
            extensionLength = 9
        } else if lowercase.hasSuffix(".md") {
            extensionLength = 3
        } else {
            return filename
        }
        let stem = String(filename.dropLast(extensionLength))
        return stem.isEmpty ? filename : stem
    }

    private static func searchPath(
        for placement: NotebookPlacement,
        in placements: [UUID: NotebookPlacement]
    ) -> String {
        var names: [String] = []
        var parentID = placement.parentID
        var visited: Set<UUID> = []
        while let id = parentID, visited.insert(id).inserted,
              let parent = placements[id] {
            names.append(parent.displayName)
            parentID = parent.parentID
        }
        return names.reversed().joined(separator: "/")
    }

    private static func linkPath(
        for placement: NotebookPlacement,
        in placements: [UUID: NotebookPlacement]
    ) -> String {
        var names: [String] = []
        var parentID = placement.parentID
        var visited: Set<UUID> = []
        while let id = parentID, visited.insert(id).inserted,
              let parent = placements[id] {
            names.append(parent.displayName)
            parentID = parent.parentID
        }
        return names.reversed().joined(separator: "/")
    }

    private static func linkFullPath(
        for placement: NotebookPlacement,
        in placements: [UUID: NotebookPlacement]
    ) -> String {
        let path = linkPath(for: placement, in: placements)
        return path.isEmpty ? placement.displayName : path + "/" + placement.displayName
    }
}

struct ExistingNotebookNoteStorage: NoteStorage {
    let expectedID: UUID
    let base: NoteFileStorage
    func load() async -> NoteLoadResult {
        let loaded = await base.load()
        switch loaded {
        case .firstLaunch:
            return .blocked(NoteLoadFailure(current: .absent, previous: .absent))
        case .current(let snapshot) where snapshot.noteID != expectedID:
            return .blocked(NoteLoadFailure(current: .corrupt, previous: .absent))
        case .recoveryRequired(let recovery) where recovery.previous.noteID != expectedID:
            return .blocked(
                NoteLoadFailure(current: recovery.currentFailure, previous: .corrupt))
        default:
            return loaded
        }
    }
    func save(_ snapshot: NoteSnapshot) async throws {
        guard snapshot.noteID == expectedID else {
            throw NoteFileStorageError.noteIdentityMismatch
        }
        try await base.save(snapshot)
    }
    func recover(_ recovery: NoteRecovery) async throws -> NoteSnapshot {
        guard recovery.previous.noteID == expectedID else {
            throw NoteFileStorageError.noteIdentityMismatch
        }
        let snapshot = try await base.recover(recovery)
        guard snapshot.noteID == expectedID else {
            throw NoteFileStorageError.noteIdentityMismatch
        }
        return snapshot
    }
}

private extension NoteSession {
    var needsRecovery: Bool {
        if isWaitingForRemoteBody { return false }
        return switch status {
        case .recoveryRequired, .blocked, .loadFailed: true
        default: false
        }
    }
}

extension SyncRecord {
    var documentKey: String { "\(kind.rawValue):\(snapshot.noteID.uuidString)" }
}
