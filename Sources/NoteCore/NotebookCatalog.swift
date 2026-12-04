import Automerge
import CryptoKit
import Foundation
import Synchronization

public enum NotebookItemKind: String, Codable, Sendable {
    /// A file kept beside the notes, such as a PDF. Catalog format 2.
    case note, folder, attachment
}

public struct NotebookCatalogSnapshot: Equatable, Sendable {
    public let data: Data
    public let heads: Set<String>
    public let notebookID: UUID

    public init(data: Data, heads: Set<String>, notebookID: UUID) {
        self.data = data
        self.heads = heads
        self.notebookID = notebookID
    }
}

public enum NotebookCatalogError: Error, Equatable {
    case invalidDocument
    case unsupportedSchemaVersion
    case identityMismatch
    case disconnectedHistory
    case duplicateIdentity
    case itemNotFound
    case invalidParent
    case folderCycle
    case invalidOrder
    case orderSpaceExhausted
}

public enum NotebookPlacementIssue: String, Sendable {
    case missingParent, cycleRecovered, nameCollision
    case concurrentRename, concurrentMove, concurrentReorder
}

public struct NotebookItem: Equatable, Sendable {
    public let id: UUID
    public let kind: NotebookItemKind
    /// The winning stored name, preserved independently from collision display.
    public let name: String
    public let parentID: UUID?
    public let orderKey: NotebookOrderKey?
    public let isTrashed: Bool
    public let isPermanentlyDeleted: Bool
    /// Origin scope for links imported together. Absent on pre-link catalogs.
    public let importRootID: UUID?
    /// The bytes an attachment holds; nil for notes and folders.
    public var attachment: NotebookAttachmentContent? = nil
}

public struct NotebookPlacement: Equatable, Sendable {
    public let item: NotebookItem
    /// Parent within the same active/Trash tree. Stored ancestry remains on item.
    public let parentID: UUID?
    public let displayName: String
    public let isInTrash: Bool
    public let issues: Set<NotebookPlacementIssue>
    /// What the item's conflicts hold besides what it shows.
    public var alternatives = NotebookItemAlternatives()
}

/// Names and folders an item holds when edits on two devices disagree, so
/// someone can choose one. Empty unless the item has that conflict.
public struct NotebookItemAlternatives: Equatable, Sendable {
    /// Every name, sorted, when there is more than one.
    public var names: [String] = []
    /// Every stored parent, top level first, when there is more than one.
    public var parentIDs: [UUID?] = []
}

enum NotebookLegacyMigration: Equatable {
    case pending
    case copying(noteID: UUID, heads: Set<String>)
    case empty
    case note(noteID: UUID, heads: Set<String>)
}

private struct NotebookLegacyMigrationReceipt: Codable {
    enum State: String, Codable {
        case copying, note
    }

    let state: State
    let noteID: UUID
    let heads: [String]
}

/// The catalog owns metadata only. Note bodies retain their existing documents.
/// Structural conflicts materialize without replacing note text. Observed
/// earlier link locations accumulate as immutable metadata aliases; merges
/// retain their stable IDs even when an incoming name or parent loses.
final class NotebookCatalogDocument {
    /// Flat root registers avoid conflicting creation of an optional map on
    /// two devices upgrading the same catalog independently.
    private enum RecentField: String { case pin, activity }
    private struct RecentAction {
        let verb: String
        let sequence: UInt64
        let id: UUID
        var token: String { "\(verb):\(sequence):\(id.uuidString)" }
    }
    struct RecentState {
        let hidden: Bool
        let pinned: Bool
        let pinOrder: UInt64?
        let pinActionID: UUID?
        let activityOrder: UInt64?
        let activityActionID: UUID?
    }
    private struct RecentCache {
        var heads: Set<ChangeHash>
        var states: [UUID: RecentState] = [:]
        var maxPinSequence: UInt64 = 0
        var maxActivitySequence: UInt64 = 0
    }
    private var recentCache: RecentCache?
    private(set) var recentStatesDecodeCount = 0
    private let document: Document
    private var itemsObject: ObjId
    private typealias ItemEntry = (
        item: NotebookItem,
        issues: Set<NotebookPlacementIssue>,
        alternatives: NotebookItemAlternatives
    )
    private struct ItemsCache {
        var heads: Set<ChangeHash>
        var entries: [ItemEntry]
        /// Items with several copies or a field with several values. A
        /// diff leaves out values that lose, but reading an item looks at
        /// every value, so these are read on every update.
        var conflictedKeys: Set<String>
    }
    private var itemsCache: ItemsCache?
    /// Items of the catalogs this process validated last, by their exact
    /// bytes. One load validates the same file several times: reading it,
    /// installing it and checking sync history. Equal bytes always decode
    /// to equal items, so a match skips reading them item by item.
    private struct ValidatedBytes: Sendable {
        let data: Data
        let entries: [ItemEntry]
        let conflictedKeys: Set<String>
    }
    private static let validatedBytes = Mutex<[ValidatedBytes]>([])
    private static let validatedBytesLimit = 3
    /// Larger catalogs aren't kept, which bounds the memory held to 24 MiB.
    private static let validatedBytesMaximum = 8 * 1_024 * 1_024
    /// Tests that bound full reads start without remembered catalogs.
    static func forgetValidatedBytes() {
        validatedBytes.withLock { $0.removeAll() }
    }
    private(set) var readItemsDecodeCount = 0
    private(set) var readItemsUpdateCount = 0
    /// Full item decodes across all catalogs, so tests can bound how often
    /// one sync step reads the whole catalog.
    static let itemDecodes = Atomic<Int>(0)
    /// The part of `itemDecodes` that ran on the main thread.
    static let mainThreadItemDecodes = Atomic<Int>(0)
    private var linkLocationsCache: (
        heads: Set<ChangeHash>, locations: [UUID: [NotebookLinkLocation]]
    )?
    private(set) var historicalLinkLocationsDecodeCount = 0
    let notebookID: UUID

    var heads: Set<String> {
        Set(document.heads().map(\.hex))
    }

    var historyHeads: Set<String> {
        Set(document.getHistory().map(\.hex))
    }

    var historyHashes: Set<ChangeHash> {
        Set(document.getHistory())
    }

    init(notebookID: UUID = UUID()) throws {
        let document = Document(textEncoding: .unicodeScalar)
        try document.put(obj: .ROOT, key: "kind", value: .String("notebookCatalog"))
        try document.put(obj: .ROOT, key: "schemaVersion", value: .Uint(1))
        try document.put(obj: .ROOT, key: "notebookID", value: .String(notebookID.uuidString))
        itemsObject = try document.putObject(obj: .ROOT, key: "items", ty: .Map)
        self.document = document
        self.notebookID = notebookID
    }

    convenience init(snapshot: NotebookCatalogSnapshot, forSync: Bool = false) throws {
        let document = try Document(snapshot.data)
        if forSync { try NotebookSyncFormat.validateIdentity(of: document, snapshot: snapshot) }
        try self.init(validating: document, data: snapshot.data, forSync: forSync)
        guard notebookID == snapshot.notebookID, heads == snapshot.heads else {
            throw NotebookCatalogError.identityMismatch
        }
    }

    convenience init(serializedData: Data, forSync: Bool = false) throws {
        try self.init(
            validating: Document(serializedData), data: serializedData, forSync: forSync)
    }

    private init(validating document: Document, data: Data, forSync: Bool = false) throws {
        if forSync {
            try NotebookSyncFormat.requireSupported(NotebookSyncFormat.version(of: document))
        }
        let root = try Self.validatedRoot(of: document)
        self.document = document
        self.itemsObject = root.items
        self.notebookID = root.notebookID
        let validated = Self.validatedBytes.withLock { list in
            list.first { $0.data == data }
        }
        if let validated {
            itemsCache = ItemsCache(
                heads: Set(document.heads()), entries: validated.entries,
                conflictedKeys: validated.conflictedKeys)
        }
        try validateContents()
        guard validated == nil, let cache = itemsCache,
              data.count <= Self.validatedBytesMaximum
        else { return }
        let entry = ValidatedBytes(
            data: data, entries: cache.entries, conflictedKeys: cache.conflictedKeys)
        Self.validatedBytes.withLock { list in
            list.insert(entry, at: 0)
            if list.count > Self.validatedBytesLimit { list.removeLast() }
        }
    }

    /// Runs the checks of a full load on this catalog, reading through its
    /// caches, so a changed branch is checked without reading every item.
    func validate() throws {
        let root = try Self.validatedRoot(of: document)
        guard root.notebookID == notebookID else {
            throw NotebookCatalogError.invalidDocument
        }
        // Read the map a full load would read. Its ID can be encoded
        // differently after a merge, and replacing it forces a full read.
        itemsObject = root.items
        try validateContents()
    }

    private static func validatedRoot(
        of document: Document
    ) throws -> (notebookID: UUID, items: ObjId) {
        // Two devices can raise the version at once; every value counts.
        let versions = try document.getAll(obj: .ROOT, key: "schemaVersion")
        guard !versions.isEmpty, versions.allSatisfy({ value in
            guard case .Scalar(.Uint(let version)) = value else { return false }
            return (1...NotebookSyncFormat.supportedVersion).contains(version)
        }) else {
            throw NotebookCatalogError.unsupportedSchemaVersion
        }
        guard try document.getAll(obj: .ROOT, key: "kind") == [.Scalar(.String("notebookCatalog"))],
            case .Scalar(.String(let identity)) = try document.get(obj: .ROOT, key: "notebookID"),
            let notebookID = UUID(uuidString: identity),
            try document.getAll(obj: .ROOT, key: "notebookID").count == 1,
            case .Object(let items, .Map) = try document.get(obj: .ROOT, key: "items"),
            try document.getAll(obj: .ROOT, key: "items").count == 1
        else {
            throw NotebookCatalogError.invalidDocument
        }
        return (notebookID, items)
    }

    private func validateContents() throws {
        _ = try readItems()
        _ = try configuredNewNoteParentID()
        _ = try recentStates()
        _ = try legacyMigration()
        _ = try historicalLinkLocations()
        _ = try templateMetadata()
        _ = try snippetMetadata()
        _ = try timeCalculatorNoteIDs()
        _ = try encryptionMetadata()
    }

    /// A fork owns a distinct Automerge document but initially has the same
    /// validated content. Carry derived values only when their source heads
    /// still match that content.
    private init(forking document: Document, from source: NotebookCatalogDocument) {
        self.document = document
        itemsObject = source.itemsObject
        notebookID = source.notebookID
        reuseCaches(of: source)
    }

    private func reuseCaches(of source: NotebookCatalogDocument) {
        let heads = Set(document.heads())
        guard Set(source.document.heads()) == heads else { return }
        if let cache = source.itemsCache, cache.heads == heads {
            itemsCache = cache
        }
        if let cache = source.recentCache, cache.heads == heads {
            recentCache = cache
        }
        if let cache = source.linkLocationsCache, cache.heads == heads {
            linkLocationsCache = cache
        }
    }

    /// Optional flat registers are readable by older catalogs and merge
    /// independently when devices configure different sources or fields.
    func templateMetadata() throws -> NotebookTemplateMetadata {
        var result = NotebookTemplateMetadata()
        for key in document.keys(obj: .ROOT).sorted() where key.hasPrefix("template.") {
            let parts = key.split(separator: ".")
            guard parts.count == 3,
                  let id = UUID(uuidString: String(parts[2])),
                  id.uuidString == parts[2] else {
                throw NotebookCatalogError.invalidDocument
            }
            let field = String(parts[1])
            for value in try document.getAll(obj: .ROOT, key: key) {
                switch (field, value) {
                case ("source", .Scalar(.Boolean)): break
                case ("destination", .Scalar(.Null)), ("filename", .Scalar(.Null)): break
                case ("destination", .Scalar(.String(let value)))
                    where value == "root" || UUID(uuidString: value)?.uuidString == value: break
                case ("filename", .Scalar(.String(let pattern))):
                    do {
                        _ = try NotebookTemplateFilename.preview(
                            pattern: pattern, templateName: "a.md")
                    } catch { throw NotebookCatalogError.invalidDocument }
                default: throw NotebookCatalogError.invalidDocument
                }
            }
            let winner = try document.get(obj: .ROOT, key: key)
            var settings = result.settings[id] ?? NotebookTemplateSettings()
            switch (field, winner) {
            case ("source", .Scalar(.Boolean(true))): result.sources.insert(id)
            case ("destination", .Scalar(.String("root"))): settings.destination = .root
            case ("destination", .Scalar(.String(let value))):
                settings.destination = .folder(UUID(uuidString: value)!)
            case ("filename", .Scalar(.String(let pattern))): settings.filenamePattern = pattern
            default: break
            }
            result.settings[id] = settings
        }
        return result
    }

    func setTemplateSource(_ id: UUID, enabled: Bool) throws {
        guard try placements().contains(where: {
            $0.item.id == id && !$0.isInTrash && !$0.item.isPermanentlyDeleted
        }) else { throw NotebookTemplateError.sourceUnavailable }
        try document.put(obj: .ROOT, key: "template.source.\(id.uuidString)",
                         value: .Boolean(enabled))
    }

    func snippetMetadata() throws -> NotebookSnippetMetadata {
        var result = NotebookSnippetMetadata()
        for key in document.keys(obj: .ROOT).sorted() where key.hasPrefix("snippet.") {
            let parts = key.split(separator: ".")
            guard parts.count == 3, parts[1] == "source",
                  let id = UUID(uuidString: String(parts[2])),
                  id.uuidString == parts[2] else {
                throw NotebookCatalogError.invalidDocument
            }
            for value in try document.getAll(obj: .ROOT, key: key) {
                guard case .Scalar(.Boolean) = value else {
                    throw NotebookCatalogError.invalidDocument
                }
            }
            if try document.get(obj: .ROOT, key: key) == .Scalar(.Boolean(true)) {
                result.sources.insert(id)
            }
        }
        return result
    }

    func setSnippetSource(_ id: UUID, enabled: Bool) throws {
        guard try placements().contains(where: {
            $0.item.id == id && !$0.isInTrash && !$0.item.isPermanentlyDeleted
        }) else { throw NotebookSnippetError.sourceUnavailable }
        try document.put(obj: .ROOT, key: "snippet.source.\(id.uuidString)",
                         value: .Boolean(enabled))
    }

    /// Notes that show time calculator results. Each note is its own flat
    /// register, so devices that turn on different notes merge cleanly.
    func timeCalculatorNoteIDs() throws -> Set<UUID> {
        var result: Set<UUID> = []
        for key in document.keys(obj: .ROOT) where key.hasPrefix("timeCalculator.") {
            let parts = key.split(separator: ".")
            guard parts.count == 2,
                  let id = UUID(uuidString: String(parts[1])),
                  id.uuidString == parts[1] else {
                throw NotebookCatalogError.invalidDocument
            }
            for value in try document.getAll(obj: .ROOT, key: key) {
                guard case .Scalar(.Boolean) = value else {
                    throw NotebookCatalogError.invalidDocument
                }
            }
            if try document.get(obj: .ROOT, key: key) == .Scalar(.Boolean(true)) {
                result.insert(id)
            }
        }
        return result
    }

    func setTimeCalculator(_ id: UUID, enabled: Bool) throws {
        guard try placements().contains(where: {
            $0.item.id == id && $0.item.kind == .note && !$0.item.isPermanentlyDeleted
        }) else { throw NotebookCatalogError.itemNotFound }
        try document.put(obj: .ROOT, key: "timeCalculator.\(id.uuidString)",
                         value: .Boolean(enabled))
    }

    // MARK: Text rules

    /// Text rules live in flat registers like the other settings:
    /// `textRule.<rule>.<field>` and `textRuleNote.<rule>.<note>`, so edits
    /// on two devices merge field by field. A value in a form this version
    /// doesn't know, perhaps from a newer one, leaves that rule out instead
    /// of making the catalog unreadable.
    func textRuleMetadata() throws -> NotebookTextRuleMetadata {
        var fields: [UUID: [Substring: ScalarValue]] = [:]
        var notes: [UUID: [UUID: Bool]] = [:]
        for key in document.keys(obj: .ROOT) {
            if key.hasPrefix("textRule.") {
                let parts = key.split(separator: ".", maxSplits: 2)
                guard parts.count == 3, let id = UUID(uuidString: String(parts[1])),
                      case .Scalar(let value) = try document.get(obj: .ROOT, key: key)
                else { continue }
                fields[id, default: [:]][parts[2]] = value
            } else if key.hasPrefix("textRuleNote.") {
                let parts = key.split(separator: ".")
                guard parts.count == 3, let rule = UUID(uuidString: String(parts[1])),
                      let note = UUID(uuidString: String(parts[2])),
                      case .Scalar(.Boolean(let enabled)) = try document.get(obj: .ROOT, key: key)
                else { continue }
                notes[rule, default: [:]][note] = enabled
            }
        }
        var result = NotebookTextRuleMetadata()
        for (id, values) in fields {
            // Deleting a rule leaves `deleted`, which no edit writes, so an
            // edit from another device can't bring the rule back.
            guard values["deleted"] == nil,
                  case .String(let stored)? = values["source"],
                  case .Boolean(let enabled)? = values["enabled"],
                  case .String(let scope)? = values["scope"], ["all", "notes"].contains(scope),
                  let source = NotebookTextRule.Source.decode(stored) else { continue }
            var rule = NotebookTextRule(id: id, source: source, isEnabled: enabled,
                                        appliesToAllNotes: scope == "all")
            if case .F64(let order)? = values["order"] { rule.order = order }
            if case .String(let options)? = values["options"] {
                rule.options = .decodeTextRuleOptions(options)
            }
            result.rules.append(rule)
        }
        result.rules.sort { ($0.order, $0.id.uuidString) < ($1.order, $1.id.uuidString) }
        let ids = Set(result.rules.map(\.id))
        result.notes = notes.filter { ids.contains($0.key) }
        return result
    }

    /// Writes only the fields that changed, so an unrelated edit on another
    /// device survives the merge.
    func setTextRule(_ rule: NotebookTextRule) throws {
        let prefix = "textRule.\(rule.id.uuidString)."
        let values: [(String, ScalarValue)] = [
            ("source", .String(try rule.source.encoded())),
            ("enabled", .Boolean(rule.isEnabled)),
            ("scope", .String(rule.appliesToAllNotes ? "all" : "notes")),
            ("order", .F64(rule.order)),
            ("options", .String(try rule.options.encodedTextRuleOptions())),
        ]
        for (field, value) in values {
            let stored = try document.get(obj: .ROOT, key: prefix + field)
            if stored == .Scalar(value) { continue }
            // Options this version can't read aren't shown, so they only
            // change when an option people can see does.
            if field == "options", case .Scalar(.String(let json))? = stored,
               Dictionary.decodeTextRuleOptions(json) == rule.options { continue }
            try document.put(obj: .ROOT, key: prefix + field, value: value)
        }
    }

    func deleteTextRule(_ id: UUID) throws {
        let prefixes = ["textRule.\(id.uuidString).", "textRuleNote.\(id.uuidString)."]
        for key in document.keys(obj: .ROOT) where prefixes.contains(where: key.hasPrefix) {
            try document.delete(obj: .ROOT, key: key)
        }
        try document.put(obj: .ROOT, key: "textRule.\(id.uuidString).deleted", value: .Boolean(true))
    }

    func setTextRule(_ ruleID: UUID, note noteID: UUID, enabled: Bool) throws {
        guard try placements().contains(where: {
            $0.item.id == noteID && $0.item.kind == .note && !$0.item.isPermanentlyDeleted
        }) else { throw NotebookCatalogError.itemNotFound }
        try document.put(obj: .ROOT, key: "textRuleNote.\(ruleID.uuidString).\(noteID.uuidString)",
                         value: .Boolean(enabled))
    }

    /// Passwords, note keys, generations and encrypted folders, each in
    /// flat registers holding JSON. Passwords and key records are written
    /// once and never edited. A note's current generation can hold several
    /// values when two devices changed it at once; all of them stay readable.
    func encryptionMetadata() throws -> NotebookEncryptionMetadata {
        var result = NotebookEncryptionMetadata()
        let decoder = JSONDecoder()
        func values<T: Decodable>(_ type: T.Type, _ key: String) throws -> (winner: T, all: [T]) {
            let all = try document.getAll(obj: .ROOT, key: key).map { value -> T in
                guard case .Scalar(.String(let json)) = value,
                      let decoded = try? decoder.decode(T.self, from: Data(json.utf8))
                else { throw NotebookCatalogError.invalidDocument }
                return decoded
            }
            guard case .Scalar(.String(let json)) = try document.get(obj: .ROOT, key: key),
                  let winner = try? decoder.decode(T.self, from: Data(json.utf8)) else {
                throw NotebookCatalogError.invalidDocument
            }
            return (winner, all)
        }
        func uuid(_ part: Substring) throws -> UUID {
            guard let id = UUID(uuidString: String(part)), id.uuidString == part else {
                throw NotebookCatalogError.invalidDocument
            }
            return id
        }
        for key in document.keys(obj: .ROOT) where key.hasPrefix("encryption.") {
            let parts = key.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count >= 3, !parts.contains(where: \.isEmpty) else {
                throw NotebookCatalogError.invalidDocument
            }
            switch (parts.count, parts[1]) {
            case (3, "password"):
                let id = try uuid(parts[2])
                let (winner, all) = try values(NotePassword.self, key)
                guard winner.id == id, all.allSatisfy({ $0 == winner }) else {
                    throw NotebookCatalogError.invalidDocument
                }
                result.passwords[id] = winner
            case (3, "note"):
                let id = try uuid(parts[2])
                let (winner, all) = try values(NoteGenerationIntent.self, key)
                var generations = [winner.generation]
                for intent in all where !generations.contains(intent.generation) {
                    generations.append(intent.generation)
                }
                result.currentGenerations[id] = generations
            case (5, "key"):
                let id = try uuid(parts[2])
                let generation = try uuid(parts[3])
                let (winner, all) = try values(NoteKeyRecord.self, key)
                guard all.allSatisfy({ $0 == winner }), winner.generation == generation,
                      (parts[4] == "open") == winner.isOpen,
                      winner.passwordID.map({ $0.uuidString == parts[4] }) ?? true else {
                    throw NotebookCatalogError.invalidDocument
                }
                result.keys[id, default: [:]][generation, default: []].append(winner)
            case (4, "retired"):
                let id = try uuid(parts[2])
                guard try document.getAll(obj: .ROOT, key: key)
                    .allSatisfy({ $0 == .Scalar(.Boolean(true)) }) else {
                    throw NotebookCatalogError.invalidDocument
                }
                result.retired[id, default: []].insert(
                    parts[3] == "plain" ? nil : try uuid(parts[3]))
            case (3, "folder"):
                let id = try uuid(parts[2])
                let (winner, _) = try values(EncryptedFolder.self, key)
                result.folders[id] = winner.passwordID
            default:
                throw NotebookCatalogError.invalidDocument
            }
        }
        if let value = try document.get(obj: .ROOT, key: Self.encryptionLabsKey) {
            guard case .Scalar(.Boolean(let enabled)) = value else {
                throw NotebookCatalogError.invalidDocument
            }
            result.labsEnabled = enabled
        }
        // Every current generation needs a key record, and a protected one
        // its password.
        for (id, generations) in result.currentGenerations {
            for generation in generations {
                guard let records = result.keys[id]?[generation], !records.isEmpty,
                      records.allSatisfy({ $0.passwordID.map { result.passwords[$0] != nil } ?? true })
                else { throw NotebookCatalogError.invalidDocument }
            }
        }
        guard result.folders.values.allSatisfy({ result.passwords[$0] != nil }) else {
            throw NotebookCatalogError.invalidDocument
        }
        return result
    }

    #if DEBUG
    /// Writes a raw root register, for tests of damaged catalogs.
    func putRootForTesting(_ key: String, _ value: ScalarValue) throws {
        try document.put(obj: .ROOT, key: key, value: value)
    }
    #endif

    static let encryptionLabsKey = "labs.encryption"

    func setEncryptionLabs(_ enabled: Bool) throws {
        try document.put(obj: .ROOT, key: Self.encryptionLabsKey, value: .Boolean(enabled))
    }

    func addPassword(_ password: NotePassword) throws {
        let key = "encryption.password.\(password.id.uuidString)"
        guard try document.get(obj: .ROOT, key: key) == nil else { return }
        try raiseSchemaForEncryption()
        try document.put(obj: .ROOT, key: key, value: .String(Self.json(password)))
    }

    /// Adds a key record. Records are never edited, so an existing one is
    /// left as it is.
    func addKey(_ record: NoteKeyRecord, for id: UUID) throws {
        let key = "encryption.key.\(id.uuidString).\(record.generation.uuidString)."
            + (record.passwordID?.uuidString ?? "open")
        guard try document.get(obj: .ROOT, key: key) == nil else { return }
        if let password = record.passwordID,
           try encryptionMetadata().passwords[password] == nil {
            throw NotebookCatalogError.invalidDocument
        }
        try raiseSchemaForEncryption()
        try document.put(obj: .ROOT, key: key, value: .String(Self.json(record)))
    }

    /// Makes a generation the note's current one. Its key record must exist.
    func setCurrentGeneration(_ generation: UUID, for id: UUID) throws {
        guard try placements().contains(where: {
            $0.item.id == id && $0.item.kind == .note && !$0.item.isPermanentlyDeleted
        }) else { throw NotebookCatalogError.itemNotFound }
        guard try encryptionMetadata().keys[id]?[generation]?.isEmpty == false else {
            throw NotebookCatalogError.invalidDocument
        }
        try raiseSchemaForEncryption()
        try document.put(
            obj: .ROOT, key: "encryption.note.\(id.uuidString)",
            value: .String(Self.json(NoteGenerationIntent(version: 1, generation: generation))))
    }

    /// Marks a generation, or the plain body (`nil`), for removal from sync.
    func retire(_ generation: UUID?, of id: UUID) throws {
        try raiseSchemaForEncryption()
        try document.put(
            obj: .ROOT,
            key: "encryption.retired.\(id.uuidString).\(generation?.uuidString ?? "plain")",
            value: .Boolean(true))
    }

    func setFolderPassword(_ passwordID: UUID?, for id: UUID) throws {
        let key = "encryption.folder.\(id.uuidString)"
        guard let passwordID else {
            if try document.get(obj: .ROOT, key: key) != nil {
                try document.delete(obj: .ROOT, key: key)
            }
            return
        }
        guard try placements().contains(where: {
            $0.item.id == id && $0.item.kind == .folder && !$0.item.isPermanentlyDeleted
        }) else { throw NotebookCatalogError.itemNotFound }
        guard try encryptionMetadata().passwords[passwordID] != nil else {
            throw NotebookCatalogError.invalidDocument
        }
        try raiseSchemaForEncryption()
        try document.put(
            obj: .ROOT, key: key,
            value: .String(Self.json(EncryptedFolder(version: 1, passwordID: passwordID))))
    }

    /// The first encryption record makes this a format 3 catalog. Apps that
    /// only know older formats then pause sync instead of skipping sealed notes
    /// while they keep editing a plain copy. The version never goes down.
    private func raiseSchemaForEncryption() throws {
        if try Self.schemaVersion(of: document) < 3 {
            try document.put(obj: .ROOT, key: "schemaVersion", value: .Uint(3))
        }
    }

    var schemaVersion: UInt64 { (try? Self.schemaVersion(of: document)) ?? 1 }

    private static func schemaVersion(of document: Document) throws -> UInt64 {
        try NotebookSyncFormat.version(of: document)
    }

    private static func json<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    func setTemplateSettings(_ settings: NotebookTemplateSettings, for id: UUID) throws {
        guard let item = try placements().first(where: {
            $0.item.id == id && !$0.isInTrash && !$0.item.isPermanentlyDeleted
        }) else { throw NotebookTemplateError.sourceUnavailable }
        if let pattern = settings.filenamePattern {
            _ = try NotebookTemplateFilename.preview(pattern: pattern, templateName: item.item.name)
        }
        let destination: ScalarValue
        switch settings.destination {
        case .inherit: destination = .Null
        case .root: destination = .String("root")
        case .folder(let folderID):
            guard try placements().contains(where: {
                $0.item.id == folderID && $0.item.kind == .folder && !$0.isInTrash
                    && !$0.item.isPermanentlyDeleted
            }) else { throw NotebookTemplateError.destinationUnavailable }
            destination = .String(folderID.uuidString)
        }
        let previous = try templateMetadata().settings[id] ?? NotebookTemplateSettings()
        if settings.destination != previous.destination {
            try document.put(obj: .ROOT, key: "template.destination.\(id.uuidString)",
                             value: destination)
        }
        if settings.filenamePattern != previous.filenamePattern {
            try document.put(obj: .ROOT, key: "template.filename.\(id.uuidString)",
                             value: settings.filenamePattern.map { .String($0) } ?? .Null)
        }
    }

    private struct LinkLocationRecord: Codable {
        let noteID: UUID
        let location: NotebookLinkLocation
    }

    /// Immutable flat registers retain concurrent path observations without
    /// creating a conflicting optional map during an upgrade. No note text
    /// is stored here and old locations never override current destinations.
    func recordLinkLocations(_ notes: [NotebookLinkNote]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        for note in notes {
            let record = LinkLocationRecord(noteID: note.id, location: note.location)
            let data = try encoder.encode(record)
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            let key = "linkLocation.\(note.id.uuidString).\(digest)"
            guard try document.get(obj: .ROOT, key: key) == nil else { continue }
            try document.put(obj: .ROOT, key: key,
                             value: .String(String(decoding: data, as: UTF8.self)))
        }
    }

    func historicalLinkLocations() throws -> [UUID: [NotebookLinkLocation]] {
        let currentHeads = document.heads()
        if let linkLocationsCache, linkLocationsCache.heads == currentHeads {
            return linkLocationsCache.locations
        }
        // This serially owned document validates each head set before caching.
        // Loading or merging an untrusted catalog still verifies every record.
        historicalLinkLocationsDecodeCount += 1
        var result: [UUID: [NotebookLinkLocation]] = [:]
        for key in document.keys(obj: .ROOT).sorted()
            where key.hasPrefix("linkLocation.") {
            let parts = key.split(separator: ".")
            guard parts.count == 3,
                  let id = UUID(uuidString: String(parts[1])),
                  id.uuidString == parts[1] else {
                throw NotebookCatalogError.invalidDocument
            }
            for value in try document.getAll(obj: .ROOT, key: key) {
                guard case .Scalar(.String(let encoded)) = value,
                      let data = encoded.data(using: .utf8),
                      let record = try? JSONDecoder().decode(LinkLocationRecord.self,
                                                            from: data),
                      record.noteID == id,
                      SHA256.hash(data: data).map({ String(format: "%02x", $0) })
                        .joined() == parts[2] else {
                    throw NotebookCatalogError.invalidDocument
                }
                do { try NotebookName.validate(record.location.name) }
                catch { throw NotebookCatalogError.invalidDocument }
                result[id, default: []].append(record.location)
            }
        }
        linkLocationsCache = (heads: currentHeads, locations: result)
        return result
    }

    private func recentKey(_ field: RecentField, _ id: UUID) -> String {
        "recent.\(field.rawValue).\(id.uuidString)"
    }

    /// A missing register is the Root default for catalogs created before
    /// this preference existed. A stale folder ID stays stored so restoring
    /// that folder can restore the user's choice.
    private func configuredNewNoteParentID() throws -> UUID? {
        let values = try document.getAll(obj: .ROOT, key: "newNoteParent")
        for value in values {
            switch value {
            case .Scalar(.Null): break
            case .Scalar(.String(let text)) where UUID(uuidString: text)?.uuidString == text:
                break
            default: throw NotebookCatalogError.invalidDocument
            }
        }
        guard let winner = try document.get(obj: .ROOT, key: "newNoteParent") else {
            return nil
        }
        if case .Scalar(.String(let text)) = winner { return UUID(uuidString: text) }
        return nil
    }

    func defaultNewNoteParentID() throws -> UUID? {
        guard let id = try configuredNewNoteParentID() else { return nil }
        return try placements().contains {
            $0.item.id == id && $0.item.kind == .folder &&
                !$0.isInTrash && !$0.item.isPermanentlyDeleted
        } ? id : nil
    }

    func setDefaultNewNoteParentID(_ id: UUID?) throws {
        if let id {
            guard try placements().contains(where: {
                $0.item.id == id && $0.item.kind == .folder &&
                    !$0.isInTrash && !$0.item.isPermanentlyDeleted
            }) else { throw NotebookCatalogError.invalidParent }
        }
        try document.put(
            obj: .ROOT, key: "newNoteParent",
            value: id.map { .String($0.uuidString) } ?? .Null
        )
    }

    private func recentActions(_ field: RecentField, _ id: UUID) throws -> [RecentAction] {
        try document.getAll(obj: .ROOT, key: recentKey(field, id)).map { value in
            guard case .Scalar(.String(let token)) = value,
                let action = Self.parseRecentAction(token, field: field)
            else { throw NotebookCatalogError.invalidDocument }
            return action
        }
    }

    private static func parseRecentAction(
        _ token: String, field: RecentField
    ) -> RecentAction? {
        let parts = token.split(separator: ":")
        guard parts.count == 3,
            let sequence = UInt64(parts[1]),
            let id = UUID(uuidString: String(parts[2])),
            id.uuidString == parts[2],
            (field == .pin && (parts[0] == "pin" || parts[0] == "unpin")
                || field == .activity && (parts[0] == "edit" || parts[0] == "clear"))
        else { return nil }
        return RecentAction(verb: String(parts[0]), sequence: sequence, id: id)
    }

    /// Decode every native conflict, including actions suppressed by clear or
    /// unpin. Those actions still constrain the next sequence number.
    private func updateRecentState(_ id: UUID, in cache: inout RecentCache) throws {
        let pins = try recentActions(.pin, id)
        let activities = try recentActions(.activity, id)
        let visibility = try document.getAll(
            obj: .ROOT, key: "recentsHidden.\(id.uuidString)"
        ).map { value in
            guard case .Scalar(.Boolean(let hidden)) = value else {
                throw NotebookCatalogError.invalidDocument
            }
            return hidden
        }
        for action in pins {
            cache.maxPinSequence = max(cache.maxPinSequence, action.sequence)
        }
        for action in activities {
            cache.maxActivitySequence = max(cache.maxActivitySequence, action.sequence)
        }
        let winningPin = pins.contains { $0.verb == "unpin" } ? nil : pins.max {
            ($0.sequence, $0.id.uuidString) < ($1.sequence, $1.id.uuidString)
        }
        let winningActivity = activities.contains { $0.verb == "clear" }
            ? nil : activities.max {
                ($0.sequence, $0.id.uuidString) < ($1.sequence, $1.id.uuidString)
            }
        cache.states[id] = RecentState(
            // A concurrent hide wins over show; an observed show can restore.
            hidden: visibility.contains(true),
            pinned: winningPin != nil,
            pinOrder: winningPin?.sequence,
            pinActionID: winningPin?.id,
            activityOrder: winningActivity?.sequence,
            activityActionID: winningActivity?.id
        )
    }

    private func decodedRecentCache() throws -> RecentCache {
        let currentHeads = Set(document.heads())
        if let recentCache, recentCache.heads == currentHeads { return recentCache }
        var ids: Set<UUID> = []
        for key in document.keys(obj: .ROOT) where key.hasPrefix("recent.") {
            let parts = key.split(separator: ".")
            guard parts.count == 3,
                ["pin", "activity"].contains(parts[1]),
                let id = UUID(uuidString: String(parts[2])),
                id.uuidString == parts[2]
            else { throw NotebookCatalogError.invalidDocument }
            ids.insert(id)
        }
        for key in document.keys(obj: .ROOT) where key.hasPrefix("recentsHidden.") {
            let suffix = String(key.dropFirst("recentsHidden.".count))
            guard let id = UUID(uuidString: suffix), id.uuidString == suffix else {
                throw NotebookCatalogError.invalidDocument
            }
            ids.insert(id)
        }
        var cache = RecentCache(heads: currentHeads)
        for id in ids { try updateRecentState(id, in: &cache) }
        recentCache = cache
        recentStatesDecodeCount += 1
        return cache
    }

    func recentStates() throws -> [UUID: RecentState] {
        try decodedRecentCache().states
    }

    private func nextRecentSequence(_ field: RecentField) throws -> UInt64 {
        let cache = try decodedRecentCache()
        let highest = field == .pin ? cache.maxPinSequence : cache.maxActivitySequence
        guard highest < UInt64.max else { throw NotebookCatalogError.invalidDocument }
        return highest + 1
    }

    /// Only known recent writes can advance this cache without a full scan.
    /// Read back the touched native registers before trusting the new heads.
    private func advanceRecentCache(
        for ids: Set<UUID>, from previousHeads: Set<ChangeHash>
    ) throws {
        guard var cache = recentCache, cache.heads == previousHeads else { return }
        for id in ids { try updateRecentState(id, in: &cache) }
        cache.heads = Set(document.heads())
        recentCache = cache
    }

    func setPinnedInRecents(_ pinned: Bool, for id: UUID) throws {
        let previousHeads = Set(document.heads())
        let action = RecentAction(
            verb: pinned ? "pin" : "unpin",
            sequence: try nextRecentSequence(.pin), id: UUID()
        )
        try document.put(obj: .ROOT, key: recentKey(.pin, id), value: .String(action.token))
        try advanceRecentCache(for: [id], from: previousHeads)
        advanceUnchangedMetadataCaches(from: previousHeads)
    }

    func recordRecentActivity(for id: UUID) throws {
        let previousHeads = Set(document.heads())
        let action = RecentAction(
            verb: "edit", sequence: try nextRecentSequence(.activity), id: UUID()
        )
        try document.put(obj: .ROOT, key: recentKey(.activity, id), value: .String(action.token))
        try advanceRecentCache(for: [id], from: previousHeads)
        advanceUnchangedMetadataCaches(from: previousHeads)
    }

    func setHiddenFromRecents(_ hidden: Bool, for id: UUID) throws {
        let previousHeads = Set(document.heads())
        // Older clients validate every recent.* key. Keep this optional
        // preference outside that namespace so their catalogs still load.
        try document.put(
            obj: .ROOT, key: "recentsHidden.\(id.uuidString)", value: .Boolean(hidden)
        )
        try advanceRecentCache(for: [id], from: previousHeads)
        advanceUnchangedMetadataCaches(from: previousHeads)
    }

    func clearRecents(for ids: Set<UUID>) throws {
        guard !ids.isEmpty else { return }
        let previousHeads = Set(document.heads())
        var pinSequence = try nextRecentSequence(.pin)
        var activitySequence = try nextRecentSequence(.activity)
        guard UInt64(ids.count - 1) <= UInt64.max - pinSequence,
            UInt64(ids.count - 1) <= UInt64.max - activitySequence
        else { throw NotebookCatalogError.invalidDocument }
        for (index, id) in ids.sorted(by: { $0.uuidString < $1.uuidString }).enumerated() {
            let pin = RecentAction(
                verb: "unpin", sequence: pinSequence, id: UUID()
            )
            let activity = RecentAction(
                verb: "clear", sequence: activitySequence, id: UUID()
            )
            try document.put(obj: .ROOT, key: recentKey(.pin, id), value: .String(pin.token))
            try document.put(obj: .ROOT, key: recentKey(.activity, id), value: .String(activity.token))
            if index < ids.count - 1 {
                pinSequence += 1
                activitySequence += 1
            }
        }
        try advanceRecentCache(for: ids, from: previousHeads)
        advanceUnchangedMetadataCaches(from: previousHeads)
    }

    private func advanceUnchangedMetadataCaches(from previousHeads: Set<ChangeHash>) {
        let currentHeads = Set(document.heads())
        if var cache = itemsCache, cache.heads == previousHeads {
            cache.heads = currentHeads
            itemsCache = cache
        }
        if let cache = linkLocationsCache, cache.heads == previousHeads {
            linkLocationsCache = (heads: currentHeads, locations: cache.locations)
        }
    }

    func legacyMigration() throws -> NotebookLegacyMigration {
        let values = try document.getAll(obj: .ROOT, key: "legacyMigration")
        if values.isEmpty { return .pending }
        guard values.count == 1, case .Scalar(.String(let value)) = values.first else {
            throw NotebookCatalogError.invalidDocument
        }
        if value == "empty" { return .empty }
        guard let data = value.data(using: .utf8),
            let receipt = try? JSONDecoder().decode(
                NotebookLegacyMigrationReceipt.self,
                from: data
            ),
            !receipt.heads.isEmpty,
            receipt.heads.allSatisfy({ !$0.isEmpty }),
            Set(receipt.heads).count == receipt.heads.count
        else {
            throw NotebookCatalogError.invalidDocument
        }
        let heads = Set(receipt.heads)
        switch receipt.state {
        case .copying:
            return .copying(noteID: receipt.noteID, heads: heads)
        case .note:
            guard
                try readItems().contains(where: {
                    $0.item.id == receipt.noteID && $0.item.kind == .note
                })
            else {
                throw NotebookCatalogError.invalidDocument
            }
            return .note(noteID: receipt.noteID, heads: heads)
        }
    }

    func snapshot() -> NotebookCatalogSnapshot {
        NotebookCatalogSnapshot(data: document.save(), heads: heads, notebookID: notebookID)
    }

    func fork() throws -> NotebookCatalogDocument {
        NotebookCatalogDocument(forking: document.fork(), from: self)
    }

    func merge(_ other: NotebookCatalogDocument) throws {
        guard notebookID == other.notebookID else { throw NotebookCatalogError.identityMismatch }
        let history = historyHashes
        guard !history.isDisjoint(with: other.historyHashes) else {
            throw NotebookCatalogError.disconnectedHistory
        }
        // A change is only applied with all changes before it, so holding
        // the other's heads means holding all of its history: merging would
        // change nothing, and this content is already valid.
        if Set(other.document.heads()).isSubset(of: history) { return }
        // Validate on a branch first: a rejected merge cannot poison live state.
        let candidate = try fork()
        try candidate.document.merge(other: other.document)
        try candidate.validate()
        try document.merge(other: other.document)
        // Same merge, same content: keep what validation read.
        reuseCaches(of: candidate)
    }

    /// First connection copies metadata onto the canonical cloud history.
    /// Note UUIDs and body documents stay intact. Independent catalog roots
    /// are never merged or assigned a matching UUID to bypass validation.
    /// Omitted items, such as a shared welcome note, keep the cloud's state.
    func forkJoiningOfflineNotebook(
        _ local: NotebookCatalogDocument, omitting omitted: Set<UUID> = []
    ) throws -> NotebookCatalogDocument
    {
        let localItems = try local.items().filter { !omitted.contains($0.id) }
        let omittedKeys = omitted.map(\.uuidString)
        let remoteIDs = Set(try items().map(\.id))
        guard remoteIDs.isDisjoint(with: localItems.map(\.id)) else {
            throw SyncError.identityConflict
        }
        let candidate = try fork()
        for item in localItems {
            let destination = try candidate.document.putObject(
                obj: candidate.itemsObject, key: item.id.uuidString, ty: .Map)
            for (key, value) in try local.copiedFields(for: item.id) {
                try candidate.document.put(obj: destination, key: key, value: value)
            }
            if item.kind == .attachment { try candidate.raiseSchemaForAttachments() }
        }
        // These optional registers describe individual items. Keep template
        // settings, snippet sources, time calculator notes, text rules, pins,
        // former links and the new-note choice.
        for key in local.document.keys(obj: .ROOT) where
            key.hasPrefix("template.") || key.hasPrefix("recent.")
                || key.hasPrefix("snippet.") || key.hasPrefix("timeCalculator.")
                || key.hasPrefix("textRule.") || key.hasPrefix("textRuleNote.")
                || key.hasPrefix("recentsHidden.")
                || key.hasPrefix("linkLocation.") || key == "newNoteParent"
                || key.hasPrefix("encryption.") || key == Self.encryptionLabsKey
        {
            if omittedKeys.contains(where: key.contains) { continue }
            guard case .Scalar(let value) = try local.document.get(obj: .ROOT, key: key) else {
                // A newer version may store a rule field in another form.
                // Readers skip it, so it mustn't stop the notebook joining.
                if key.hasPrefix("textRule") { continue }
                throw NotebookCatalogError.invalidDocument
            }
            if let existing = try candidate.document.get(obj: .ROOT, key: key),
               existing != .Scalar(value), key != "newNoteParent" {
                // The Labs switch keeps the cloud's choice; records must agree.
                if key == Self.encryptionLabsKey { continue }
                throw SyncError.identityConflict
            }
            try candidate.document.put(obj: .ROOT, key: key, value: value)
        }
        if try Self.schemaVersion(of: local.document) >= 3 { try candidate.raiseSchemaForEncryption() }
        // The root is shared with cloud notes. Append the offline roots in
        // their existing order; ranks inside their folders are preserved.
        let roots = try local.orderedChildren(parentID: nil, inTrash: false)
            .filter { $0.item.parentID == nil && !omitted.contains($0.item.id) }
            .map { $0.item.id }
        let lower = try orderedChildren(parentID: nil, inTrash: false).last?.item.orderKey
        let ranks = try NotebookOrderKeyFactory.distribute(itemIDs: roots, lower: lower, upper: nil)
        for id in roots {
            try candidate.writeOrder(ranks[id]!, parentID: nil, id: id)
        }
        _ = try NotebookCatalogDocument(snapshot: candidate.snapshot())
        return candidate
    }

    /// Adds another notebook's items to this one, for a user who combines
    /// two notebooks. Items this notebook already has keep their state here;
    /// their note bodies still merge through sync because they share history.
    /// The other notebook's top-level items move into a new folder, so they
    /// are easy to find and tidy up. Conflicting notebook settings keep this
    /// notebook's value.
    func forkCombining(
        _ other: NotebookCatalogDocument, omitting omitted: Set<UUID> = [],
        intoFolderNamed folderName: String
    ) throws -> NotebookCatalogDocument {
        let existing = Set(try items().map(\.id))
        let incoming = try other.items().filter {
            !omitted.contains($0.id) && !existing.contains($0.id)
        }
        let incomingIDs = Set(incoming.map(\.id))
        let candidate = try fork()
        for item in incoming {
            let destination = try candidate.document.putObject(
                obj: candidate.itemsObject, key: item.id.uuidString, ty: .Map)
            for (key, value) in try other.copiedFields(for: item.id) {
                try candidate.document.put(obj: destination, key: key, value: value)
            }
            if item.kind == .attachment { try candidate.raiseSchemaForAttachments() }
        }
        // Template settings, snippet sources, time calculator notes, pins and
        // former links of the added items come along. The stored notebook's
        // new-note choice wins.
        for key in other.document.keys(obj: .ROOT) where
            key.hasPrefix("template.") || key.hasPrefix("snippet.")
                || key.hasPrefix("timeCalculator.")
                || key.hasPrefix("recent.") || key.hasPrefix("recentsHidden.")
                || key.hasPrefix("linkLocation.")
        {
            guard incomingIDs.contains(where: { key.contains($0.uuidString) }),
                  try candidate.document.get(obj: .ROOT, key: key) == nil,
                  case .Scalar(let value) = try other.document.get(obj: .ROOT, key: key)
            else { continue }
            try candidate.document.put(obj: .ROOT, key: key, value: value)
        }
        // Text rules belong to the whole notebook. The other notebook's rules
        // come along; a rule this notebook has, or deleted, stays as it is
        // here, field for field. A rule turned on for a note comes along only
        // with that note.
        let ownRules = Set(candidate.document.keys(obj: .ROOT).compactMap { key -> Substring? in
            guard key.hasPrefix("textRule.") else { return nil }
            return key.split(separator: ".", maxSplits: 2).dropFirst().first
        })
        for key in other.document.keys(obj: .ROOT) where
            key.hasPrefix("textRule.") || key.hasPrefix("textRuleNote.")
        {
            if key.hasPrefix("textRule."),
               let id = key.split(separator: ".", maxSplits: 2).dropFirst().first,
               ownRules.contains(id) { continue }
            if key.hasPrefix("textRuleNote.") {
                guard let note = key.split(separator: ".").last.flatMap({ UUID(uuidString: String($0)) }),
                      incomingIDs.contains(note) else { continue }
            }
            guard try candidate.document.get(obj: .ROOT, key: key) == nil,
                  case .Scalar(let value) = try other.document.get(obj: .ROOT, key: key)
            else { continue }
            try candidate.document.put(obj: .ROOT, key: key, value: value)
        }
        // Passwords aren't tied to an item; any the added notes might use come
        // along, and so does the format they need.
        for key in other.document.keys(obj: .ROOT) where key.hasPrefix("encryption.password.") {
            guard try candidate.document.get(obj: .ROOT, key: key) == nil,
                  case .Scalar(let value) = try other.document.get(obj: .ROOT, key: key)
            else { continue }
            try candidate.raiseSchemaForEncryption()
            try candidate.document.put(obj: .ROOT, key: key, value: value)
        }
        for key in other.document.keys(obj: .ROOT) where
            key.hasPrefix("encryption.") && !key.hasPrefix("encryption.password.")
        {
            // The item's ID is the third part of every other encryption record.
            // A note both notebooks have keeps its state here, but the other
            // notebook's keys come along, so its sealed copies still merge.
            let parts = key.split(separator: ".")
            guard parts.count >= 3,
                  incomingIDs.contains(where: { $0.uuidString == parts[2] })
                    || (parts[1] == "key" && existing.contains(where: { $0.uuidString == parts[2] })),
                  try candidate.document.get(obj: .ROOT, key: key) == nil,
                  case .Scalar(let value) = try other.document.get(obj: .ROOT, key: key)
            else { continue }
            try candidate.raiseSchemaForEncryption()
            try candidate.document.put(obj: .ROOT, key: key, value: value)
        }
        let roots = try other.orderedChildren(parentID: nil, inTrash: false)
            .filter { $0.item.parentID == nil && incomingIDs.contains($0.item.id) }
            .map { $0.item.id }
        if !roots.isEmpty {
            let folderID = try candidate.add(kind: .folder, name: folderName)
            for id in roots { try candidate.move(id, to: folderID) }
        }
        _ = try NotebookCatalogDocument(snapshot: candidate.snapshot())
        return candidate
    }

    @discardableResult
    func add(
        id: UUID = UUID(), kind: NotebookItemKind, name: String,
        parentID: UUID? = nil, position: NotebookCreationPosition = .append,
        attachment: NotebookAttachmentContent? = nil
    ) throws -> UUID
    {
        guard (kind == .attachment) == (attachment != nil) else {
            throw NotebookCatalogError.invalidDocument
        }
        try NotebookName.validate(name)
        guard try document.get(obj: itemsObject, key: id.uuidString) == nil else {
            throw NotebookCatalogError.duplicateIdentity
        }
        try validateParent(parentID, for: nil)
        try ensureOrder(parentID: parentID)
        let siblings = try orderedChildren(parentID: parentID, inTrash: false)
            .filter { $0.item.parentID == parentID }
        let insertionIndex: Int
        switch position {
        case .append: insertionIndex = siblings.endIndex
        case .first: insertionIndex = siblings.startIndex
        case .before(let siblingID):
            guard let index = siblings.firstIndex(where: { $0.item.id == siblingID }) else {
                throw NotebookCatalogError.invalidOrder
            }
            insertionIndex = index
        case .after(let siblingID):
            guard let index = siblings.firstIndex(where: { $0.item.id == siblingID }) else {
                throw NotebookCatalogError.invalidOrder
            }
            insertionIndex = siblings.index(after: index)
        }
        let lower = insertionIndex > siblings.startIndex
            ? siblings[siblings.index(before: insertionIndex)].item.orderKey : nil
        let upper = insertionIndex < siblings.endIndex
            ? siblings[insertionIndex].item.orderKey : nil
        let order = try NotebookOrderKeyFactory.between(lower, upper, itemID: id)
        // Read inherited metadata while the sibling projection is still cached,
        // before creating a partially populated item invalidates its heads.
        let importRootID = try parentID.flatMap { parent in
            try items().first(where: { $0.id == parent })?.importRootID
        }
        let item = try document.putObject(obj: itemsObject, key: id.uuidString, ty: .Map)
        try document.put(obj: item, key: "kind", value: .String(kind.rawValue))
        if let attachment { try writeAttachment(attachment, to: item) }
        try document.put(obj: item, key: "name", value: .String(name))
        try document.put(
            obj: item, key: "parent", value: parentID.map { .String($0.uuidString) } ?? .Null)
        try document.put(
            obj: item, key: "visibility", value: .String("active:\(UUID().uuidString)"))
        if let importRootID {
            try document.put(
                obj: item, key: "importRootID", value: .String(importRootID.uuidString))
        }
        try writeOrder(order, parentID: parentID, object: item)
        return id
    }

    /// Format 1 apps can't read attachments, so the first one raises the
    /// catalog to format 2, which makes them pause sync with Update
    /// Required. A catalog without attachments stays readable by them.
    private func writeAttachment(_ content: NotebookAttachmentContent, to object: ObjId) throws {
        try raiseSchemaForAttachments()
        try document.put(obj: object, key: "attachmentSHA256", value: .String(content.sha256))
        try document.put(
            obj: object, key: "attachmentByteCount", value: .Uint(UInt64(content.byteCount)))
    }

    private func raiseSchemaForAttachments() throws {
        // Encryption may have raised it further already.
        guard try Self.schemaVersion(of: document) < 2 else { return }
        try document.put(obj: .ROOT, key: "schemaVersion", value: .Uint(2))
    }

    #if DEBUG
    /// Appends many new items like repeated `add` calls, but reads each
    /// parent's siblings once instead of once per item.
    func add(_ items: [(id: UUID, kind: NotebookItemKind, name: String, parentID: UUID?)]) throws {
        let byParent = Dictionary(grouping: items, by: \.parentID)
        for (parentID, siblings) in byParent {
            for item in siblings { try NotebookName.validate(item.name) }
            try validateParent(parentID, for: nil)
            try ensureOrder(parentID: parentID)
            let lower = try orderedChildren(parentID: parentID, inTrash: false)
                .filter { $0.item.parentID == parentID }.last?.item.orderKey
            let importRootID = try parentID.flatMap { parent in
                try self.items().first(where: { $0.id == parent })?.importRootID
            }
            let ranks = try NotebookOrderKeyFactory.distribute(
                itemIDs: siblings.map(\.id), lower: lower, upper: nil)
            for item in siblings {
                guard try document.get(obj: itemsObject, key: item.id.uuidString) == nil else {
                    throw NotebookCatalogError.duplicateIdentity
                }
                let object = try document.putObject(
                    obj: itemsObject, key: item.id.uuidString, ty: .Map)
                try document.put(obj: object, key: "kind", value: .String(item.kind.rawValue))
                try document.put(obj: object, key: "name", value: .String(item.name))
                try document.put(
                    obj: object, key: "parent",
                    value: parentID.map { .String($0.uuidString) } ?? .Null)
                try document.put(
                    obj: object, key: "visibility",
                    value: .String("active:\(UUID().uuidString)"))
                if let importRootID {
                    try document.put(
                        obj: object, key: "importRootID",
                        value: .String(importRootID.uuidString))
                }
                try writeOrder(ranks[item.id]!, parentID: parentID, object: object)
            }
        }
    }
    #endif

    /// Builds an import on an isolated fork after validating the complete
    /// tree. This avoids recomputing placements after every inserted item.
    func forkAddingImportEntries(
        _ entries: [NotebookImportEntry], destinationParentID: UUID? = nil
    ) throws -> NotebookCatalogDocument {
        guard Set(entries.map(\.id)).count == entries.count else {
            throw NotebookImportError.invalidPlan
        }
        let byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        let existing = Set(try items().map(\.id))
        for entry in entries {
            guard !existing.contains(entry.id) else {
                throw NotebookImportError.identityConflict(entry.id)
            }
            do { try NotebookName.validate(entry.name) } catch {
                throw NotebookImportError.invalidPlan
            }
            guard entry.isWellFormed else { throw NotebookImportError.invalidPlan }
            if let parentID = entry.parentID {
                guard let parent = byID[parentID], parent.kind == .folder else {
                    throw NotebookImportError.invalidPlan
                }
            }
            var seen: Set<UUID> = [entry.id]
            var parentID = entry.parentID
            while let id = parentID {
                guard seen.insert(id).inserted, let parent = byID[id] else {
                    throw NotebookImportError.invalidPlan
                }
                parentID = parent.parentID
            }
        }

        let candidate = try fork()
        try candidate.ensureOrder(parentID: destinationParentID)
        let rootLower = try candidate.orderedChildren(
            parentID: destinationParentID, inTrash: false
        ).filter { $0.item.parentID == destinationParentID }.last?.item.orderKey
        for entry in entries {
            let item = try candidate.document.putObject(
                obj: candidate.itemsObject,
                key: entry.id.uuidString,
                ty: .Map
            )
            try candidate.document.put(
                obj: item,
                key: "kind",
                value: .String(entry.kind.rawValue)
            )
            if let attachment = entry.attachment {
                try candidate.writeAttachment(attachment.content, to: item)
            }
            try candidate.document.put(
                obj: item,
                key: "name",
                value: .String(entry.name)
            )
            try candidate.document.put(
                obj: item,
                key: "parent",
                value: (entry.parentID ?? destinationParentID).map {
                    .String($0.uuidString)
                } ?? .Null
            )
            try candidate.document.put(
                obj: item,
                key: "visibility",
                value: .String("active:\(UUID().uuidString)")
            )
            var rootEntryID = entry.id
            var ancestorID = entry.parentID
            while let parent = ancestorID {
                rootEntryID = parent
                ancestorID = byID[parent]?.parentID
            }
            if byID[rootEntryID]?.kind == .folder {
                try candidate.document.put(
                    obj: item, key: "importRootID",
                    value: .String(rootEntryID.uuidString))
            }
        }
        let importedByParent = Dictionary(grouping: entries, by: \.parentID)
        for (parentID, siblings) in importedByParent {
            let importedIDs = siblings.map(\.id)
            let ranks = try NotebookOrderKeyFactory.distribute(
                itemIDs: importedIDs,
                lower: parentID == nil ? rootLower : nil,
                upper: nil
            )
            for id in importedIDs {
                try candidate.writeOrder(
                    ranks[id]!, parentID: parentID ?? destinationParentID, id: id)
            }
        }
        _ = try NotebookCatalogDocument(snapshot: candidate.snapshot())
        return candidate
    }

    func rename(_ id: UUID, to name: String) throws {
        try NotebookName.validate(name)
        try put(id, key: "name", value: .String(name))
    }

    func move(_ id: UUID, to parentID: UUID?) throws {
        try validateParent(parentID, for: id)
        try ensureOrder(parentID: parentID, excluding: id)
        let lower = try orderedChildren(parentID: parentID, inTrash: false)
            .filter { $0.item.parentID == parentID }
            .last { $0.item.id != id }?.item.orderKey
        let order = try NotebookOrderKeyFactory.between(
            lower, nil, itemID: id
        )
        try put(id, key: "parent", value: parentID.map { .String($0.uuidString) } ?? .Null)
        try refreshImportRoots(for: [id])
        try writeOrder(order, parentID: parentID, id: id)
        try writePlacementRevision(id: id)
    }

    /// Moves the normalized selection as one appended sibling block.
    /// Validation and rank generation happen on a fork, so a thrown error
    /// cannot leave any part of the receiving catalog changed.
    func moveItems(
        _ ids: [UUID],
        to parentID: UUID?
    ) throws -> NotebookBrowserUndo? {
        try placeItems(ids, to: parentID, before: nil)
    }

    /// Moves and orders a browser selection in one validated catalog change.
    /// A nil anchor appends; an anchor inserts before an active stored sibling.
    func placeItems(
        _ ids: [UUID],
        to parentID: UUID?,
        before beforeID: UUID?,
        expecting expectations: [NotebookBrowserPlacementExpectation]? = nil,
        notebookID expectedNotebookID: UUID? = nil
    ) throws -> NotebookBrowserUndo? {
        if let expectedNotebookID, expectedNotebookID != notebookID {
            throw NotebookBrowserChangeError.notebookIdentityMismatch
        }
        if let expectations {
            let supplied = Set(ids)
            guard expectations.count == supplied.count,
                  Set(expectations.map(\.itemID)) == supplied else {
                throw NotebookBrowserChangeError.invalidSelection
            }
            let byID = Dictionary(
                uniqueKeysWithValues: try placements()
                    .map { ($0.item.id, $0) })
            guard expectations.allSatisfy({ expectation in
                guard let placement = byID[expectation.itemID],
                      !placement.issues.contains(.concurrentMove) else {
                    return false
                }
                return placement.item.parentID == expectation.parentID
            }) else {
                throw NotebookBrowserChangeError.invalidSelection
            }
        }
        let roots = try normalizedActiveSelection(ids)
        try validateBatchMove(roots, to: parentID)

        let moving = Set(roots)
        let placements = try placements()
        let selected = Dictionary(
            uniqueKeysWithValues: placements
                .filter { moving.contains($0.item.id) }
                .map { ($0.item.id, $0) }
        )
        let current = try orderedChildren(
            parentID: parentID, inTrash: false
        ).filter { $0.item.parentID == parentID }
        let remaining = current.filter { !moving.contains($0.item.id) }
        let insertionIndex: Int
        if let beforeID {
            guard let index = remaining.firstIndex(where: {
                $0.item.id == beforeID
            }) else {
                throw NotebookBrowserChangeError.invalidDestination
            }
            insertionIndex = index
        } else {
            insertionIndex = remaining.endIndex
        }
        let desiredIDs = remaining.prefix(insertionIndex).map(\.item.id)
            + roots + remaining.dropFirst(insertionIndex).map(\.item.id)
        let isUnconflictedNoOp = roots.allSatisfy { id in
            guard let placement = selected[id] else { return false }
            return placement.parentID == parentID
                && placement.item.parentID == parentID
                && !placement.issues.contains(.concurrentMove)
                && !placement.issues.contains(.concurrentReorder)
        } && current.map(\.item.id) == desiredIDs
        if isUnconflictedNoOp { return nil }

        let parentKey = "parent"
        let destinationOrderKey = Self.orderStorageKey(parentID)
        let liveByID = Dictionary(
            uniqueKeysWithValues: try items()
                .filter { !$0.isPermanentlyDeleted }
                .map { ($0.id, $0) }
        )
        var before: [UUID: (NotebookBrowserRegisterState,
                            NotebookBrowserRegisterState)] = [:]
        var undoable = true
        for id in roots {
            let parentState = try registerState(id: id, key: parentKey)
            let orderState = try registerState(
                id: id, key: destinationOrderKey)
            undoable = undoable
                && parentState.isRestorable && orderState.isRestorable
                && hasRestorableAncestry(id, itemsByID: liveByID)
            before[id] = (parentState, orderState)
        }

        let candidate = try fork()
        try candidate.applyBatchMove(
            roots, to: parentID, before: beforeID)
        try candidate.validate()

        var changes: [NotebookBrowserRegisterChange] = []
        var revisions: [UUID: String] = [:]
        if undoable {
            for id in roots {
                let prior = before[id]!
                changes.append(
                    NotebookBrowserRegisterChange(
                        itemID: id,
                        key: parentKey,
                        before: prior.0,
                        after: try candidate.registerState(
                            id: id, key: parentKey)
                    )
                )
                changes.append(
                    NotebookBrowserRegisterChange(
                        itemID: id,
                        key: destinationOrderKey,
                        before: prior.1,
                        after: try candidate.registerState(
                            id: id, key: destinationOrderKey)
                    )
                )
                revisions[id] = try candidate.singletonString(
                    id: id, key: "placementRevision")
            }
        }
        try document.merge(other: candidate.document)
        reuseCaches(of: candidate)
        guard undoable else { return nil }
        return NotebookBrowserUndo(
            action: .move,
            itemIDs: roots,
            notebookID: notebookID,
            exactChanges: changes,
            visibilityChanges: [],
            expectedPlacementRevisions: revisions
        )
    }

    /// Repositions active siblings in the supplied order. Passing every child
    /// with `before == nil` establishes a complete one-time sorted order.
    func reorder(
        _ ids: [UUID],
        parentID: UUID?,
        before beforeID: UUID?
    ) throws {
        guard !ids.isEmpty else { return }
        guard Set(ids).count == ids.count else {
            throw NotebookCatalogError.invalidOrder
        }
        let initial = try orderedChildren(parentID: parentID, inTrash: false)
            .filter { $0.item.parentID == parentID }
        let initialIDs = initial.map(\.item.id)
        let initialSet = Set(initialIDs)
        let moving = Set(ids)
        guard moving.isSubset(of: initialSet),
              beforeID.map({ initialSet.contains($0) && !moving.contains($0) }) ?? true else {
            throw NotebookCatalogError.invalidOrder
        }

        try ensureOrder(parentID: parentID)
        let ordered = try orderedChildren(parentID: parentID, inTrash: false)
            .filter { $0.item.parentID == parentID }
        let remaining = ordered.filter { !moving.contains($0.item.id) }
        let insertionIndex: Int
        if let beforeID {
            guard let index = remaining.firstIndex(where: { $0.item.id == beforeID }) else {
                throw NotebookCatalogError.invalidOrder
            }
            insertionIndex = index
        } else {
            insertionIndex = remaining.endIndex
        }
        let lower = insertionIndex > remaining.startIndex
            ? remaining[remaining.index(before: insertionIndex)].item.orderKey
            : nil
        let upper = insertionIndex < remaining.endIndex
            ? remaining[insertionIndex].item.orderKey
            : nil
        let ranks = try NotebookOrderKeyFactory.distribute(
            itemIDs: ids, lower: lower, upper: upper
        )
        for id in ids {
            try writeOrder(ranks[id]!, parentID: parentID, id: id)
            try writePlacementRevision(id: id)
        }
    }

    func orderedChildren(
        parentID: UUID?,
        inTrash: Bool
    ) throws -> [NotebookPlacement] {
        NotebookOrdering.orderedChildren(
            try placements(), parentID: parentID, inTrash: inTrash
        )
    }

    func setTrashed(_ id: UUID, _ trashed: Bool) throws {
        // A distinct token records intent even if the visible state was already
        // true/false. getAll lets concurrent trash win over an unseen restore.
        let value = "\(trashed ? "trash" : "active"):\(UUID().uuidString)"
        try put(id, key: "visibility", value: .String(value))
    }

    /// Trashes only the roots of the normalized selection. Descendants follow
    /// through derived visibility and keep their own independent intent.
    func trashItems(_ ids: [UUID]) throws -> NotebookBrowserUndo {
        let roots = try normalizedActiveSelection(ids)
        let candidate = try fork()
        var changes: [NotebookBrowserVisibilityChange] = []
        for id in roots {
            let token = "trash:\(UUID().uuidString)"
            try candidate.put(id, key: "visibility", value: .String(token))
            changes.append(
                NotebookBrowserVisibilityChange(
                    itemID: id, beforeTrashed: false, afterToken: token)
            )
        }
        try candidate.validate()
        try document.merge(other: candidate.document)
        reuseCaches(of: candidate)
        return NotebookBrowserUndo(
            action: .trash,
            itemIDs: roots,
            notebookID: notebookID,
            exactChanges: [],
            visibilityChanges: changes,
            expectedPlacementRevisions: [:]
        )
    }

    /// Applies a guarded compensating change and returns its inverse for redo.
    func undoBrowserChange(
        _ receipt: NotebookBrowserUndo
    ) throws -> NotebookBrowserUndo {
        guard receipt.notebookID == notebookID else {
            throw NotebookBrowserChangeError.notebookIdentityMismatch
        }
        let candidate = try fork()
        try candidate.validateUndo(receipt)

        var inverseExact: [NotebookBrowserRegisterChange] = []
        for change in receipt.exactChanges {
            try candidate.writeRegisterState(
                change.before, id: change.itemID, key: change.key)
            inverseExact.append(
                NotebookBrowserRegisterChange(
                    itemID: change.itemID,
                    key: change.key,
                    before: change.after,
                    after: try candidate.registerState(
                        id: change.itemID, key: change.key)
                )
            )
        }

        var inverseVisibility: [NotebookBrowserVisibilityChange] = []
        for change in receipt.visibilityChanges {
            let token = "\(change.beforeTrashed ? "trash" : "active"):\(UUID().uuidString)"
            try candidate.put(change.itemID, key: "visibility", value: .String(token))
            inverseVisibility.append(
                NotebookBrowserVisibilityChange(
                    itemID: change.itemID,
                    beforeTrashed: !change.beforeTrashed,
                    afterToken: token
                )
            )
        }

        if receipt.action == .move {
            try candidate.refreshImportRoots(for: receipt.itemIDs)
        }

        var inverseRevisions: [UUID: String] = [:]
        for id in receipt.expectedPlacementRevisions.keys {
            let token = try candidate.writePlacementRevision(id: id)
            inverseRevisions[id] = token
        }
        try candidate.validate()
        try document.merge(other: candidate.document)
        reuseCaches(of: candidate)
        return NotebookBrowserUndo(
            action: receipt.action,
            itemIDs: receipt.itemIDs,
            notebookID: notebookID,
            exactChanges: inverseExact,
            visibilityChanges: inverseVisibility,
            expectedPlacementRevisions: inverseRevisions
        )
    }

    /// Only the explicitly confirmed identities are marked; unknown children
    /// received later survive in a recovery placement. Cleanup is separate.
    func markPermanentlyDeleted(_ ids: Set<UUID>) throws {
        let objects = try ids.flatMap { try copies(for: $0) }
        for object in objects {
            try document.put(obj: object, key: "permanentlyDeleted", value: .Boolean(true))
        }
    }

    func items() throws -> [NotebookItem] { try readItems().map(\.item) }

    /// The change history of `snapshot`, without the full item validation.
    /// Only for bytes that already passed it.
    static func historyHeads(inValidated snapshot: NotebookCatalogSnapshot) throws -> Set<String> {
        let document = try Document(snapshot.data)
        guard Set(document.heads().map(\.hex)) == snapshot.heads else {
            throw NotebookCatalogError.identityMismatch
        }
        return Set(document.getHistory().map(\.hex))
    }

    /// Items `snapshot` marks permanently deleted, read without the full
    /// item validation. Only for bytes that already passed it, such as the
    /// sync transport's stored records. Like a full read, an item counts as
    /// deleted when any of its copies is marked.
    static func permanentlyDeletedIDs(
        inValidated snapshot: NotebookCatalogSnapshot
    ) throws -> Set<UUID> {
        let document = try Document(snapshot.data)
        let items = try validatedRoot(of: document).items
        var deleted = Set<UUID>()
        for key in try document.keys(obj: items) {
            for value in try document.getAll(obj: items, key: key) {
                guard case .Object(let copy, .Map) = value else {
                    throw NotebookCatalogError.duplicateIdentity
                }
                let markers = try document.getAll(obj: copy, key: "permanentlyDeleted")
                guard markers.allSatisfy({ $0 == .Scalar(.Boolean(true)) }) else {
                    throw NotebookCatalogError.invalidDocument
                }
                if !markers.isEmpty {
                    guard let id = UUID(uuidString: key) else {
                        throw NotebookCatalogError.duplicateIdentity
                    }
                    deleted.insert(id)
                    break
                }
            }
        }
        return deleted
    }

    func placements() throws -> [NotebookPlacement] {
        let entries = try readItems().filter { !$0.item.isPermanentlyDeleted }
        let byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.item.id, $0.item) })
        var parents: [UUID: UUID] = [:]
        var issues = Dictionary(uniqueKeysWithValues: entries.map { ($0.item.id, $0.issues) })
        for entry in entries {
            let item = entry.item
            if let parent = item.parentID {
                if byID[parent]?.kind == .folder {
                    parents[item.id] = parent
                } else {
                    issues[item.id, default: []].insert(.missingParent)
                }
            }
        }
        var visited = Set<UUID>()
        for entry in entries {
            var path: [UUID] = []
            var offsets: [UUID: Int] = [:]
            var next: UUID? = entry.item.id
            while let id = next, !visited.contains(id) {
                if let start = offsets[id] {
                    let root = path[start...].min { $0.uuidString < $1.uuidString }!
                    parents[root] = nil
                    issues[root, default: []].insert(.cycleRecovered)
                    break
                }
                offsets[id] = path.count
                path.append(id)
                next = parents[id]
            }
            visited.formUnion(path)
        }
        var trash: [UUID: Bool] = [:]
        for entry in entries {
            var path: [UUID] = []
            var next: UUID? = entry.item.id
            var inherited = false
            while let id = next {
                if let cached = trash[id] {
                    inherited = cached
                    break
                }
                path.append(id)
                if byID[id]!.isTrashed {
                    inherited = true
                    break
                }
                next = parents[id]
            }
            for id in path.reversed() { trash[id] = inherited }
        }
        // An explicitly trashed item under an active parent becomes a Trash
        // root. Its stored parent is retained for restore. Descendants of a
        // trashed folder keep their hierarchy inside Trash.
        for entry in entries {
            let id = entry.item.id
            if trash[id] == true, let parent = parents[id], trash[parent] != true {
                parents[id] = nil
            }
        }
        // Reserve every original name before assigning suffixes. This prevents
        // a generated collision name from stealing another item's actual name.
        struct Group: Hashable {
            let parent: UUID?
            let inTrash: Bool
        }
        let groups = Dictionary(grouping: entries) {
            Group(parent: parents[$0.item.id], inTrash: trash[$0.item.id]!)
        }
        var names: [UUID: String] = [:]
        for siblings in groups.values {
            var reserved = Set(siblings.map { NotebookName.collisionKey($0.item.name) })
            var claimed = Set<String>()
            for entry in siblings {
                let item = entry.item
                let key = NotebookName.collisionKey(item.name)
                if claimed.insert(key).inserted {
                    names[item.id] = item.name
                    continue
                }
                issues[item.id, default: []].insert(.nameCollision)
                var suffix = 1
                let keepsExtension = item.kind == .attachment
                var name = NotebookName.collisionName(
                    item.name, id: item.id, keepsExtension: keepsExtension)
                while reserved.contains(NotebookName.collisionKey(name)) {
                    suffix += 1
                    name = NotebookName.collisionName(
                        item.name, id: item.id, attempt: suffix, keepsExtension: keepsExtension)
                }
                reserved.insert(NotebookName.collisionKey(name))
                names[item.id] = name
            }
        }
        return entries.map {
            NotebookPlacement(
                item: $0.item, parentID: parents[$0.item.id],
                displayName: names[$0.item.id]!, isInTrash: trash[$0.item.id]!,
                issues: issues[$0.item.id]!, alternatives: $0.alternatives)
        }
    }

    private func validateParent(_ parentID: UUID?, for id: UUID?) throws {
        guard let parentID else { return }
        let placements = try placements()
        let byID = Dictionary(uniqueKeysWithValues: placements.map { ($0.item.id, $0) })
        guard let parent = byID[parentID], parent.item.kind == .folder, !parent.isInTrash else {
            throw NotebookCatalogError.invalidParent
        }
        var next: UUID? = parentID
        while let current = next {
            if current == id { throw NotebookCatalogError.folderCycle }
            next = byID[current]?.parentID
        }
    }

    private func object(for id: UUID) throws -> ObjId {
        guard
            case .Object(let object, .Map) = try document.get(obj: itemsObject, key: id.uuidString)
        else {
            throw NotebookCatalogError.itemNotFound
        }
        return object
    }

    /// Every copy of an item. Edits write to all of them, so a change shows
    /// whichever copy a device reads and copies keep the same name.
    private func copies(for id: UUID) throws -> [ObjId] {
        let copies = try itemCopies(at: id.uuidString)
        guard !copies.isEmpty else { throw NotebookCatalogError.itemNotFound }
        return copies
    }

    /// The fields to copy an item into another catalog with. Each comes
    /// from the shown copy, or from the first copy that has it, so order
    /// ranks in other folders survive. Trash and permanent deletion are
    /// kept when any copy has them, the way reading the item counts them.
    private func copiedFields(for id: UUID) throws -> [(String, ScalarValue)] {
        let copies = try copies(for: id)
        let winner = try object(for: id)
        let ordered = [winner] + copies.filter { $0 != winner }
        var keys = Set<String>()
        for copy in copies { keys.formUnion(document.keys(obj: copy)) }
        return try keys.sorted().map { key in
            let values = try copies.flatMap { try document.getAll(obj: $0, key: key) }
            let scalars = try values.map { value -> ScalarValue in
                guard case .Scalar(let scalar) = value else {
                    throw NotebookCatalogError.invalidDocument
                }
                return scalar
            }
            if key == "visibility", let trash = scalars.compactMap({ scalar -> String? in
                guard case .String(let token) = scalar, token.hasPrefix("trash:") else { return nil }
                return token
            }).min() {
                return (key, .String(trash))
            }
            if key == "permanentlyDeleted", !scalars.isEmpty {
                return (key, .Boolean(true))
            }
            for copy in ordered {
                if case .Scalar(let value) = try document.get(obj: copy, key: key) {
                    return (key, value)
                }
            }
            throw NotebookCatalogError.invalidDocument
        }
    }

    private func put(_ id: UUID, key: String, value: ScalarValue) throws {
        for copy in try copies(for: id) {
            try document.put(obj: copy, key: key, value: value)
        }
    }

    private func readItems() throws -> [ItemEntry] {
        let currentHeads = document.heads()
        if let itemsCache, itemsCache.heads == currentHeads {
            return itemsCache.entries
        }
        // This non-Sendable document has one serial owner. All mutations,
        // including writes inside a batch, change the heads used here.
        if let itemsCache, let updated = try updatedItems(itemsCache, to: currentHeads) {
            readItemsUpdateCount += 1
            self.itemsCache = updated
            return updated.entries
        }
        readItemsDecodeCount += 1
        Self.itemDecodes.add(1, ordering: .relaxed)
        if Thread.isMainThread { Self.mainThreadItemDecodes.add(1, ordering: .relaxed) }
        var cache = ItemsCache(heads: currentHeads, entries: [], conflictedKeys: [])
        for key in document.keys(obj: itemsObject).sorted() {
            let decoded = try decodeItem(at: key)
            cache.entries.append(decoded.entry)
            if decoded.conflicted { cache.conflictedKeys.insert(key) }
        }
        itemsCache = cache
        return cache.entries
    }

    /// Reads only the items that changed since the cached heads, which are
    /// always part of this document's history. Every item depends only on
    /// its own entry, so the result matches a full read. Returns nil for a
    /// change it can't place, which falls back to a full read.
    private func updatedItems(
        _ cache: ItemsCache, to heads: Set<ChangeHash>
    ) throws -> ItemsCache? {
        var keys = cache.conflictedKeys
        // Patches are matched by position: one object's ID can be encoded
        // differently in two copies of the same catalog.
        let itemsPath = PathElement(obj: .ROOT, prop: .Key("items"))
        for patch in document.difference(from: cache.heads, to: heads) {
            if patch.path.count > 1, patch.path[0] == itemsPath {
                guard case .Key(let key) = patch.path[1].prop else { return nil }
                keys.insert(key)
                continue
            }
            let prop: Prop?
            switch patch.action {
            case .Put(_, let target, _), .Conflict(_, let target), .Increment(_, let target, _):
                prop = target
            case .DeleteMap(_, let key): prop = .Key(key)
            case .Insert, .SpliceText, .Marks, .DeleteSeq: prop = nil
            }
            if patch.path.isEmpty {
                if prop == .Key("items") { return nil }
            } else if patch.path == [itemsPath] {
                guard case .Key(let key) = prop else { return nil }
                keys.insert(key)
            }
        }
        var byKey = Dictionary(
            uniqueKeysWithValues: cache.entries.map { ($0.item.id.uuidString, $0) })
        var conflictedKeys = cache.conflictedKeys.subtracting(keys)
        for key in keys {
            byKey[key] = nil
            guard try !document.getAll(obj: itemsObject, key: key).isEmpty else { continue }
            let decoded = try decodeItem(at: key)
            byKey[key] = decoded.entry
            if decoded.conflicted { conflictedKeys.insert(key) }
        }
        return ItemsCache(
            heads: heads, entries: byKey.keys.sorted().compactMap { byKey[$0] },
            conflictedKeys: conflictedKeys)
    }

    /// An item ID can hold several copies: two devices that combine the
    /// same notebook at once each copy its items, and every new notebook
    /// adds the welcome note under one fixed ID. Copies of one kind are one
    /// item. Sorted, so every pass over them writes in the same order.
    private func itemCopies(at key: String) throws -> [ObjId] {
        try document.getAll(obj: itemsObject, key: key).map { value in
            guard case .Object(let object, .Map) = value else {
                throw NotebookCatalogError.duplicateIdentity
            }
            return object
        }.sorted { $0.debugDescription < $1.debugDescription }
    }

    /// Fields come from the copy Automerge picks, the same one on every
    /// device. Trash and permanent deletion count when any copy has them,
    /// as they do for concurrent values of one field. Copies that disagree
    /// report the issues a field with several values reports.
    private func decodeItem(at key: String) throws -> (entry: ItemEntry, conflicted: Bool) {
        guard let id = UUID(uuidString: key), key == id.uuidString else {
            throw NotebookCatalogError.duplicateIdentity
        }
        let copies = try itemCopies(at: key)
        guard !copies.isEmpty else { throw NotebookCatalogError.duplicateIdentity }
        let winner = try object(for: id)
        let shown = try decodeCopy(winner, id: id)
        var conflicted = shown.conflicted || copies.count > 1
        var names = shown.names
        var parents = shown.parents
        var orders = try explicitOrders(winner, parentID: shown.item.parentID)
        var trashed = shown.item.isTrashed
        var deleted = shown.item.isPermanentlyDeleted
        for copy in copies where copy != winner {
            let other = try decodeCopy(copy, id: id)
            guard other.item.kind == shown.item.kind else {
                throw NotebookCatalogError.duplicateIdentity
            }
            conflicted = conflicted || other.conflicted
            names.formUnion(other.names)
            parents.formUnion(other.parents)
            orders.formUnion(try explicitOrders(copy, parentID: shown.item.parentID))
            trashed = trashed || other.item.isTrashed
            deleted = deleted || other.item.isPermanentlyDeleted
        }
        var issues = Set<NotebookPlacementIssue>()
        if names.count > 1 { issues.insert(.concurrentRename) }
        if parents.count > 1 { issues.insert(.concurrentMove) }
        if orders.count > 1 { issues.insert(.concurrentReorder) }
        let item = NotebookItem(
            id: id, kind: shown.item.kind, name: shown.item.name,
            parentID: shown.item.parentID, orderKey: shown.item.orderKey,
            isTrashed: trashed, isPermanentlyDeleted: deleted,
            importRootID: shown.item.importRootID, attachment: shown.item.attachment)
        var alternatives = NotebookItemAlternatives()
        if names.count > 1 { alternatives.names = names.sorted() }
        if parents.count > 1 {
            alternatives.parentIDs = parents.sorted {
                ($0?.uuidString ?? "") < ($1?.uuidString ?? "")
            }
        }
        return ((item, issues, alternatives), conflicted)
    }

    private func explicitOrders(_ object: ObjId, parentID: UUID?) throws -> Set<String> {
        Set(try document.getAll(obj: object, key: Self.orderStorageKey(parentID)).map {
            guard case .Scalar(.String(let raw)) = $0 else {
                throw NotebookCatalogError.invalidDocument
            }
            return raw
        })
    }

    private struct DecodedCopy {
        let item: NotebookItem
        let conflicted: Bool
        let names: Set<String>
        let parents: Set<UUID?>
    }

    /// Reads and checks one copy of an item.
    private func decodeCopy(_ object: ObjId, id: UUID) throws -> DecodedCopy {
        var conflicted = false
        guard case .Scalar(.String(let kindValue)) = try document.get(obj: object, key: "kind"),
            let kind = NotebookItemKind(rawValue: kindValue),
            try document.getAll(obj: object, key: "kind").count == 1
        else {
            throw NotebookCatalogError.invalidDocument
        }
        let names = try document.getAll(obj: object, key: "name")
        for value in names {
            guard case .Scalar(.String(let name)) = value else {
                throw NotebookCatalogError.invalidDocument
            }
            do { try NotebookName.validate(name) } catch {
                throw NotebookCatalogError.invalidDocument
            }
        }
        guard case .Scalar(.String(let name)) = try document.get(obj: object, key: "name")
        else {
            throw NotebookCatalogError.invalidDocument
        }
        let parentValues = try document.getAll(obj: object, key: "parent")
        for value in parentValues { _ = try decodeParent(value) }
        guard let parentValue = try document.get(obj: object, key: "parent") else {
            throw NotebookCatalogError.invalidDocument
        }
        let parentID = try decodeParent(parentValue)
        let order = try readOrder(object: object, parentID: parentID, conflicted: &conflicted)
        let visibility = try document.getAll(obj: object, key: "visibility")
        guard !visibility.isEmpty else { throw NotebookCatalogError.invalidDocument }
        var trashed = false
        for value in visibility {
            guard case .Scalar(.String(let token)) = value else {
                throw NotebookCatalogError.invalidDocument
            }
            let parts = token.split(separator: ":")
            guard parts.count == 2, ["active", "trash"].contains(parts[0]),
                UUID(uuidString: String(parts[1])) != nil
            else {
                throw NotebookCatalogError.invalidDocument
            }
            if parts[0] == "trash" { trashed = true }
        }
        let deleted = try document.getAll(obj: object, key: "permanentlyDeleted")
        guard deleted.allSatisfy({ $0 == .Scalar(.Boolean(true)) }) else {
            throw NotebookCatalogError.invalidDocument
        }
        let revisions = try document.getAll(obj: object, key: "placementRevision")
        for value in revisions {
            guard case .Scalar(.String(let token)) = value,
                  let revision = UUID(uuidString: token),
                  revision.uuidString == token else {
                throw NotebookCatalogError.invalidDocument
            }
        }
        if [names, parentValues, visibility, deleted, revisions].contains(where: { $0.count > 1 }) {
            conflicted = true
        }
        let item = NotebookItem(
            id: id, kind: kind, name: name,
            parentID: parentID, orderKey: order, isTrashed: trashed,
            isPermanentlyDeleted: !deleted.isEmpty,
            importRootID: try readImportRootID(object, conflicted: &conflicted),
            attachment: try readAttachment(object, kind: kind))
        return DecodedCopy(
            item: item, conflicted: conflicted,
            names: Set(try names.map {
                guard case .Scalar(.String(let name)) = $0 else {
                    throw NotebookCatalogError.invalidDocument
                }
                return name
            }),
            parents: Set(try parentValues.map(decodeParent)))
    }

    /// Attachment fields are written once, with the item, so each has
    /// exactly one value. Only a catalog of format 2 or later may hold them.
    private func readAttachment(
        _ object: ObjId, kind: NotebookItemKind
    ) throws -> NotebookAttachmentContent? {
        let hashes = try document.getAll(obj: object, key: "attachmentSHA256")
        let sizes = try document.getAll(obj: object, key: "attachmentByteCount")
        guard kind == .attachment else {
            guard hashes.isEmpty, sizes.isEmpty else { throw NotebookCatalogError.invalidDocument }
            return nil
        }
        guard try Self.schemaVersion(of: document) >= 2,
              hashes.count == 1, sizes.count == 1,
              case .Scalar(.String(let hash)) = hashes.first,
              case .Scalar(.Uint(let size)) = sizes.first, size <= UInt64(Int64.max),
              let content = try? NotebookAttachmentContent(sha256: hash, byteCount: Int64(size))
        else { throw NotebookCatalogError.invalidDocument }
        return content
    }

    private func readImportRootID(_ object: ObjId, conflicted: inout Bool) throws -> UUID? {
        let values = try document.getAll(obj: object, key: "importRootID")
        guard !values.isEmpty else { return nil }
        if values.count > 1 { conflicted = true }
        for value in values {
            switch value {
            case .Scalar(.Null): break
            case .Scalar(.String(let raw)):
                guard let id = UUID(uuidString: raw), id.uuidString == raw else {
                    throw NotebookCatalogError.invalidDocument
                }
            default:
                throw NotebookCatalogError.invalidDocument
            }
        }
        switch try document.get(obj: object, key: "importRootID") {
        case .Scalar(.Null): return nil
        case .Scalar(.String(let raw)):
            guard let id = UUID(uuidString: raw), id.uuidString == raw else {
                throw NotebookCatalogError.invalidDocument
            }
            return id
        default:
            throw NotebookCatalogError.invalidDocument
        }
    }

    private func decodeParent(_ value: Value) throws -> UUID? {
        if case .Scalar(.Null) = value { return nil }
        if case .Scalar(.String(let text)) = value, let id = UUID(uuidString: text) { return id }
        throw NotebookCatalogError.invalidDocument
    }

    private func ensureOrder(
        parentID: UUID?,
        excluding excludedID: UUID? = nil
    ) throws {
        try ensureOrder(
            parentID: parentID,
            excluding: excludedID.map { [$0] } ?? []
        )
    }

    private func ensureOrder(
        parentID: UUID?,
        excluding excludedIDs: Set<UUID>
    ) throws {
        let children = try orderedChildren(parentID: parentID, inTrash: false)
            .filter {
                $0.item.parentID == parentID
                    && !excludedIDs.contains($0.item.id)
            }
        let ids = children.filter { $0.item.orderKey == nil }.map(\.item.id)
        guard !ids.isEmpty else { return }
        let lower = children.last { $0.item.orderKey != nil }?.item.orderKey
        let ranks = try NotebookOrderKeyFactory.distribute(
            itemIDs: ids, lower: lower, upper: nil
        )
        for id in ids {
            try writeOrderSeed(ranks[id]!, parentID: parentID, id: id)
        }
    }

    private func readOrder(
        object: ObjId,
        parentID: UUID?,
        conflicted: inout Bool
    ) throws -> NotebookOrderKey? {
        for key in document.keys(obj: object)
        where key.hasPrefix("order:") || key.hasPrefix("orderSeed:") {
            guard Self.decodeOrderParent(key) != nil else {
                throw NotebookCatalogError.invalidDocument
            }
            let values = try document.getAll(obj: object, key: key)
            if values.count > 1 { conflicted = true }
            for value in values {
                guard case .Scalar(.String(let rawValue)) = value,
                      NotebookOrderKey(rawValue: rawValue) != nil else {
                    throw NotebookCatalogError.invalidDocument
                }
            }
        }
        let explicitKey = Self.orderStorageKey(parentID)
        let explicit = try document.getAll(obj: object, key: explicitKey)
        if !explicit.isEmpty {
            guard case .Scalar(.String(let rawValue)) = try document.get(
                obj: object, key: explicitKey
            ), let order = NotebookOrderKey(rawValue: rawValue) else {
                throw NotebookCatalogError.invalidDocument
            }
            return order
        }
        let seedKey = Self.orderSeedStorageKey(parentID)
        let seeds = try document.getAll(obj: object, key: seedKey)
        guard !seeds.isEmpty else { return nil }
        guard case .Scalar(.String(let rawValue)) = try document.get(
            obj: object, key: seedKey
        ), let order = NotebookOrderKey(rawValue: rawValue) else {
            throw NotebookCatalogError.invalidDocument
        }
        return order
    }

    private func writeOrder(
        _ order: NotebookOrderKey,
        parentID: UUID?,
        object: ObjId
    ) throws {
        try document.put(
            obj: object,
            key: Self.orderStorageKey(parentID),
            value: .String(order.rawValue)
        )
    }

    private func writeOrder(_ order: NotebookOrderKey, parentID: UUID?, id: UUID) throws {
        try put(id, key: Self.orderStorageKey(parentID), value: .String(order.rawValue))
    }

    private func writeOrderSeed(_ order: NotebookOrderKey, parentID: UUID?, id: UUID) throws {
        try put(id, key: Self.orderSeedStorageKey(parentID), value: .String(order.rawValue))
    }

    /// One token per change, written to every copy, so undo can check it.
    @discardableResult
    private func writePlacementRevision(id: UUID) throws -> String {
        let token = UUID().uuidString
        try put(id, key: "placementRevision", value: .String(token))
        return token
    }

    private func normalizedActiveSelection(_ ids: [UUID]) throws -> [UUID] {
        guard !ids.isEmpty else {
            throw NotebookBrowserChangeError.invalidSelection
        }
        var unique: [UUID] = []
        var supplied = Set<UUID>()
        for id in ids where supplied.insert(id).inserted { unique.append(id) }
        let placements = try placements()
        let byID = Dictionary(
            uniqueKeysWithValues: placements.map { ($0.item.id, $0) }
        )
        guard unique.allSatisfy({ byID[$0]?.isInTrash == false }) else {
            throw NotebookBrowserChangeError.invalidSelection
        }
        return unique.filter { id in
            var parent = byID[id]?.parentID
            while let candidate = parent {
                if supplied.contains(candidate) { return false }
                parent = byID[candidate]?.parentID
            }
            return true
        }
    }

    private func validateBatchMove(
        _ ids: [UUID],
        to parentID: UUID?
    ) throws {
        let placements = try placements()
        let byID = Dictionary(
            uniqueKeysWithValues: placements.map { ($0.item.id, $0) }
        )
        if let parentID {
            let liveByID = Dictionary(
                uniqueKeysWithValues: try items()
                    .filter { !$0.isPermanentlyDeleted }
                    .map { ($0.id, $0) })
            guard let destination = byID[parentID],
                  destination.item.kind == .folder,
                  !destination.isInTrash,
                  hasRestorableAncestry(parentID, itemsByID: liveByID)
            else {
                throw NotebookBrowserChangeError.invalidDestination
            }
        }
        var parents = Dictionary(
            uniqueKeysWithValues: placements.map { ($0.item.id, $0.parentID) }
        )
        for id in ids { parents[id] = .some(parentID) }
        for id in parents.keys {
            var seen = Set<UUID>()
            var next: UUID? = id
            while let current = next {
                guard seen.insert(current).inserted,
                      parents.keys.contains(current) else {
                    throw NotebookBrowserChangeError.invalidDestination
                }
                next = parents[current] ?? nil
            }
        }
    }

    private func applyBatchMove(
        _ ids: [UUID],
        to parentID: UUID?,
        before beforeID: UUID?
    ) throws {
        let moving = Set(ids)
        let byID = Dictionary(
            uniqueKeysWithValues: try items().map { ($0.id, $0) }
        )
        var sourceParents = Set<UUID?>()
        for id in ids {
            guard let item = byID[id] else {
                throw NotebookBrowserChangeError.invalidSelection
            }
            sourceParents.insert(item.parentID)
        }
        for sourceParent in sourceParents {
            // Keep an effective source rank on each moved legacy item. Undoing
            // can then reveal the original relative position without rewriting
            // unrelated source siblings.
            try ensureOrder(parentID: sourceParent)
        }
        try ensureOrder(parentID: parentID, excluding: moving)
        let remaining = try orderedChildren(
            parentID: parentID, inTrash: false
        ).filter {
            $0.item.parentID == parentID && !moving.contains($0.item.id)
        }
        let insertionIndex: Int
        if let beforeID {
            guard let index = remaining.firstIndex(where: {
                $0.item.id == beforeID
            }) else {
                throw NotebookBrowserChangeError.invalidDestination
            }
            insertionIndex = index
        } else {
            insertionIndex = remaining.endIndex
        }
        let ranks = try NotebookOrderKeyFactory.distribute(
            itemIDs: ids,
            lower: insertionIndex > remaining.startIndex
                ? remaining[insertionIndex - 1].item.orderKey : nil,
            upper: insertionIndex < remaining.endIndex
                ? remaining[insertionIndex].item.orderKey : nil
        )
        for id in ids {
            try put(id, key: "parent", value: parentID.map { .String($0.uuidString) } ?? .Null)
            try writeOrder(ranks[id]!, parentID: parentID, id: id)
            try writePlacementRevision(id: id)
        }
        try refreshImportRoots(for: ids)
    }

    /// Keep the synchronized import scope aligned with the containing imported
    /// root after local moves. Root entries retain their identity when moved;
    /// ordinary descendants inherit the destination parent's scope.
    private func refreshImportRoots(for movedIDs: [UUID]) throws {
        let live = try items().filter { !$0.isPermanentlyDeleted }
        let byID = Dictionary(uniqueKeysWithValues: live.map { ($0.id, $0) })
        let children = Dictionary(grouping: live.compactMap { item -> (UUID, UUID)? in
            item.parentID.map { ($0, item.id) }
        }, by: { $0.0 })
        func visit(_ id: UUID, inherited: UUID?, visited: inout Set<UUID>) throws {
            guard visited.insert(id).inserted, let item = byID[id] else { return }
            let scope = item.importRootID == item.id ? item.id : inherited
            try setImportRootID(scope, for: id)
            for (_, childID) in children[id] ?? [] {
                try visit(childID, inherited: scope, visited: &visited)
            }
        }
        var visited = Set<UUID>()
        for id in movedIDs {
            guard let item = byID[id] else { continue }
            let parentScope = item.parentID.flatMap { byID[$0]?.importRootID }
            try visit(id, inherited: parentScope, visited: &visited)
        }
    }

    private func setImportRootID(_ id: UUID?, for itemID: UUID) throws {
        try put(itemID, key: "importRootID", value: id.map { .String($0.uuidString) } ?? .Null)
    }

    /// A field's state, when every copy of the item holds the same one. A
    /// copy without the field differs from one that has it.
    private func registerState(
        id: UUID,
        key: String
    ) throws -> NotebookBrowserRegisterState {
        let states = try copies(for: id).map { try registerState(object: $0, key: key) }
        guard let first = states.first, states.allSatisfy({ $0 == first }) else {
            return NotebookBrowserRegisterState(values: [], copiesDiffer: true)
        }
        return first
    }

    private func registerState(
        object: ObjId,
        key: String
    ) throws -> NotebookBrowserRegisterState {
        let atoms = try document.getAll(obj: object, key: key).map { value in
            switch value {
            case .Scalar(.Null):
                return NotebookBrowserRegisterState.Atom.null
            case .Scalar(.String(let text)):
                return NotebookBrowserRegisterState.Atom.string(text)
            default:
                throw NotebookCatalogError.invalidDocument
            }
        }.sorted { left, right in
            func key(_ atom: NotebookBrowserRegisterState.Atom) -> String {
                switch atom {
                case .null: "0"
                case .string(let text): "1" + text
                }
            }
            return key(left) < key(right)
        }
        return NotebookBrowserRegisterState(values: atoms)
    }

    private func writeRegisterState(
        _ state: NotebookBrowserRegisterState,
        id: UUID,
        key: String
    ) throws {
        guard state.isRestorable else {
            throw NotebookBrowserChangeError.undoUnavailable
        }
        guard let value = state.values.first else {
            for copy in try copies(for: id) where try document.get(obj: copy, key: key) != nil {
                try document.delete(obj: copy, key: key)
            }
            return
        }
        switch value {
        case .null:
            try put(id, key: key, value: .Null)
        case .string(let text):
            try put(id, key: key, value: .String(text))
        }
    }

    /// A field with one string value, the same on every copy of the item.
    private func singletonString(id: UUID, key: String) throws -> String {
        let values = try copies(for: id).map { try document.getAll(obj: $0, key: key) }
        guard let first = values.first, first.count == 1,
              values.allSatisfy({ $0 == first }),
              case .Scalar(.String(let value)) = first.first else {
            throw NotebookCatalogError.invalidDocument
        }
        return value
    }

    private func validateUndo(_ receipt: NotebookBrowserUndo) throws {
        guard !receipt.itemIDs.isEmpty else {
            throw NotebookBrowserChangeError.staleUndo
        }
        let live = Dictionary(
            uniqueKeysWithValues: try items().map { ($0.id, $0) }
        )
        guard receipt.itemIDs.allSatisfy({
            live[$0]?.isPermanentlyDeleted == false
        }) else {
            throw NotebookBrowserChangeError.staleUndo
        }
        do {
            for change in receipt.exactChanges {
                guard change.before.isRestorable,
                      try registerState(id: change.itemID, key: change.key)
                        == change.after else {
                    throw NotebookBrowserChangeError.staleUndo
                }
            }
            for change in receipt.visibilityChanges {
                let expected = NotebookBrowserRegisterState(
                    values: [.string(change.afterToken)]
                )
                guard try registerState(id: change.itemID, key: "visibility")
                    == expected else {
                    throw NotebookBrowserChangeError.staleUndo
                }
            }
            for (id, revision) in receipt.expectedPlacementRevisions {
                guard try singletonString(
                    id: id, key: "placementRevision"
                ) == revision else {
                    throw NotebookBrowserChangeError.staleUndo
                }
            }
            try validateProspectiveUndoGraph(receipt)
        } catch is NotebookBrowserChangeError {
            throw NotebookBrowserChangeError.staleUndo
        } catch {
            throw NotebookBrowserChangeError.staleUndo
        }
    }

    private func validateProspectiveUndoGraph(
        _ receipt: NotebookBrowserUndo
    ) throws {
        let parentChanges = receipt.exactChanges.filter { $0.key == "parent" }
        // Visibility compensation intentionally preserves surrounding Trash
        // and recovery state. Only a move changes ancestry.
        guard !parentChanges.isEmpty else { return }
        let liveItems = try items().filter { !$0.isPermanentlyDeleted }
        let byID = Dictionary(
            uniqueKeysWithValues: liveItems.map { ($0.id, $0) }
        )
        var parents = Dictionary(
            uniqueKeysWithValues: liveItems.map { ($0.id, $0.parentID) }
        )
        for change in parentChanges {
            guard change.before.values.count == 1 else {
                throw NotebookBrowserChangeError.staleUndo
            }
            let parentID: UUID?
            switch change.before.values[0] {
            case .null:
                parentID = nil
            case .string(let value):
                guard let id = UUID(uuidString: value),
                      id.uuidString == value else {
                    throw NotebookBrowserChangeError.staleUndo
                }
                parentID = id
            }
            parents[change.itemID] = .some(parentID)
        }

        for change in parentChanges {
            var seen = Set<UUID>()
            var next: UUID? = change.itemID
            var isSelectedRoot = true
            while let current = next {
                guard seen.insert(current).inserted,
                      let item = byID[current] else {
                    throw NotebookBrowserChangeError.staleUndo
                }
                if !isSelectedRoot {
                    guard item.kind == .folder, !item.isTrashed else {
                        throw NotebookBrowserChangeError.staleUndo
                    }
                }
                isSelectedRoot = false
                next = parents[current] ?? nil
            }
        }
    }

    private func hasRestorableAncestry(
        _ id: UUID,
        itemsByID: [UUID: NotebookItem]
    ) -> Bool {
        var seen = Set<UUID>()
        var next: UUID? = id
        var isSelectedRoot = true
        while let current = next {
            guard seen.insert(current).inserted,
                  let item = itemsByID[current] else {
                return false
            }
            if !isSelectedRoot,
               item.kind != .folder || item.isTrashed {
                return false
            }
            isSelectedRoot = false
            next = item.parentID
        }
        return true
    }

    private static func orderStorageKey(_ parentID: UUID?) -> String {
        "order:" + (parentID?.uuidString ?? "root")
    }

    private static func orderSeedStorageKey(_ parentID: UUID?) -> String {
        "orderSeed:" + (parentID?.uuidString ?? "root")
    }

    /// A non-nil return means the storage-key suffix is valid. The outer
    /// optional distinguishes an invalid suffix from the valid root scope.
    private static func decodeOrderParent(_ key: String) -> UUID?? {
        let prefix = key.hasPrefix("orderSeed:") ? "orderSeed:" : "order:"
        let suffix = String(key.dropFirst(prefix.count))
        if suffix == "root" { return .some(nil) }
        guard let id = UUID(uuidString: suffix), suffix == id.uuidString else {
            return nil
        }
        return .some(id)
    }
}
