import Darwin
import Foundation
@testable import NoteCore
import XCTest

/// Opt-in benchmark of the sync passes that run while someone types. Two
/// devices share the in-process fake CloudKit server and both have the same
/// long-history note open. Each repetition types into it on the sender,
/// runs the sender's pass, then the receiver's pass, then a pass with
/// nothing to do. Besides wall time it reports the main thread's CPU time
/// and its longest stall, which is what typing feels. Notes are fictional.
@MainActor
final class CloudKitWarmSyncPerformanceTests: XCTestCase {
    private struct Case {
        let notes: Int
        let keystrokes: Int
    }

    private let clock = ContinuousClock()

    func testPassesWhileTyping() async throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(
            environment["MEH_WARM_SYNC_BENCHMARK"] == "1",
            "Set MEH_WARM_SYNC_BENCHMARK=1 to run this synthetic benchmark."
        )
        let repetitions = Int(environment["MEH_WARM_SYNC_BENCHMARK_REPETITIONS"] ?? "5") ?? 5
        for benchmarkCase in try cases(environment) {
            try await run(benchmarkCase, repetitions: repetitions)
        }
    }

    /// `notes x keystrokes`, e.g. `1000x20000`: the open note's history
    /// has that many single-character edits, like a note typed over time.
    private func cases(_ environment: [String: String]) throws -> [Case] {
        let raw = environment["MEH_WARM_SYNC_BENCHMARK_CASES"] ?? "100x5000,1000x20000"
        return try raw.split(separator: ",").map { part in
            let pair = part.split(separator: "x")
            guard pair.count == 2, let notes = Int(pair[0]), let keystrokes = Int(pair[1]),
                  (1...2_000).contains(notes), (1...100_000).contains(keystrokes)
            else { throw BenchmarkError.invalidCase(String(part)) }
            return Case(notes: notes, keystrokes: keystrokes)
        }
    }

    private func run(_ benchmarkCase: Case, repetitions: Int) async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "meh-warm-sync-benchmark-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try FakeCloudKitServer(directory: root.appending(path: "server"))
        let senderDirectory = root.appending(path: "sender")
        try await makeFixture(at: senderDirectory.appending(path: "notebook"), benchmarkCase)
        let sender = try await FakeCloudKitDevice.open(senderDirectory, server: server)
        let receiver = try await FakeCloudKitDevice.open(
            root.appending(path: "receiver"), server: server)
        // With MEH_WARM_SYNC_BENCHMARK_CHANGES=1, the sender sends change
        // records; its first pass raises the notebook's format for them.
        sender.coordinator.sendsChangeRecords =
            ProcessInfo.processInfo.environment["MEH_WARM_SYNC_BENCHMARK_CHANGES"] == "1"
        await sender.coordinator.synchronize()
        try assertExchanged(sender.coordinator)
        await receiver.coordinator.synchronize()
        try assertExchanged(receiver.coordinator)

        let typed = try await sender.replica.openNote(noteID(0))
        let watching = try await receiver.replica.openNote(noteID(0))
        // Warm both sides once, as a running app would be.
        for device in [sender, receiver] { await device.coordinator.synchronize() }

        var samples: [String: [Double]] = [:]
        let trace = ProcessInfo.processInfo.environment["MEH_WARM_SYNC_BENCHMARK_TRACE"] == "1"
        func printTrace(_ name: String, _ device: FakeCloudKitDevice, since date: Date) {
            guard trace else { return }
            let events = device.log.entries.filter { $0.timestamp >= date }
            guard let start = events.first?.timestamp else { return }
            for entry in events {
                print(String(format: "TRACE %@ %7.1f ", name,
                             entry.timestamp.timeIntervalSince(start) * 1_000) + entry.event)
            }
        }
        func record(_ name: String, _ measured: Measurement) {
            samples[name + "_wall", default: []].append(measured.wall)
            samples[name + "_main_cpu", default: []].append(measured.mainCPU)
            samples[name + "_main_stall", default: []].append(measured.longestStall)
        }
        for repetition in 0..<repetitions {
            // Typing that has not been saved yet, as when a pass starts
            // while someone is still writing.
            for character in "edit \(repetition) " {
                let end = (typed.text as NSString).length
                try typed.replaceText(
                    in: NSRange(location: end, length: 0), with: String(character))
            }
            var date = Date()
            let uploaded = server.uploadedNoteBytes
            record("send", try await measure { await sender.coordinator.synchronize() })
            samples["send_note_bytes", default: []].append(
                Double(server.uploadedNoteBytes - uploaded))
            try assertExchanged(sender.coordinator)
            if repetition == repetitions - 1 { printTrace("send", sender, since: date) }
            date = Date()
            record("receive", try await measure { await receiver.coordinator.synchronize() })
            try assertExchanged(receiver.coordinator)
            if repetition == repetitions - 1 { printTrace("receive", receiver, since: date) }
            XCTAssertEqual(watching.text, typed.text)
            date = Date()
            record("idle", try await measure { await sender.coordinator.synchronize() })
            try assertExchanged(sender.coordinator)
            if repetition == repetitions - 1 { printTrace("idle", sender, since: date) }
        }
        await sender.transport.retire()
        await receiver.transport.retire()

        for phase in samples.keys.sorted() {
            let values = samples[phase]!
            let sorted = values.sorted()
            let row: [String: Any] = [
                "benchmark": "cloudkit_warm_sync",
                "phase": phase,
                "notes": benchmarkCase.notes,
                "keystrokes": benchmarkCase.keystrokes,
                "samples": values.map { ($0 * 10).rounded() / 10 },
                "median": sorted[sorted.count / 2],
            ]
            let data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
            FileHandle.standardOutput.write(
                Data("WARM_SYNC_BENCHMARK ".utf8) + data + Data("\n".utf8))
        }
    }

    private struct Measurement {
        let wall: Double
        let mainCPU: Double
        let longestStall: Double
    }

    /// Runs `body` on the main actor while a main-actor ticker notes how
    /// long the main thread went without getting to run it.
    private func measure(_ body: () async throws -> Void) async throws -> Measurement {
        let thread = mach_thread_self()
        defer { mach_port_deallocate(mach_task_self_, thread) }
        var running = true
        var longest = Duration.zero
        let ticker = Task { @MainActor in
            var last = clock.now
            while running {
                try? await Task.sleep(for: .milliseconds(1))
                let now = clock.now
                longest = max(longest, now - last - .milliseconds(1))
                last = now
            }
        }
        let cpuStart = Self.cpuTime(thread)
        let start = clock.now
        try await body()
        let wall = clock.now - start
        let cpu = Self.cpuTime(thread) - cpuStart
        running = false
        await ticker.value
        return Measurement(
            wall: Self.milliseconds(wall), mainCPU: cpu * 1_000,
            longestStall: Self.milliseconds(longest))
    }

    private static func cpuTime(_ thread: thread_act_t) -> Double {
        var info = thread_basic_info()
        var count = mach_msg_type_number_t(
            MemoryLayout<thread_basic_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Double(info.user_time.seconds + info.system_time.seconds)
            + Double(info.user_time.microseconds + info.system_time.microseconds) / 1e6
    }

    private func makeFixture(at directory: URL, _ benchmarkCase: Case) async throws {
        let catalog = try NotebookCatalogDocument(notebookID: UUID())
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        for index in 0..<benchmarkCase.notes {
            let id = noteID(index)
            try catalog.add(id: id, kind: .note, name: "Fictional Note \(index + 1).md")
            let document = try NoteDocument(
                noteID: id,
                text: "Fictional note \(index + 1)\n"
                    + String(repeating: "Synthetic body line.\n", count: 8),
                metadata: .now(base))
            if index == 0 {
                // One edit per keystroke, as the editor records them.
                var length = (try document.text as NSString).length
                for keystroke in 0..<benchmarkCase.keystrokes {
                    let character = keystroke.isMultiple(of: 60) ? "\n" : "w"
                    try document.replaceUTF16(
                        range: NSRange(location: length, length: 0), with: character,
                        at: base.addingTimeInterval(Double(keystroke)))
                    length += 1
                }
            }
            try await NoteFileStorage(
                directory: directory.appending(path: "notes/\(id.uuidString)")
            ).save(document.snapshot())
        }
        try await NotebookCatalogStorage(directory: directory).save(catalog.snapshot())
    }

    private func noteID(_ index: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-4000-8000-%012x", index + 1))!
    }

    private func assertExchanged(_ coordinator: NotebookSyncCoordinator) throws {
        if let error = coordinator.lastError { throw error }
        guard case .exchanged = coordinator.status else {
            throw BenchmarkError.notExchanged("\(coordinator.status)")
        }
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15
    }

    private enum BenchmarkError: Error {
        case invalidCase(String)
        case notExchanged(String)
    }
}
