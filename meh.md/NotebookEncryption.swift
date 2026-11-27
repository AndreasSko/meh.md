import Foundation
import LocalAuthentication
import NoteCore
import Observation
import Security

/// When Face ID (Touch ID on the Mac) is asked for.
enum NotebookFaceIDMoment: String, CaseIterable, Identifiable {
    /// Opening meh.md: one check opens the app and every saved password.
    case openingApp
    /// Opening a locked note: each note asks when it is opened.
    case openingNote

    var id: String { rawValue }
}

/// How long unlocked notes stay unlocked after leaving the app.
enum NotebookRelockDelay: Int, CaseIterable, Identifiable {
    case immediately = 0
    case oneMinute = 60
    case fiveMinutes = 300
    case fifteenMinutes = 900

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .immediately: String(localized: "When Leaving the App")
        case .oneMinute: String(localized: "After 1 Minute")
        case .fiveMinutes: String(localized: "After 5 Minutes")
        case .fifteenMinutes: String(localized: "After 15 Minutes")
        }
    }
}

/// Password keys saved on this device. Each is a Keychain item for this
/// device only, readable after Face ID, Touch ID or the device passcode. It
/// is never synced, not even through iCloud Keychain.
struct NotebookSavedPasswords {
    static let service = "de.andreas-sk.meh-md.note-passwords"
    let defaults: UserDefaults

    /// Which passwords are saved, without asking for Face ID. The keys
    /// themselves stay in the Keychain.
    var savedIDs: Set<UUID> {
        Set((defaults.stringArray(forKey: Self.savedKey) ?? []).compactMap(UUID.init(uuidString:)))
    }

    func save(_ key: Data, for id: UUID) throws {
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(
            nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, .userPresence, &error
        ) else { throw NotebookSavedPasswordError.unavailable }
        SecItemDelete(query(for: id) as CFDictionary)
        var attributes = query(for: id)
        attributes[kSecValueData] = key
        attributes[kSecAttrAccessControl] = access
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else {
            // Without a device passcode the access control can't be met.
            throw status == errSecAuthFailed || status == errSecParam
                ? NotebookSavedPasswordError.unavailable : NotebookSavedPasswordError.status(status)
        }
        setSaved(savedIDs.union([id]))
    }

    func remove(_ id: UUID) {
        SecItemDelete(query(for: id) as CFDictionary)
        setSaved(savedIDs.subtracting([id]))
    }

    /// Reads saved keys after one Face ID, Touch ID or passcode check.
    /// Keys that are gone, for example after Face ID changed, are dropped.
    @MainActor
    func load(_ ids: Set<UUID>, reason: String) async throws -> [UUID: Data] {
        let wanted = ids.intersection(savedIDs)
        guard !wanted.isEmpty else { return [:] }
        let context = LAContext()
        try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
        var keys: [UUID: Data] = [:]
        for id in wanted {
            var request = query(for: id)
            request[kSecReturnData] = true
            request[kSecUseAuthenticationContext] = context
            var result: CFTypeRef?
            let status = SecItemCopyMatching(request as CFDictionary, &result)
            if status == errSecSuccess, let data = result as? Data {
                keys[id] = data
            } else if status == errSecItemNotFound {
                setSaved(savedIDs.subtracting([id]))
            }
        }
        return keys
    }

    private static let savedKey = "encryption.savedPasswordIDs"

    private func setSaved(_ ids: Set<UUID>) {
        defaults.set(ids.map(\.uuidString).sorted(), forKey: Self.savedKey)
    }

    private func query(for id: UUID) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: Self.service,
            kSecAttrAccount: id.uuidString,
            kSecUseDataProtectionKeychain: true,
            kSecAttrSynchronizable: false,
        ]
    }
}

enum NotebookSavedPasswordError: Error, LocalizedError {
    case unavailable
    case status(OSStatus)

    var errorDescription: String? {
        switch self {
        case .unavailable:
            String(localized: "The password couldn’t be saved on this device. A device passcode is needed.")
        case .status(let status):
            String(localized: "The password couldn’t be saved on this device (\(status)).")
        }
    }
}

/// Unlocking, locking again, and the app lock, for every window.
@MainActor
@Observable
final class NotebookEncryptionController {
    static let faceIDMomentKey = "encryption.faceIDMoment"
    static let relockDelayKey = "encryption.relockDelay"
    static let lastUsedPasswordKey = "encryption.lastUsedPassword"

    let defaults: UserDefaults
    @ObservationIgnored let savedPasswords: NotebookSavedPasswords
    /// Face ID when opening meh.md is on and the app waits for it.
    private(set) var isAppLocked = false
    /// Covers windows while the app is away, so the app switcher's snapshot
    /// shows no note text before notes have locked.
    private(set) var isCovered = false
    @ObservationIgnored private var isUnlockingApp = false
    private(set) var savedPasswordIDs: Set<UUID>
    @ObservationIgnored private var backgroundedAt: Date?
    /// The lock started when the app left; the cover stays until it's done.
    @ObservationIgnored private var departureLock: Task<Void, Never>?
    @ObservationIgnored private var checkedAppLockAtLaunch = false

    init(defaults: UserDefaults) {
        self.defaults = defaults
        savedPasswords = NotebookSavedPasswords(defaults: defaults)
        savedPasswordIDs = savedPasswords.savedIDs
    }

    var faceIDMoment: NotebookFaceIDMoment {
        get {
            access(keyPath: \.faceIDMoment)
            return defaults.string(forKey: Self.faceIDMomentKey)
                .flatMap(NotebookFaceIDMoment.init(rawValue:)) ?? .openingNote
        }
        set {
            withMutation(keyPath: \.faceIDMoment) {
                defaults.set(newValue.rawValue, forKey: Self.faceIDMomentKey)
            }
        }
    }

    var relockDelay: NotebookRelockDelay {
        get {
            access(keyPath: \.relockDelay)
            return NotebookRelockDelay(rawValue: defaults.integer(forKey: Self.relockDelayKey))
                ?? .immediately
        }
        set {
            withMutation(keyPath: \.relockDelay) {
                defaults.set(newValue.rawValue, forKey: Self.relockDelayKey)
            }
        }
    }

    func isSaved(_ passwordID: UUID) -> Bool { savedPasswordIDs.contains(passwordID) }

    /// The password encrypted with last, offered first next time.
    var lastUsedPasswordID: UUID? {
        get { defaults.string(forKey: Self.lastUsedPasswordKey).flatMap(UUID.init(uuidString:)) }
        set { defaults.set(newValue?.uuidString, forKey: Self.lastUsedPasswordKey) }
    }

    /// Saves an unlocked password on this device.
    func save(_ passwordID: UUID, from replica: NotebookReplica) throws {
        guard let key = replica.passwordKey(passwordID) else {
            throw NotebookEncryptionError.passwordLocked(passwordID)
        }
        try savedPasswords.save(key, for: passwordID)
        savedPasswordIDs = savedPasswords.savedIDs
    }

    func removeSaved(_ passwordID: UUID) {
        savedPasswords.remove(passwordID)
        savedPasswordIDs = savedPasswords.savedIDs
    }

    /// Opens a password with Face ID when it is saved here. Returns false
    /// when it isn't, so the caller asks for the password instead.
    func unlockWithSavedKey(_ passwordID: UUID, replica: NotebookReplica) async throws -> Bool {
        guard isSaved(passwordID) else { return false }
        let keys = try await savedPasswords.load(
            [passwordID], reason: String(localized: "Open your encrypted note"))
        savedPasswordIDs = savedPasswords.savedIDs
        guard let key = keys[passwordID] else { return false }
        if replica.unlock(password: passwordID, savedKey: key) { return true }
        // The password changed elsewhere; the saved key is of no use.
        removeSaved(passwordID)
        return false
    }

    /// The app lock is on when Face ID is asked for when opening meh.md and
    /// there is something to unlock.
    private func needsAppLock(_ replica: NotebookReplica) -> Bool {
        faceIDMoment == .openingApp && !replica.encryption.allPasswords.isEmpty
    }

    func notebookOpened(_ replica: NotebookReplica) {
        guard !checkedAppLockAtLaunch else { return }
        checkedAppLockAtLaunch = true
        if needsAppLock(replica) { isAppLocked = true }
    }

    /// One check opens the app and every password saved here.
    func unlockApp(_ replica: NotebookReplica) async {
        // Every window shows the lock screen; one check is enough.
        guard isAppLocked, !isUnlockingApp else { return }
        isUnlockingApp = true
        defer { isUnlockingApp = false }
        let ids = Set(replica.encryption.allPasswords.map(\.id))
        do {
            if ids.isDisjoint(with: savedPasswordIDs) {
                _ = try await LAContext().evaluatePolicy(
                    .deviceOwnerAuthentication,
                    localizedReason: String(localized: "Open meh.md"))
            } else {
                let keys = try await savedPasswords.load(
                    ids, reason: String(localized: "Open meh.md"))
                for (id, key) in keys where !replica.unlock(password: id, savedKey: key) {
                    removeSaved(id)
                }
                savedPasswordIDs = savedPasswords.savedIDs
            }
            isAppLocked = false
        } catch {
            // Cancelled or failed: the lock screen stays.
        }
    }

    /// Returns the notes that stay open because what was typed in them
    /// couldn't be saved.
    @discardableResult
    func lockNow(_ replica: NotebookReplica) async -> Set<UUID> {
        let unsaved = await replica.lockAll()
        if needsAppLock(replica) { isAppLocked = true }
        return unsaved
    }

    /// Every window went to the background. Inactive alone, as during a
    /// Face ID check or with Control Center open, doesn't count.
    /// A Face ID check in progress doesn't keep notes open: leaving during
    /// it counts like any other departure.
    func appEnteredBackground(_ replica: NotebookReplica?) {
        guard let replica, backgroundedAt == nil else { return }
        backgroundedAt = Date()
        guard relockDelay == .immediately else { return }
        if !replica.unlockedPasswordIDs.isEmpty || needsAppLock(replica) { isCovered = true }
        departureLock = Task { await lockNow(replica) }
    }

    /// A window is active again: notes lock if the app was away long enough.
    func appBecameActive(_ replica: NotebookReplica?) {
        if let lock = departureLock {
            // Every window that becomes active waits for the same lock, so
            // none uncovers a note before it has locked.
            Task {
                await lock.value
                // Away again meanwhile: that departure's lock uncovers.
                guard departureLock == lock else { return }
                departureLock = nil
                isCovered = false
            }
        } else {
            isCovered = false
        }
        guard let replica, let since = backgroundedAt else { return }
        backgroundedAt = nil
        guard relockDelay != .immediately,
              Date().timeIntervalSince(since) >= TimeInterval(relockDelay.rawValue) else { return }
        Task { await lockNow(replica) }
    }
}
