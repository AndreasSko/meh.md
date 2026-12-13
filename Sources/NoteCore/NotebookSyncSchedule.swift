/// Determines when a pending notebook sync should begin.
///
/// Callers supply monotonic timestamps, which keeps this policy independent of
/// clocks and timer implementations.
public struct NotebookSyncSchedule: Sendable {
    private let idleDelay: Duration
    private let maximumDelay: Duration
    private let coalescingDelay: Duration
    private var lastEdit: Duration?
    private var firstRequest: Duration?
    private var latestRequest: Duration?
    private var hasUnsyncedEdit = false
    /// Set once editing is clearly over, so the pass skips the idle wait.
    private var isEditingFinished = false

    public var hasPending: Bool { firstRequest != nil }

    public init(
        idleDelay: Duration = .seconds(5),
        maximumDelay: Duration = .seconds(60),
        coalescingDelay: Duration = .milliseconds(750)
    ) {
        self.idleDelay = idleDelay
        self.maximumDelay = maximumDelay
        self.coalescingDelay = coalescingDelay
    }

    public mutating func noteEdited(at time: Duration) {
        lastEdit = time
        hasUnsyncedEdit = true
    }

    /// Starts the pending pass soon when edits since the last pass are
    /// waiting for the idle delay. Edits after `editedBefore` belong to new
    /// typing, so they keep the idle delay. Returns whether it changed
    /// anything.
    @discardableResult
    public mutating func finishEditing(
        at time: Duration, editedBefore: Duration? = nil
    ) -> Bool {
        guard hasUnsyncedEdit, !isEditingFinished else { return false }
        if let editedBefore, let lastEdit, lastEdit > editedBefore { return false }
        // An existing request keeps its earlier deadline.
        if !hasPending { request(at: time) }
        isEditingFinished = true
        return true
    }

    public mutating func request(at time: Duration) {
        if firstRequest == nil { firstRequest = time }
        latestRequest = time
    }

    @discardableResult
    public mutating func takePending() -> Bool {
        guard hasPending else { return false }
        clearPending()
        return true
    }

    public mutating func clearPending() {
        firstRequest = nil
        latestRequest = nil
        hasUnsyncedEdit = false
        isEditingFinished = false
    }

    public func delay(at now: Duration) -> Duration? {
        guard let firstRequest, let latestRequest else { return nil }
        let idleDeadline = isEditingFinished
            ? latestRequest
            : lastEdit.map { $0 + idleDelay } ?? latestRequest
        let deadline = min(
            max(idleDeadline, latestRequest + coalescingDelay),
            firstRequest + maximumDelay
        )
        return max(.zero, deadline - now)
    }
}
