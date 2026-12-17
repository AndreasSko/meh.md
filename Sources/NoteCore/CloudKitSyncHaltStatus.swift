import Foundation
import Synchronization

extension SyncHaltStatus {
    /// Maps a CloudKit transport failure to the reason it halted.
    init(cloudKitError error: any Error) {
        if let failure = error as? CloudKitStateWriteFailure {
            underlyingError = failure.underlyingError
            reason = .localStorageFailure
            isRecoverable = failure.isRecoverable
        } else if error is CancellationError
                    || error is CloudKitSavedRecordsFailedVerification {
            underlyingError = error
            reason = .interrupted
            isRecoverable = true
        } else if error as? SyncError == .scopeChanged
                    || error as? CloudKitSyncTransportError == .signedOut {
            // Signing in again is checked like any account change: the
            // transport is rebuilt only for the account it was bound to.
            underlyingError = error
            reason = .accountChanged
            isRecoverable = false
        } else if let syncError = error as? SyncError,
                  case .updateRequired = syncError {
            underlyingError = error
            reason = .updateRequired
            isRecoverable = false
        } else if let error = error as? CloudKitSyncTransportError {
            underlyingError = error
            switch error {
            case .corruptState: reason = .corruptState
            case .invalidRemoteRecord: reason = .invalidRemoteRecord
            case .unexpectedDeletion: reason = .unexpectedDeletion
            default: reason = .other
            }
            isRecoverable = false
        } else {
            underlyingError = error
            reason = .other
            isRecoverable = false
        }
    }
}

/// Indicates that encoding and validation succeeded but persisting the next
/// transport state failed. A fresh instance must reload the prior disk state.
struct CloudKitStateWriteFailure: Error, LocalizedError {
    let underlyingError: any Error

    var errorDescription: String? {
        String(localized: "Could not save iCloud sync progress: \(underlyingError.localizedDescription)")
    }

    var isRecoverable: Bool {
        Self.isRecoverable(underlyingError as NSError)
    }

    private static func isRecoverable(_ error: NSError) -> Bool {
        if error.domain == NSPOSIXErrorDomain {
            return [ENOSPC, EROFS, EACCES, EPERM]
                .map(Int.init).contains(error.code)
        }
        if error.domain == NSCocoaErrorDomain {
            if [
                CocoaError.fileWriteOutOfSpace.rawValue,
                CocoaError.fileWriteVolumeReadOnly.rawValue,
                CocoaError.fileWriteNoPermission.rawValue,
            ].contains(error.code) {
                return true
            }
        }
        if let cause = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isRecoverable(cause)
        }
        return false
    }
}

/// A saved record failed this build's deferred check. A new transport
/// opening the same state sets it aside as damaged, so no user action is
/// needed.
struct CloudKitSavedRecordsFailedVerification: Error, LocalizedError {
    let underlyingError: any Error

    var errorDescription: String? {
        String(localized: "Saved iCloud sync data failed a check and will be fetched again.")
    }
}

/// Set by the state store when its saved records fail this build's check,
/// so the transport halts even when the check ran inside another operation.
final class CloudKitSavedRecordsCheck: Sendable {
    private let stored = Mutex<CloudKitSavedRecordsFailedVerification?>(nil)

    var failure: CloudKitSavedRecordsFailedVerification? { stored.withLock { $0 } }

    func latch(_ failure: CloudKitSavedRecordsFailedVerification) {
        stored.withLock { if $0 == nil { $0 = failure } }
    }
}

struct CloudKitRetiredTransportError: Error, LocalizedError {
    var errorDescription: String? {
        String(localized: "This iCloud sync connection has been replaced.")
    }
}

/// A synchronous signal from the storage actor to the transport's final batch
/// guard. The lock protects only this value; no disk I/O runs under the lock.
final class CloudKitWriteHealth: @unchecked Sendable {
    private let lock = NSLock()
    private var storedFailure: CloudKitStateWriteFailure?

    var failure: CloudKitStateWriteFailure? {
        lock.withLock { storedFailure }
    }

    func latch(_ failure: CloudKitStateWriteFailure) {
        lock.withLock {
            if storedFailure == nil { storedFailure = failure }
        }
    }
}
