import Foundation
import Network
import Observation

/// When this device downloads files that other devices added.
enum NotebookFileDownloads: String, CaseIterable, Identifiable, Sendable {
    case always, withNote, whenOpened

    var id: Self { self }

    var title: String {
        switch self {
        case .always: String(localized: "Always")
        case .withNote: String(localized: "With the Note")
        case .whenOpened: String(localized: "When Opened")
        }
    }

    var detail: String {
        switch self {
        case .always: String(localized: "Every file, as soon as it syncs")
        case .withNote: String(localized: "When you open a note that includes it")
        case .whenOpened: String(localized: "Only when you open the file itself")
        }
    }
}

/// Whether the network asks apps to use less data, as Low Data Mode does.
/// Downloads nobody asked for wait while it does.
@MainActor
@Observable
final class NotebookNetworkMonitor {
    private(set) var isConstrained = false
    /// False until the first update: right after starting, the path may
    /// still say unconstrained in Low Data Mode.
    private(set) var isKnown = false
    /// Called when Low Data Mode starts or ends, or the network returns.
    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored private var monitor: NWPathMonitor?
    @ObservationIgnored private var isSatisfied = true

    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        #if DEBUG
        // Simulators have no Low Data Mode switch.
        if environment["MEH_LOW_DATA_MODE"] == "1" {
            isConstrained = true
            isKnown = true
            return
        }
        #endif
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let constrained = path.isConstrained
            let satisfied = path.status == .satisfied
            Task { @MainActor in self?.update(constrained: constrained, satisfied: satisfied) }
        }
        monitor.start(queue: DispatchQueue(label: "meh.md.network-monitor"))
        self.monitor = monitor
    }

    isolated deinit { monitor?.cancel() }

    private func update(constrained: Bool, satisfied: Bool) {
        let changed = !isKnown || isConstrained != constrained || (!isSatisfied && satisfied)
        if isConstrained != constrained { isConstrained = constrained }
        if !isKnown { isKnown = true }
        isSatisfied = satisfied
        if changed { onChange?() }
    }
}

struct NotebookFileDownloadProgress: Equatable, Sendable {
    var count = 0
    var storedCount = 0
    var byteCount: Int64 = 0
    var missingByteCount: Int64 = 0
}
