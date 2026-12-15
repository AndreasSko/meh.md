import NoteCore
import SwiftUI

#if DEBUG
/// Lets UI tests wait until the notebook has no write, load or sync
/// running, instead of waiting a fixed time. Only preview runs show it.
struct NotebookUITestActivity: ViewModifier {
    let scene: NotebookSceneState
    private static let isShown = ProcessInfo.processInfo.environment["MEH_NOTEBOOK_PREVIEW"] == "1"

    func body(content: Content) -> some View {
        content.overlay(alignment: .topLeading) {
            if Self.isShown {
                Color.clear
                    .frame(width: 1, height: 1)
                    .accessibilityElement()
                    // The Mac reports no value for this element, so the
                    // state goes in the identifier.
                    .accessibilityIdentifier(busyReasons.isEmpty ? "notebook-test-idle" : "notebook-test-busy")
                    // Names what keeps it busy, for a test that times out.
                    .accessibilityLabel(busyReasons.joined(separator: ", "))
                    .allowsHitTesting(false)
            }
        }
    }

    private var busyReasons: [String] {
        [
            scene.busy ? "scene (\(scene.busyOrigin))" : nil,
            scene.recentActivityWrites > 0 ? "recents" : nil,
            scene.session?.status == .saving ? "saving" : nil,
            scene.workspace?.isLoading == true ? "loading" : nil,
            scene.workspace?.isSyncing == true ? "syncing" : nil,
        ].compactMap { $0 }
    }

    /// The app's own functions that led to the caller, innermost first.
    static func origin() -> String {
        guard isShown else { return "" }
        return Thread.callStackSymbols.dropFirst(3).compactMap { frame -> String? in
            // "<index> <image> <address> <symbol> + <offset>", where the
            // image name, such as "meh.md iCloud Dev", can hold spaces.
            let parts = frame.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count > 3, parts[1].hasPrefix("meh"),
                  let address = parts.firstIndex(where: { $0.hasPrefix("0x") }),
                  address + 1 < parts.endIndex else { return nil }
            let name = demangle(String(parts[address + 1]))
            guard !name.contains("didset"), !name.contains("setter") else { return nil }
            return shortened(name)
        }.prefix(4).joined(separator: " < ")
    }

    /// Drops argument and result types, which say little here.
    static func shortened(_ name: String) -> String {
        var name = name.replacingOccurrences(of: "meh_md.", with: "")
        while let range = name.range(of: #"\([^()]*\)"#, options: .regularExpression) {
            name.removeSubrange(range)
        }
        for pattern in [#" ->( [^ ]+)?"#, " async", " throws", "@Sendable "] {
            name = name.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        return name.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    private static func demangle(_ symbol: String) -> String {
        typealias Demangle = @convention(c) (
            UnsafePointer<CChar>?, Int, UnsafeMutablePointer<CChar>?,
            UnsafeMutablePointer<Int>?, UInt32
        ) -> UnsafeMutablePointer<CChar>?
        guard let address = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "swift_demangle")
        else { return symbol }
        let function = unsafeBitCast(address, to: Demangle.self)
        guard let result = symbol.withCString({ function($0, strlen($0), nil, nil, 0) })
        else { return symbol }
        defer { free(result) }
        return String(cString: result)
    }
}
#endif
