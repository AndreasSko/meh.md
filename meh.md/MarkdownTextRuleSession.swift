import Foundation
import Observation
import NoteCore
#if os(iOS)
import UIKit
#endif

/// One rule as an editor runs it: compiled, with its option values.
nonisolated struct MarkdownTextRuleConfiguration: Sendable, Equatable {
    let id: UUID
    let rule: MarkdownCompiledTextRule
    /// Stored values; options without one use their default.
    let options: [String: NotebookTextRule.OptionValue]

    init(id: UUID, rule: MarkdownCompiledTextRule,
         options: [String: NotebookTextRule.OptionValue] = [:]) {
        self.id = id
        self.rule = rule
        self.options = options
    }
}

/// Everything the active rules show in a note, in the note's UTF-16
/// offsets, already sorted and with overlaps between rules resolved.
nonisolated struct MarkdownTextRuleDecorations: Sendable, Equatable {
    struct Link: Sendable, Hashable {
        let range: NSRange
        let url: String
        let label: String?
    }

    struct Style: Sendable, Hashable {
        let range: NSRange
        let style: MarkdownTextRuleDecoration.Style
    }

    struct Insert: Sendable, Hashable {
        let location: Int
        let text: String
        let side: MarkdownTextRuleDecoration.Side
        /// Nil draws the text like the note's own.
        let style: MarkdownTextRuleDecoration.Style?
        let label: String?
        /// The hidden text a `replace` shows this in place of. The edited
        /// paragraph shows that text again, without this.
        var replaces: NSRange?
    }

    var links: [Link] = []
    /// Later styles are drawn over earlier ones: the rule higher in the
    /// list comes last.
    var styles: [Style] = []
    var inserts: [Insert] = []
    var hides: [NSRange] = []

    static let empty = Self()
    var isEmpty: Bool { links.isEmpty && styles.isEmpty && inserts.isEmpty && hides.isEmpty }

    /// `rules` from the highest in the list to the lowest.
    init(rules: [[MarkdownTextRuleDecoration]] = []) {
        var links: [Link] = []
        for decorations in rules {
            for decoration in decorations {
                switch decoration.kind {
                case .link(let url):
                    // One link per text: the higher rule keeps it.
                    guard !links.contains(where: {
                        NSIntersectionRange($0.range, decoration.range).length > 0
                    }) else { continue }
                    links.append(Link(range: decoration.range, url: url, label: decoration.label))
                case .insert(let text, let side, let style):
                    inserts.append(Insert(location: decoration.range.location, text: text,
                                          side: side, style: style, label: decoration.label))
                case .hide:
                    hides.append(decoration.range)
                case .replace(let text, let style):
                    hides.append(decoration.range)
                    inserts.append(Insert(location: decoration.range.location, text: text,
                                          side: .after, style: style, label: decoration.label,
                                          replaces: decoration.range))
                case .style:
                    break
                }
            }
        }
        for decorations in rules.reversed() {
            for decoration in decorations {
                if case .style(let style) = decoration.kind {
                    styles.append(Style(range: decoration.range, style: style))
                }
            }
        }
        self.links = links.sorted { $0.range.location < $1.range.location }
        self.inserts = inserts.enumerated().sorted {
            ($0.element.location, $0.offset) < ($1.element.location, $1.offset)
        }.map(\.element)
        // Kept apart: the edited paragraph shows its own hidden text again,
        // even where a hide reaches over into the next paragraph.
        self.hides = Array(Set(hides)).sorted { ($0.location, $0.length) < ($1.location, $1.length) }
    }

    func link(at offset: Int) -> Link? {
        links.first { NSLocationInRange(offset, $0.range) }
    }

    /// Where two sets of decorations differ, to redo the layout only there.
    func changedRanges(from other: Self) -> [NSRange] {
        var ranges: [NSRange] = []
        func compare<T: Hashable>(_ left: [T], _ right: [T], _ range: (T) -> NSRange) {
            for item in Set(left).symmetricDifference(Set(right)) { ranges.append(range(item)) }
        }
        compare(links, other.links, \.range)
        compare(styles, other.styles, \.range)
        // Styles both have, in another order, paint differently where they
        // overlap, even when other styles came or went at the same time.
        let common = Set(styles).intersection(other.styles)
        let kept = styles.filter(common.contains)
        if kept != other.styles.filter(common.contains) {
            ranges += kept.map(\.range)
        }
        compare(inserts, other.inserts) { NSRange(location: $0.location, length: 0) }
        compare(hides, other.hides) { $0 }
        return ranges
    }
}

/// Runs an editor's text rules and keeps their results. Each block's result
/// is kept by its text (and incoming state, for rules that carry one), so
/// an edit only runs the blocks it changed. Scripts run on their own
/// queues; results arrive later and replace what the editor shows.
@MainActor final class MarkdownTextRuleSession {
    private(set) var suppressesUnderlineHeadings = false
    /// Called when decorations or heading parsing change.
    var onChange: (() -> Void)?
    private(set) var decorations = MarkdownTextRuleDecorations.empty
    /// The latest problem of each rule, shown in its settings.
    private(set) var problems: [UUID: MarkdownTextRuleError] = [:] {
        didSet {
            guard problems != oldValue else { return }
            // Problems change while SwiftUI updates the editor, so whoever
            // shows them hears about it right after.
            let problems = problems
            DispatchQueue.main.async { [weak self] in self?.onProblemsChange?(problems) }
        }
    }
    /// Called when `problems` changed.
    var onProblemsChange: (([UUID: MarkdownTextRuleError]) -> Void)?

    var configurations: [MarkdownTextRuleConfiguration] = [] {
        didSet {
            guard configurations != oldValue else { return }
            let previous = rules
            // A changed rule starts without problems, so one it finds again
            // is reported again.
            var problems = problems.filter { id, _ in
                previous.contains { $0.configuration.id == id && configurations.contains($0.configuration) }
            }
            rules = configurations.map { configuration in
                if let kept = previous.first(where: { $0.configuration == configuration }) {
                    return kept
                }
                let rule = RuleState(configuration: configuration)
                if MarkdownTextRuleHealth.isStuck(configuration.rule.identity) {
                    rule.paused = true
                    problems[configuration.id] = MarkdownTextRuleError(message: String(
                        localized: "The rule timed out. It will retry automatically."))
                }
                return rule
            }
            self.problems = problems
            evaluateAll()
            resumeIfReady()
        }
    }

    var noteTitle = "" {
        didSet {
            guard noteTitle != oldValue else { return }
            for rule in rules where rule.manifest.uses.contains(.title) { rule.reset() }
            evaluateAll()
        }
    }

    /// Off outside Live Preview: Source mode shows the text as written.
    var isActive = false {
        didSet {
            guard isActive != oldValue else { return }
            evaluateAll()
        }
    }

    private final class RuleState {
        let configuration: MarkdownTextRuleConfiguration
        var runtime: MarkdownTextRuleRuntime
        var manifest: MarkdownTextRuleManifest { configuration.rule.manifest }
        struct CacheKey: Hashable {
            let block: MarkdownTextRuleBlock.Key
            /// The incoming state, for rules that carry one.
            let incoming: State?
        }

        /// A state as the rule returned it. Swift compares strings by
        /// canonical equivalence, but a script sees `é` and `e` + U+0301
        /// as different text, so states compare by their exact bytes.
        struct State: Hashable {
            let json: String
            private let bytes: Data

            init(_ json: String) {
                self.json = json
                bytes = Data(json.utf8)
            }

            static func == (lhs: Self, rhs: Self) -> Bool { lhs.bytes == rhs.bytes }
            func hash(into hasher: inout Hasher) { hasher.combine(bytes) }
        }

        /// Results by block, plus the incoming state for rules with one.
        var cache: [CacheKey: MarkdownTextRuleBlockResult] = [:]
        /// Incoming states each block has results for.
        var known: [MarkdownTextRuleBlock.Key: Set<State>] = [:]
        /// The latest result of each block, shown below an edit until the
        /// real result arrives.
        var latest: [MarkdownTextRuleBlock.Key: MarkdownTextRuleBlockResult] = [:]
        /// Counts resets, so a result computed for an older title or day
        /// isn't kept.
        var generation = 0
        var shown: [MarkdownTextRuleDecoration] = []
        var running: UUID?
        var needsRun = false
        var failed = false
        var paused = false
        var today = ""

        init(configuration: MarkdownTextRuleConfiguration) {
            self.configuration = configuration
            runtime = MarkdownTextRuleRuntime.shared(for: configuration.rule)
        }

        func reset() {
            generation += 1
            cache.removeAll()
            known.removeAll()
            latest.removeAll()
        }
    }

    private var rules: [RuleState] = []
    private var evictionObserver: NSObjectProtocol?

    private var recoveryObservers: [NSObjectProtocol] = []

    init() {
        var events = [MarkdownTextRuleHealth.changed]
        #if os(iOS)
        events.append(UIApplication.didBecomeActiveNotification)
        #endif
        recoveryObservers = events.map { event in
            NotificationCenter.default.addObserver(forName: event, object: nil, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated { self?.resumeIfReady() }
            }
        }
        evictionObserver = NotificationCenter.default.addObserver(
            forName: MarkdownTextRuleRuntime.evicted, object: nil, queue: .main
        ) { [weak self] notification in
            guard let runtime = notification.object as? MarkdownTextRuleRuntime else { return }
            MainActor.assumeIsolated { self?.moveOff(runtime) }
        }
    }

    isolated deinit {
        for observer in recoveryObservers { NotificationCenter.default.removeObserver(observer) }
        if let evictionObserver { NotificationCenter.default.removeObserver(evictionObserver) }
    }

    private func resumeIfReady() {
        #if os(iOS)
        guard UIApplication.shared.applicationState == .active else { return }
        #endif
        guard rules.contains(where: { $0.paused }) else { return }
        for rule in rules where rule.paused {
            guard MarkdownTextRuleHealth.ready(rule.configuration.rule.identity) else { continue }
            MarkdownTextRuleHealth.warnings.ids.remove(rule.configuration.rule.identity)
            rule.paused = false
            rule.runtime = MarkdownTextRuleRuntime.shared(for: rule.configuration.rule)
            problems[rule.configuration.id] = nil
            evaluate(rule)
        }
        publish()
    }

    /// Rules still waiting on a runtime that was given up on start again on
    /// a fresh one after an isolated timeout. Repeated timeouts pause all
    /// editors so queued work cannot bypass the cooldown.
    private func moveOff(_ runtime: MarkdownTextRuleRuntime) {
        for rule in rules where rule.runtime === runtime && !rule.failed && !rule.paused {
            if MarkdownTextRuleHealth.isRepeated(rule.configuration.rule.identity) {
                pause(rule)
                continue
            }
            rule.runtime = MarkdownTextRuleRuntime.shared(for: rule.configuration.rule)
            rule.running = nil
            evaluate(rule)
        }
        publish()
    }
    private var text = ""
    private var result: MarkdownSyntaxResult?
    private var revision: UInt64?
    private struct BlockInput: Hashable {
        let input: MarkdownTextRuleManifest.Input
        let tables: Bool
    }
    private var blocks: [BlockInput: [MarkdownTextRuleBlock]] = [:]
    /// How long a rule may take before it counts as stopped.
    var responseLimit: TimeInterval = 5
    /// Blocks scripts ran so far, for tests.
    private(set) var blocksRun = 0
    /// A rule is still working on the latest text.
    var isRunning: Bool { rules.contains { $0.running != nil } }

    /// Reads a new version of the note. Call it after each parse.
    func update(text: String, result: MarkdownSyntaxResult, revision: UInt64) {
        guard revision != self.revision else { return }
        self.revision = revision
        self.text = text
        self.result = result
        blocks.removeAll()
        evaluateAll()
    }

    private func evaluateAll() {
        for rule in rules { evaluate(rule) }
        publish()
    }

    private func blocks(for input: BlockInput) -> [MarkdownTextRuleBlock] {
        if let cached = blocks[input] { return cached }
        guard let result else { return [] }
        let made = MarkdownTextRuleBlocks.blocks(in: text, result: result, input: input.input,
                                                includeTables: input.tables)
        blocks[input] = made
        return made
    }

    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    private func context(for rule: RuleState) -> String {
        let manifest = rule.manifest
        var options: [String: Any] = [:]
        for option in manifest.options {
            switch option.value(in: rule.configuration.options) {
            case .text(let value): options[option.key] = value
            case .toggle(let value): options[option.key] = value
            }
        }
        var context: [String: Any] = ["options": options]
        if manifest.uses.contains(.today) { context["today"] = rule.today }
        if manifest.uses.contains(.locale) {
            context["locale"] = Locale.current.identifier(.bcp47)
        }
        if manifest.uses.contains(.title) { context["note"] = ["title": noteTitle] }
        let data = (try? JSONSerialization.data(withJSONObject: context, options: [.sortedKeys]))
            ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    private func evaluate(_ rule: RuleState) {
        guard isActive, !rule.failed, !rule.paused, result != nil else {
            rule.shown = []
            return
        }
        if rule.manifest.uses.contains(.today) {
            let today = Self.dayFormatter.string(from: Date())
            if today != rule.today {
                rule.today = today
                rule.reset()
            }
        }
        let input = BlockInput(input: rule.manifest.input, tables: rule.manifest.blocks.contains(.table))
        let blocks = blocks(for: input).filter {
            rule.manifest.blocks.contains($0.kind)
        }
        var shown: [MarkdownTextRuleDecoration] = []
        var warning: String?
        func show(_ result: MarkdownTextRuleBlockResult, in block: MarkdownTextRuleBlock) {
            shown += result.decorations.map { $0.moved(by: block.range.location) }
            warning = warning ?? result.problems.first
        }
        var missing: [Int] = []
        var startState: String?
        if let start = rule.manifest.start {
            var incoming = RuleState.State(start)
            var index = 0
            var chain: Set<RuleState.CacheKey> = []
            while index < blocks.count {
                let block = blocks[index]
                let key = RuleState.CacheKey(block: block.key, incoming: incoming)
                guard let cached = rule.cache[key] else { break }
                chain.insert(key)
                show(cached, in: block)
                incoming = cached.state.map(RuleState.State.init) ?? incoming
                index += 1
            }
            if index < blocks.count {
                startState = incoming.json
                missing = Array(index..<blocks.count)
                // The edited block shows nothing until its result arrives;
                // the blocks after it keep their last result meanwhile.
                for block in blocks[(index + 1)...] {
                    if let latest = rule.latest[block.key] { show(latest, in: block) }
                }
            } else {
                prune(rule, keeping: blocks, chain: chain)
            }
        } else {
            // The runtime checks the trigger on the rule's queue, so a slow
            // pattern can't hold up typing.
            for (index, block) in blocks.enumerated() {
                if let cached = rule.cache[.init(block: block.key, incoming: nil)] {
                    show(cached, in: block)
                } else {
                    missing.append(index)
                }
            }
            if missing.isEmpty { prune(rule, keeping: blocks) }
        }
        rule.shown = shown
        guard !missing.isEmpty else {
            // Every block has its result: say what the note's blocks left out.
            problems[rule.configuration.id] = warning.map { MarkdownTextRuleError(message: $0) }
            return
        }
        guard rule.running == nil else {
            rule.needsRun = true
            return
        }
        let request = MarkdownTextRuleRuntime.Request(
            blocks: missing.map { blocks[$0] },
            known: missing.map { (rule.known[blocks[$0].key] ?? []).map(\.json) },
            state: startState,
            context: context(for: rule))
        run(request, for: rule)
    }

    private func prune(
        _ rule: RuleState, keeping blocks: [MarkdownTextRuleBlock],
        chain: Set<RuleState.CacheKey>? = nil
    ) {
        // Only what the note still needs, so the cache can't grow without end.
        // For a rule with state, that's the results on the current chain.
        guard rule.cache.count > blocks.count * 2 + 16 else { return }
        let keys = Set(blocks.map(\.key))
        rule.cache = rule.cache.filter {
            chain?.contains($0.key) ?? keys.contains($0.key.block)
        }
        if chain != nil {
            rule.known = Dictionary(grouping: rule.cache.keys, by: \.block).mapValues {
                Set($0.compactMap(\.incoming))
            }
        }
        rule.latest = rule.latest.filter { keys.contains($0.key) }
        rule.known = rule.known.filter { keys.contains($0.key) }
    }

    private func run(_ request: MarkdownTextRuleRuntime.Request, for rule: RuleState) {
        let token = UUID()
        let generation = rule.generation
        let revision = revision
        rule.running = token
        rule.needsRun = false
        let runtime = rule.runtime
        let limit = responseLimit
        let call = MarkdownTextRuleRuntime.Call()
        let identity = rule.configuration.rule.identity
        let attempt = MarkdownTextRuleHealth.ready(identity)
            ? MarkdownTextRuleHealth.attempt(identity) : nil
        runtime.queue.async { [weak self] in
            guard !runtime.isRetired else { return }
            // The time limit starts when the rule starts, not while it waits
            // behind another editor's work on the same queue. A stuck call
            // retires its runtime even if this editor closed meanwhile, so
            // other editors waiting on it can move on.
            DispatchQueue.main.asyncAfter(deadline: .now() + limit) {
                guard runtime.retireIfRunning(call) else { return }
                // Mark the rule first, so the eviction doesn't restart it.
                MarkdownTextRuleHealth.track(call, for: identity)
                if let self, rule.running == token, self.rules.contains(where: { $0 === rule }) {
                    MarkdownTextRuleHealth.markStuck(identity)
                    self.pause(rule)
                    self.publish()
                }
                NotificationCenter.default.post(name: MarkdownTextRuleRuntime.evicted, object: runtime)
            }
            let response = runtime.run(request)
            call.finish()
            DispatchQueue.main.async {
                MarkdownTextRuleHealth.returned(call, for: identity)
                if response.error == nil, response.scriptRuns > 0, rule.running == token,
                   let attempt, self?.rules.contains(where: { $0 === rule }) == true {
                    MarkdownTextRuleHealth.succeeded(identity, attempt: attempt)
                }
                self?.finish(response, of: request, for: rule, token: token,
                             generation: generation, revision: revision)
            }
        }
    }

    private func pause(_ rule: RuleState) {
        rule.running = nil
        rule.paused = true
        problems[rule.configuration.id] = MarkdownTextRuleError(
            message: String(localized: "The rule timed out. It will retry automatically."))
        rule.shown = []
    }

    private func finish(
        _ response: MarkdownTextRuleRuntime.Response,
        of request: MarkdownTextRuleRuntime.Request,
        for rule: RuleState, token: UUID, generation: Int, revision: UInt64?
    ) {
        guard rule.running == token, rules.contains(where: { $0 === rule }) else { return }
        rule.running = nil
        // The title or the day changed while the rule ran: run it again.
        guard rule.generation == generation else {
            evaluate(rule)
            publish()
            return
        }
        blocksRun += response.scriptRuns
        var incoming = request.state
        for (block, result) in zip(request.blocks, response.results) {
            let stateful = rule.manifest.isStateful
            rule.cache[.init(block: block.key,
                             incoming: stateful ? RuleState.State(incoming ?? "null") : nil)] = result
            rule.latest[block.key] = result
            if let state = incoming, stateful {
                rule.known[block.key, default: []].insert(RuleState.State(state))
            }
            incoming = result.state
        }
        if let error = response.error {
            // The text changed meanwhile, perhaps fixing what failed: try
            // the current text before giving up on the rule.
            guard revision == self.revision else {
                evaluate(rule)
                publish()
                return
            }
            rule.failed = true
            problems[rule.configuration.id] = error
            rule.shown = []
            publish()
            return
        }
        evaluate(rule)
        publish()
    }

    private func publish() {
        let next = MarkdownTextRuleDecorations(rules: rules.map(\.shown))
        let suppress = rules.contains { !$0.failed && !$0.paused && !$0.manifest.underlineHeadings }
        guard next != decorations || suppress != suppressesUnderlineHeadings else { return }
        suppressesUnderlineHeadings = suppress
        decorations = next
        onChange?()
    }
}

/// Cooldowns belong to the script, across windows and app launches. Only
/// unfinished calls belong to the process. Eviction cannot stop native JS.
@MainActor enum MarkdownTextRuleHealth {
    @Observable final class Warnings {
        var ids: Set<String> = []
        var blocked: Set<String> = []
    }
    static let warnings: Warnings = {
        let warnings = Warnings()
        warnings.ids = Set(failures.compactMap { id, failure in
            failure.count >= 2 && failure.retry > Date() ? id : nil
        })
        return warnings
    }()

    static let changed = Notification.Name("MarkdownTextRuleRecovery")
    private static let key = "labs.textRules.cooldowns"
    private static let delays: [TimeInterval] = [10, 60, 300, 1800, 3600]
    private struct Failure: Codable {
        let count: Int
        let retry: Date
    }

    private static var failures: [String: Failure] = {
        let store = NotebookEditorPreferences.store
        // Old permanent bans become eligible immediately.
        store.removeObject(forKey: "labs.textRules.stuck")
        return store.data(forKey: key).flatMap {
            try? JSONDecoder().decode([String: Failure].self, from: $0)
        } ?? [:]
    }() {
        didSet {
            NotebookEditorPreferences.store.set(try? JSONEncoder().encode(failures), forKey: key)
        }
    }
    private static var unfinished: [String: [MarkdownTextRuleRuntime.Call]] = [:]
    private static var timers: [String: Task<Void, Never>] = [:]

    static func track(_ call: MarkdownTextRuleRuntime.Call, for id: String) {
        unfinished[id, default: []].append(call)
        if atCapacity(id) {
            warnings.blocked.insert(id)
            warnings.ids.insert(id)
        }
    }

    static func returned(_ call: MarkdownTextRuleRuntime.Call, for id: String) {
        guard var calls = unfinished[id], let index = calls.firstIndex(where: { $0 === call })
        else { return }
        calls.remove(at: index)
        unfinished[id] = calls.isEmpty ? nil : calls
        if !atCapacity(id) { warnings.blocked.remove(id) }
        if !isRepeated(id) { warnings.ids.remove(id) }
        NotificationCenter.default.post(name: changed, object: nil)
    }

    static func isStuck(_ id: String) -> Bool {
        failures[id] != nil || atCapacity(id)
    }

    static func atCapacity(_ id: String) -> Bool {
        (unfinished[id]?.count ?? 0) >= 2
    }

    static func isRepeated(_ id: String) -> Bool {
        (failures[id]?.count ?? 0) >= 2 || atCapacity(id)
    }

    static func attempt(_ id: String) -> Date? { failures[id]?.retry }

    static func ready(_ id: String) -> Bool {
        guard !atCapacity(id) else { return false }
        guard let failure = failures[id] else { return true }
        let delay = failure.retry.timeIntervalSinceNow
        // A clock change must not postpone recovery indefinitely.
        guard delay <= delays.last! else { return true }
        guard delay > 0 else { return true }
        if timers[id] == nil {
            timers[id] = Task {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                timers[id] = nil
                NotificationCenter.default.post(name: changed, object: nil)
            }
        }
        return false
    }

    static func markStuck(_ id: String, now: Date = Date()) {
        timers.removeValue(forKey: id)?.cancel()
        let count = min((failures[id]?.count ?? 0) + 1, delays.count)
        failures[id] = Failure(count: count, retry: now.addingTimeInterval(delays[count - 1]))
        if isRepeated(id) { warnings.ids.insert(id) }
        _ = ready(id)
    }

    static func succeeded(_ id: String, attempt: Date) {
        // Work already queued in another editor cannot clear a newer timeout.
        guard attempt == failures[id]?.retry else { return }
        clear(id)
    }

    static func clear(_ id: String) {
        timers.removeValue(forKey: id)?.cancel()
        failures[id] = nil
        if !atCapacity(id) { warnings.ids.remove(id) }
        NotificationCenter.default.post(name: changed, object: nil)
    }
}
