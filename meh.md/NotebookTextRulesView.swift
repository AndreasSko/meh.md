import NoteCore
import SwiftUI

/// Turns stored rules into what the editor runs.
enum NotebookTextRuleLoader {
    static func compiled(_ rule: NotebookTextRule) -> Result<MarkdownCompiledTextRule, MarkdownTextRuleError> {
        MarkdownTextRuleCompiler.compile(MarkdownTextRuleLibrary.source(for: rule.source))
    }

    /// The rules that run in a note, highest in the list first.
    static func configurations(
        rules: [NotebookTextRule], notes: [UUID: [UUID: Bool]], note: UUID
    ) -> [MarkdownTextRuleConfiguration] {
        rules.compactMap { rule in
            guard rule.isEnabled, rule.runs(in: note, notes: notes[rule.id]),
                  case .success(let compiled) = compiled(rule) else { return nil }
            return MarkdownTextRuleConfiguration(id: rule.id, rule: compiled, options: rule.options)
        }
    }

    static func name(of rule: NotebookTextRule) -> String {
        if case .link(let link) = rule.source, !link.name.isEmpty { return link.name }
        if case .success(let compiled) = compiled(rule) { return compiled.manifest.name }
        return String(localized: "Text Rule")
    }

    /// A note's title as rules see it: its name without `.md`.
    static func title(of name: String) -> String {
        name.lowercased().hasSuffix(".md") ? String(name.dropLast(3)) : name
    }

    static let guideURL = URL(string: "https://github.com/AndreasSko/meh.md/blob/main/docs/text-rules.md")!
    static let examplesURL = URL(string: "https://github.com/AndreasSko/meh.md/blob/main/docs/text-rules.md#example-scripts")!
}

/// The Labs entry: the switch, and the rules once it is on.
struct NotebookTextRulesLabsSection: View {
    let replica: NotebookReplica
    @AppStorage(MarkdownTextRules.enabledKey, store: NotebookEditorPreferences.store)
    private var isOn = false

    var body: some View {
        Section {
            Toggle(isOn: $isOn) {
                Label("Text Rules", systemImage: "wand.and.sparkles")
            }
            .accessibilityIdentifier("notebook-labs-text-rules")
            if isOn {
                NavigationLink {
                    NotebookTextRulesView(replica: replica)
                } label: {
                    HStack {
                        Text("Rules")
                        Spacer()
                        Text(replica.textRules.filter(\.isEnabled).count, format: .number)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("notebook-text-rules")
            }
        } footer: {
            Text("Find patterns in your notes, like Bible references, and show them as links or extra details. You add the rules yourself. Your text stays as written. Works in Live Preview.")
        }
    }
}

/// Every rule in the notebook, in the order they win when they overlap.
struct NotebookTextRulesView: View {
    let replica: NotebookReplica
    @State private var error: String?
    @State private var examples = false
    @State private var newScript: NotebookTextRule?
    @State private var newLink: NotebookTextRule?

    var body: some View {
        Form {
            if replica.textRules.isEmpty {
                ContentUnavailableView {
                    Label {
                        Text("No Rules")
                    } icon: {
                        MehFace(mood: .neutral, size: 34)
                    }
                } description: {
                    Text("Start with an example or use + to create your own rule. Rules change how your notes look in Live Preview. Your text stays as written.")
                } actions: {
                    VStack(alignment: .leading, spacing: 12) {
                        Button {
                            examples = true
                        } label: {
                            Label("Browse Examples", systemImage: "square.grid.2x2")
                        }
                        Link(destination: NotebookTextRuleLoader.guideURL) {
                            Label("Text Rules Guide", systemImage: "arrow.up.forward.square")
                        }
                    }
                    .buttonStyle(.borderless)
                    .labelStyle(.titleAndIcon)
                }
                .listRowBackground(Color.clear)
            } else {
                Section {
                    ForEach(replica.textRules) { rule in
                        NavigationLink {
                            NotebookTextRuleDetailView(replica: replica, ruleID: rule.id)
                        } label: {
                            NotebookTextRuleRow(rule: rule)
                        }
                        .accessibilityIdentifier("notebook-text-rule-row")
                    }
                    .onMove { from, to in
                        var ids = replica.textRules.map(\.id)
                        ids.move(fromOffsets: from, toOffset: to)
                        perform { try await replica.reorderTextRules(ids) }
                    }
                    .onDelete { offsets in
                        let ids = offsets.map { replica.textRules[$0].id }
                        perform { for id in ids { try await replica.deleteTextRule(id) } }
                    }
                } footer: {
                    if replica.textRules.count > 1 {
                        Text("Where two rules mark the same text, the one higher in the list wins.")
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Text Rules")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("New Link Rule…", systemImage: "link") {
                        newLink = NotebookTextRule(source: .link(rule: NotebookTextLinkRule(
                            name: "", find: "", isRegularExpression: false, url: "")))
                    }
                    Button("New Script…", systemImage: "curlybraces") {
                        newScript = NotebookTextRule(source: .script(source: ""))
                    }
                    Divider()
                    Button("Browse Examples…", systemImage: "square.grid.2x2") { examples = true }
                } label: {
                    Label("Add Rule", systemImage: "plus")
                }
                .accessibilityIdentifier("notebook-text-rules-add")
            }
            #if os(iOS)
            if !replica.textRules.isEmpty {
                ToolbarItem(placement: .topBarTrailing) { EditButton() }
            }
            #endif
        }
        .sheet(isPresented: $examples) { TextRuleExamplesView(replica: replica) }
        .sheet(item: $newScript) { rule in
            NotebookTextRuleScriptEditor(replica: replica, rule: rule, isNew: true)
        }
        .sheet(item: $newLink) { rule in
            NotebookTextLinkRuleEditor(replica: replica, rule: rule, isNew: true)
        }
        .alert("Couldn’t Change Rules", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK", role: .cancel) { error = nil }
        } message: {
            Text(error ?? "")
        }
    }

    private func perform(_ action: @escaping () async throws -> Void) {
        Task {
            do { try await action() } catch { self.error = error.localizedDescription }
        }
    }
}

private struct NotebookTextRuleRow: View {
    let rule: NotebookTextRule

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(NotebookTextRuleLoader.name(of: rule))
                .foregroundStyle(rule.isEnabled ? .primary : .secondary)
            Text(summary)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var summary: LocalizedStringKey {
        if case .failure = NotebookTextRuleLoader.compiled(rule) { return "Needs a Fix" }
        if !rule.isEnabled { return "Off" }
        return rule.appliesToAllNotes ? "All Notes" : "Chosen Notes"
    }
}

/// One rule: on or off, where it runs, its options, and a place to try it.
struct NotebookTextRuleDetailView: View {
    let replica: NotebookReplica
    let ruleID: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var sample = ""
    @State private var reviewing: NotebookTextRule?
    @State private var editing: EditRequest?

    /// What the editor sheet shows, and whether saving adds a rule. Chosen
    /// when the button is tapped, so a deletion meanwhile can't change it.
    private struct EditRequest: Identifiable {
        let rule: NotebookTextRule
        let isNew: Bool
        var id: UUID { rule.id }
    }
    @State private var error: String?
    @State private var confirmingDelete = false
    /// With the sample that ran into it: a rule that failed stops running,
    /// so a later sample doesn't change the problem.
    @State private var runtimeProblem: (problem: MarkdownTextRuleError, sample: String)?

    private var rule: NotebookTextRule? { replica.textRules.first { $0.id == ruleID } }

    var body: some View {
        Form {
            if let rule {
                content(rule)
            }
        }
        .formStyle(.grouped)
        .navigationTitle(rule.map(NotebookTextRuleLoader.name(of:)) ?? "")
        .sheet(item: $reviewing) { snapshot in
            if let example = TextRuleExample.review(for: snapshot) {
                NavigationStack {
                    TextRuleExamplePreview(replica: replica, example: example, original: snapshot) {
                        reviewing = nil
                    }
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { reviewing = nil }
                        }
                    }
                }
                #if os(macOS)
                .frame(minWidth: 460, minHeight: 540)
                #endif
            }
        }
        .sheet(item: $editing) { request in
            switch request.rule.source {
            case .link:
                NotebookTextLinkRuleEditor(replica: replica, rule: request.rule, isNew: request.isNew)
            default:
                NotebookTextRuleScriptEditor(replica: replica, rule: request.rule, isNew: request.isNew)
            }
        }
        .alert("Couldn’t Change the Rule", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK", role: .cancel) { error = nil }
        } message: {
            Text(error ?? "")
        }
    }

    @ViewBuilder
    private func content(_ rule: NotebookTextRule) -> some View {
        let compiled = NotebookTextRuleLoader.compiled(rule)
        if case .success(let compiled) = compiled, !compiled.manifest.description.isEmpty {
            Section {
                Text(compiled.manifest.description)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
            }
        }
        Section {
            Toggle("Use Rule", isOn: binding(rule, \.isEnabled))
                .accessibilityIdentifier("notebook-text-rule-enabled")
            Picker("Runs In", selection: binding(rule, \.appliesToAllNotes)) {
                Text("All Notes").tag(true)
                Text("Chosen Notes").tag(false)
            }
            .accessibilityIdentifier("notebook-text-rule-scope")
        } footer: {
            Text(rule.appliesToAllNotes
                 ? "Turn it off for a note in … › Editor Display."
                 : "Turn it on for a note in … › Editor Display.")
        }
        switch compiled {
        case .failure(let problem):
            Section("Needs a Fix") {
                Label(problem.localizedDescription, systemImage: "exclamationmark.triangle")
                    .font(.callout.monospaced())
                    .foregroundStyle(.red)
                NotebookCopyErrorButton { report(problem, rule: rule) }
            }
        case .success(let compiled):
            if !compiled.manifest.options.isEmpty {
                Section("Options") {
                    ForEach(compiled.manifest.options, id: \.key) { option in
                        TextRuleOptionRow(option: option, rule: rule) { key, value in
                            setOption(key, value, in: rule)
                        }
                    }
                }
            }
            Section {
                MarkdownEditor(
                    text: $sample, mode: .livePreview,
                    textRules: [MarkdownTextRuleConfiguration(
                        id: rule.id, rule: compiled, options: rule.options)],
                    onTextRuleProblems: { problems in
                        runtimeProblem = problems[rule.id].map { ($0, sample) }
                    },
                    showsFormattingBar: false
                )
                // A new preview starts without problems; it reports any it finds.
                .onAppear {
                    runtimeProblem = nil
                    if sample.isEmpty { sample = compiled.manifest.example }
                }
                .overlay(alignment: .topLeading) { NotebookTextRuleSamplePlaceholder(sample: sample) }
                // Turning the rule on again retries a rule that stopped.
                .id(rule.isEnabled)
                .frame(height: 150)
                .listRowInsets(EdgeInsets())
                .accessibilityLabel("Sample text")
                .accessibilityIdentifier("notebook-text-rule-sample")
            } header: {
                Text("Try It")
            } footer: {
                if let runtimeProblem {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(runtimeProblem.problem.localizedDescription, systemImage: "exclamationmark.triangle")
                            .font(.footnote.monospaced())
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("notebook-text-rule-problem")
                        NotebookCopyErrorButton {
                            report(runtimeProblem.problem, rule: rule, sample: runtimeProblem.sample)
                        }
                            .font(.footnote)
                    }
                } else {
                    Text("Type here to see what the rule shows. This text isn’t saved.")
                }
            }
            if !compiled.manifest.linksTo.isEmpty {
                Section {
                    ForEach(compiled.manifest.linksTo, id: \.value) { prefix in
                        Text(verbatim: prefix.value)
                            .font(.callout.monospaced())
                            .textSelection(.enabled)
                    }
                } header: {
                    Text("Links Go To")
                } footer: {
                    Text("Links from this rule can only go here.")
                }
            }
        }
        Section {
            switch rule.source {
            case .script:
                Button("Edit Script", systemImage: "curlybraces") {
                    editing = EditRequest(rule: rule, isNew: false)
                }
                    .accessibilityIdentifier("notebook-text-rule-edit")
                if let example = TextRuleExample.review(for: rule) {
                    if example.isUpdate(for: rule) {
                        Button("Review Update", systemImage: "arrow.triangle.2.circlepath") { reviewing = rule }
                    } else {
                        Button("Review Original Example", systemImage: "doc.text") { reviewing = rule }
                    }
                }
            case .link:
                Button("Edit Rule", systemImage: "pencil") {
                    editing = EditRequest(rule: rule, isNew: false)
                }
                    .accessibilityIdentifier("notebook-text-rule-edit")
            }
            Link(destination: NotebookTextRuleLoader.guideURL) {
                Label("Text Rules Guide", systemImage: "arrow.up.forward.square")
            }
        }
        Section {
            Button("Delete Rule", role: .destructive) { confirmingDelete = true }
                .confirmationDialog(
                    "Delete “\(NotebookTextRuleLoader.name(of: rule))”?",
                    isPresented: $confirmingDelete, titleVisibility: .visible
                ) {
                    Button("Delete Rule", role: .destructive) {
                        perform {
                            try await replica.deleteTextRule(rule.id)
                            dismiss()
                        }
                    }
                }
        }
    }

    private func binding<Value>(
        _ shown: NotebookTextRule, _ keyPath: WritableKeyPath<NotebookTextRule, Value>
    ) -> Binding<Value> {
        Binding(
            get: { (rule ?? shown)[keyPath: keyPath] },
            set: { value in
                if var turnedOn = rule, keyPath == \NotebookTextRule.isEnabled,
                   value as? Bool == true {
                    turnedOn.isEnabled = true
                    // Turning a rule on again gives one that stopped another try.
                    if case .success(let compiled) = NotebookTextRuleLoader.compiled(turnedOn) {
                        MarkdownTextRuleHealth.clear(compiled.identity)
                    }
                }
                perform { try await replica.updateTextRule(ruleID) { $0[keyPath: keyPath] = value } }
            })
    }

    private func report(
        _ problem: MarkdownTextRuleError, rule: NotebookTextRule, sample: String? = nil
    ) -> String {
        guard case .script(let script, _) = rule.source else { return problem.localizedDescription }
        return problem.report(script: script, sample: sample ?? self.sample, options: rule.options,
                              guide: NotebookTextRuleLoader.guideURL)
    }

    private func setOption(_ key: String, _ value: NotebookTextRule.OptionValue, in rule: NotebookTextRule) {
        perform { try await replica.updateTextRule(ruleID) { $0.options[key] = value } }
    }

    private func perform(_ action: @escaping () async throws -> Void) {
        Task {
            do { try await action() } catch { self.error = error.localizedDescription }
        }
    }
}

/// The simple form: what to find, and where it links.
struct NotebookTextLinkRuleEditor: View {
    let replica: NotebookReplica
    let rule: NotebookTextRule
    /// Off: editing a rule in the list, which may be deleted meanwhile.
    let isNew: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var link = NotebookTextLinkRule(name: "", find: "", isRegularExpression: false, url: "")
    @State private var sample = "Ticket ABC-123 is done."
    @State private var error: String?
    @State private var confirmingDiscard = false

    private var stored: NotebookTextLinkRule? {
        if case .link(let stored) = rule.source { return stored }
        return nil
    }

    private var hasChanges: Bool {
        link != (stored ?? NotebookTextLinkRule(name: "", find: "", isRegularExpression: false, url: ""))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $link.name, prompt: Text("Tickets"))
                        .accessibilityIdentifier("notebook-link-rule-name")
                }
                Section {
                    TextField("Find", text: $link.find, prompt: Text("Text to find"))
                        .monospaced()
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("notebook-link-rule-find")
                    Toggle("Regular Expression", isOn: $link.isRegularExpression)
                    TextField("Link To", text: $link.url,
                              prompt: Text(verbatim: "https://tracker.example.com/$0"))
                        .monospaced()
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("notebook-link-rule-url")
                    #if os(iOS)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                    #endif
                } footer: {
                    if link.isRegularExpression {
                        Text("$0 in the link is replaced by the text found, and $1 to $9 by the expression’s groups, as in [A-Z]+-(\\d+).")
                    } else {
                        Text("$0 in the link is replaced by the text found.")
                    }
                }
                switch compiled {
                case .success(let compiled):
                    Section {
                        MarkdownEditor(text: $sample, mode: .livePreview,
                                       textRules: [MarkdownTextRuleConfiguration(id: rule.id, rule: compiled)],
                                       showsFormattingBar: false)
                            .overlay(alignment: .topLeading) {
                                NotebookTextRuleSamplePlaceholder(sample: sample)
                            }
                            .frame(height: 110)
                            .listRowInsets(EdgeInsets())
                            .accessibilityLabel("Sample text")
                    } header: {
                        Text("Try It")
                    }
                case .failure(let problem):
                    Section {
                        if link.find.isEmpty || link.url.isEmpty {
                            Text("Fill in what to find and where it links to save the rule.")
                                .foregroundStyle(.secondary)
                        } else {
                            Label(problem.message, systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.red)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(link.name.isEmpty ? String(localized: "Link Rule") : link.name)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        if hasChanges { confirmingDiscard = true } else { dismiss() }
                    }
                    .confirmationDialog("Discard your changes?", isPresented: $confirmingDiscard) {
                        Button("Discard Changes", role: .destructive) { dismiss() }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(link.find.isEmpty || link.url.isEmpty || compiled.isFailure)
                        .accessibilityIdentifier("notebook-link-rule-save")
                }
            }
            .alert("Couldn’t Save the Rule", isPresented: Binding(
                get: { error != nil }, set: { if !$0 { error = nil } }
            )) {
                Button("OK", role: .cancel) { error = nil }
            } message: {
                Text(error ?? "")
            }
        }
        .interactiveDismissDisabled(hasChanges)
        .onAppear {
            if let stored { link = stored }
        }
    }

    private var compiled: Result<MarkdownCompiledTextRule, MarkdownTextRuleError> {
        MarkdownTextRuleCompiler.compile(MarkdownTextRuleLibrary.linkScript(for: link))
    }

    private func save() {
        let source = NotebookTextRule.Source.link(rule: link)
        Task {
            do {
                try await replica.saveTextRuleSource(source, of: rule, isNew: isNew)
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

private struct TextRuleExamplesView: View {
    let replica: NotebookReplica
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(TextRuleExample.all) { example in
                        NavigationLink {
                            TextRuleExamplePreview(replica: replica, example: example) { dismiss() }
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(example.compiled.manifest.name)
                                Text(example.compiled.manifest.description)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("These JavaScript examples from the meh.md GitHub repository are included in the app. You can edit your copy at any time.")
                        Link("View on GitHub ↗", destination: NotebookTextRuleLoader.examplesURL)
                    }
                }
            }
            .navigationTitle("Examples")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 540)
        #endif
    }
}

private struct TextRuleExamplePreview: View {
    let replica: NotebookReplica
    let example: TextRuleExample
    let original: NotebookTextRule?
    let finish: () -> Void
    @State private var draft: NotebookTextRule
    @State private var sample: String
    @State private var confirmReplace = false
    @State private var saving = false
    @State private var error: String?
    @State private var editing = false

    init(replica: NotebookReplica, example: TextRuleExample, original: NotebookTextRule? = nil,
         finish: @escaping () -> Void) {
        self.replica = replica
        self.example = example
        self.original = original
        self.finish = finish
        _draft = State(initialValue: NotebookTextRule(
            source: example.script, appliesToAllNotes: original?.appliesToAllNotes ?? (example.id != "time-sums"),
            options: original?.options ?? [:]))
        _sample = State(initialValue: example.compiled.manifest.example)
    }

    private var edited: Bool {
        guard case .script(let source, let origin?) = original?.source else { return false }
        if origin.version == example.version { return !source.utf8.elementsEqual(example.source.utf8) }
        return MarkdownTextRuleLibrary.identity(of: source) != origin.fingerprint
    }

    var body: some View {
        Form {
            if original != nil {
                Section {
                    Text(edited
                         ? "You’ve edited this script. Add the example as a separate, disabled rule to keep your changes."
                         : "Updating replaces your script and keeps your note choices and compatible settings.")
                } footer: {
                    Text("This checks the copy on this device. Sync edits from other devices before replacing your script.")
                }
            }
            Section("Try It") {
                MarkdownEditor(text: $sample, mode: .livePreview,
                               textRules: [.init(id: draft.id, rule: example.compiled, options: draft.options)],
                               showsFormattingBar: false)
                    .frame(height: 140)
                    .listRowInsets(EdgeInsets())
            }
            if original == nil {
                Section {
                    ForEach(example.compiled.manifest.options, id: \.key) { option in
                        TextRuleOptionRow(option: option, rule: draft) { key, value in
                            draft.options[key] = value
                        }
                    }
                    Picker("Runs In", selection: $draft.appliesToAllNotes) {
                        Text("All Notes").tag(true)
                        Text("Chosen Notes").tag(false)
                    }
                } footer: {
                    if !draft.appliesToAllNotes {
                        Text("Turn it on for a note in … › Editor Display.")
                    }
                    if example.id == "time-sums",
                       !replica.timeCalculatorNoteIDs.isSubset(of: replica.inheritedCalculatorNotes) {
                        Text("This rule uses your existing Time Calculator note choices.")
                    }
                }
            }
            Section {
                NavigationLink("View Script") {
                    ScrollView {
                        Text(verbatim: example.source)
                            .font(.footnote.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding()
                    }
                    .navigationTitle("JavaScript")
                }
            } footer: {
                if original == nil {
                    Text("Adding a rule saves a copy in your notebook. App updates won’t change it.")
                }
            }
            if original != nil {
                Section {
                    if edited {
                        Button("Add as Separate Rule") { save(separate: true) }
                        Button("Replace My Script…", role: .destructive) { confirmReplace = true }
                            .confirmationDialog("Replace your edited script?", isPresented: $confirmReplace,
                                                titleVisibility: .visible) {
                                Button("Replace My Script", role: .destructive) { save() }
                            }
                    } else {
                        Button("Update Rule") { save() }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(example.compiled.manifest.name)
        .toolbar {
            if original == nil {
                ToolbarItem(placement: .confirmationAction) {
                    if example.id == "issue-links" {
                        Button("Edit…") { editing = true }
                    } else {
                        Button("Add") { save() }
                    }
                }
            }
        }
        .disabled(saving)
        .sheet(isPresented: $editing) {
            NotebookTextRuleScriptEditor(replica: replica, rule: draft, isNew: true, onSave: finish)
        }
        .alert("Couldn’t Save the Rule", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) { Button("OK") {} } message: { Text(error ?? "") }
    }

    private func save(separate: Bool = false) {
        guard !saving else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                if let original, !separate {
                    try await replica.updateTextRule(original.id) { current in
                        guard current.source == original.source else { throw TextRuleSourceChanged() }
                        current.source = example.script
                    }
                } else {
                    var copy = draft
                    copy.isEnabled = !separate
                    try await replica.addTextRule(copy, importingTimeCalculator: !separate && example.id == "time-sums")
                }
                finish()
            } catch { self.error = error.localizedDescription }
        }
    }
}

private struct TextRuleSourceChanged: LocalizedError {
    var errorDescription: String? { String(localized: "The rule changed. Reopen it before saving.") }
}

private struct TextRuleOptionRow: View {
    let option: MarkdownTextRuleManifest.Option
    let rule: NotebookTextRule
    let setOption: (String, NotebookTextRule.OptionValue) -> Void

    var body: some View {
        switch option.kind {
        case .choice(let choices):
            Picker(option.title, selection: Binding(
                get: {
                    if case .text(let value) = option.value(in: rule.options) { return value }
                    return choices.first?.value ?? ""
                },
                set: { setOption(option.key, .text($0)) }
            )) {
                ForEach(choices, id: \.value) { Text($0.title).tag($0.value) }
            }
        case .toggle:
            Toggle(option.title, isOn: Binding(
                get: {
                    if case .toggle(let value) = option.value(in: rule.options) { return value }
                    return false
                },
                set: { setOption(option.key, .toggle($0)) }
            ))
        case .text:
            TextField(option.title, text: Binding(
                get: {
                    if case .text(let value) = option.value(in: rule.options) { return value }
                    return ""
                },
                set: { setOption(option.key, .text($0)) }
            ))
        }
    }
}

/// A script, with what it shows right below while typing.
struct NotebookTextRuleScriptEditor: View {
    let replica: NotebookReplica
    let rule: NotebookTextRule
    /// Off: editing a rule in the list, which may be deleted meanwhile.
    let isNew: Bool
    var onSave: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var source = ""
    @State private var sample = ""
    /// On once someone typed their own sample, which then stays.
    @State private var sampleIsOwn = false
    @State private var showLine: Int?
    @State private var replacement: NotebookCodeEditor.Replacement?
    /// The last paste, which can be taken back for a moment.
    @State private var pasted: (previous: String, text: String, id: UUID)?
    /// The script and sample that ran into it, as a new script can still
    /// be on its way to Try It.
    @State private var runtimeProblem: (problem: MarkdownTextRuleError, script: String, sample: String)?
    @State private var error: String?
    @State private var confirmingDiscard = false

    private var stored: String {
        if case .script(let stored, _) = rule.source { return stored }
        return ""
    }

    private var hasChanges: Bool { !source.utf8.elementsEqual(stored.utf8) }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                NotebookCodeEditor(text: $source, showLine: $showLine, replacement: $replacement)
                    .overlay(alignment: .topLeading) {
                        if source.isEmpty {
                            Text("Paste a script here.")
                                .font(.callout.monospaced())
                                .foregroundStyle(.tertiary)
                                .padding(NotebookCodeEditor.placeholderInsets)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                    .accessibilityLabel("Script")
                    .accessibilityIdentifier("notebook-text-rule-script")
                Divider()
                HStack(alignment: .top, spacing: 12) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        status
                        if let pasted {
                            Button("Undo") {
                                replacement = .init(text: pasted.previous)
                                self.pasted = nil
                            }
                            .buttonStyle(.borderless)
                            .font(.footnote.weight(.medium))
                            .accessibilityIdentifier("notebook-text-rule-undo-paste")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 16) {
                        if let problem {
                            NotebookCopyErrorButton {
                                problem.problem.report(script: problem.script, sample: problem.sample,
                                                       options: rule.options,
                                                       guide: NotebookTextRuleLoader.guideURL)
                            }
                            // Matches Paste, whose size the system sets.
                            .font(.body)
                        }
                        // Replaces the whole script, which is what people paste
                        // in. iOS refuses system paste controls in the toolbar.
                        VStack(alignment: .trailing, spacing: 1) {
                            NotebookPasteIcon { text in
                                pasted = (source, text, UUID())
                                replacement = .init(text: text)
                            }
                            .accessibilityIdentifier("notebook-text-rule-paste")
                            .accessibilityHint("Replaces the whole script.")
                            if !source.isEmpty {
                                Text("Replaces all")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                            }
                        }
                    }
                    .fixedSize()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                if case .success(let compiled) = compiled {
                    Text("Try It")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                        .padding(.top, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(MehStyle.paperColor)
                    MarkdownEditor(text: $sample, mode: .livePreview,
                                   textRules: [MarkdownTextRuleConfiguration(
                                       id: rule.id, rule: compiled, options: rule.options)],
                                   onTextRuleProblems: { problems in
                                       runtimeProblem = problems[rule.id].map { ($0, source, sample) }
                                   },
                                   showsFormattingBar: false)
                        // A script that compiles again gets a new preview,
                        // which reports its own problems.
                        .onAppear { runtimeProblem = nil }
                        .overlay(alignment: .topLeading) { NotebookTextRuleSamplePlaceholder(sample: sample) }
                        .frame(height: 130)
                        .background(MehStyle.paperColor)
                        .accessibilityLabel("Sample text")
                        .accessibilityIdentifier("notebook-text-rule-sample")
                }
            }
            .navigationTitle(name)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        if hasChanges { confirmingDiscard = true } else { dismiss() }
                    }
                    .confirmationDialog("Discard your changes?", isPresented: $confirmingDiscard) {
                        Button("Discard Changes", role: .destructive) { dismiss() }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(compiled.isFailure)
                        .accessibilityIdentifier("notebook-text-rule-save")
                }
            }
            .alert("Couldn’t Save the Rule", isPresented: Binding(
                get: { error != nil }, set: { if !$0 { error = nil } }
            )) {
                Button("OK", role: .cancel) { error = nil }
            } message: {
                Text(error ?? "")
            }
        }
        .interactiveDismissDisabled(hasChanges)
        // Typing after a paste keeps it.
        .onChange(of: source) { _, source in
            if let pasted, source != pasted.text { self.pasted = nil }
        }
        .task(id: pasted?.id) {
            guard pasted != nil else { return }
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { pasted = nil }
        }
        .onAppear {
            source = stored
            if case .success(let compiled) = MarkdownTextRuleCompiler.compile(stored) {
                sample = compiled.manifest.example
            }
        }
        // Try It shows the script's own example until someone types there.
        .onChange(of: example) { _, example in
            if let example, !sampleIsOwn { sample = example }
        }
        .onChange(of: sample) { _, sample in
            if let example, sample != example { sampleIsOwn = true }
        }
        #if os(macOS)
        .frame(minWidth: 560, minHeight: 520)
        #endif
    }

    private var compiled: Result<MarkdownCompiledTextRule, MarkdownTextRuleError> {
        MarkdownTextRuleCompiler.compile(source)
    }

    private var name: String {
        if case .success(let compiled) = compiled { return compiled.manifest.name }
        return isNew ? String(localized: "New Script") : String(localized: "Script")
    }

    private var example: String? {
        if case .success(let compiled) = compiled { return compiled.manifest.example }
        return nil
    }

    @ViewBuilder
    private var status: some View {
        switch compiled {
        case .success:
            if let problem {
                problemLabel(problem.problem)
            } else if pasted != nil {
                Label("Script replaced.", systemImage: "arrow.uturn.backward")
                    .font(.footnote)
            } else {
                Label("Ready. Try it below.", systemImage: "checkmark.circle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        case .failure where source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
            // Nothing written yet isn't a mistake.
            Text("Paste a script, or start from [a template](meh-template:).")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .environment(\.openURL, OpenURLAction { _ in
                    source = TextRuleExample.all.first { $0.id == "issue-links" }?.source ?? ""
                    return .handled
                })
                .accessibilityIdentifier("notebook-text-rule-start")
        case .failure(let problem):
            problemLabel(problem)
        }
    }

    /// A problem; one with a line selects that line when tapped.
    @ViewBuilder
    private func problemLabel(_ problem: MarkdownTextRuleError) -> some View {
        let label = Label(problem.localizedDescription, systemImage: "exclamationmark.triangle")
            .font(.footnote.monospaced())
            .foregroundStyle(.red)
            .multilineTextAlignment(.leading)
        if let line = problem.line {
            Button { showLine = line } label: { label }
                .buttonStyle(.plain)
                .accessibilityHint("Selects the line in the script.")
                .accessibilityIdentifier("notebook-text-rule-problem")
        } else {
            label.accessibilityIdentifier("notebook-text-rule-problem")
        }
    }

    /// What the status line shows as a problem, if anything.
    private var problem: (problem: MarkdownTextRuleError, script: String, sample: String)? {
        switch compiled {
        case .success: runtimeProblem.flatMap { $0.script == source ? $0 : nil }
        case .failure where source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty: nil
        case .failure(let problem): (problem, source, sample)
        }
    }

    private func save() {
        if case .success(let compiled) = compiled { MarkdownTextRuleHealth.clear(compiled.identity) }
        guard case .script(_, let example) = rule.source else { return }
        let source = NotebookTextRule.Source.script(source: source, example: example)
        Task {
            do {
                try await replica.saveTextRuleSource(source, of: rule, isNew: isNew)
                dismiss()
                onSave?()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

private extension Result {
    var isFailure: Bool {
        if case .failure = self { return true }
        return false
    }
}

private extension NotebookReplica {
    /// Adds a new rule, or changes only the source of an existing one, so
    /// a deleted rule isn't brought back and other changes are kept.
    func saveTextRuleSource(
        _ source: NotebookTextRule.Source, of rule: NotebookTextRule, isNew: Bool
    ) async throws {
        if isNew {
            var added = rule
            added.source = source
            try await addTextRule(added)
        } else {
            try await updateTextRule(rule.id) { current in
                guard current.source == rule.source else { throw TextRuleSourceChanged() }
                current.source = source
            }
        }
    }
}

/// Plain text for code: no smart quotes or dashes, no corrections, which
/// would quietly break a script.
#if os(iOS)
private struct NotebookCodeEditor: UIViewRepresentable {
    @Binding var text: String
    /// A line to select, counted from 1, like an error's line.
    @Binding var showLine: Int?
    @Binding var replacement: Replacement?

    func makeUIView(context: Context) -> UITextView {
        let view = NotebookNumberedTextView()
        // Callout's size, and it follows the text size setting.
        view.font = UIFontMetrics(forTextStyle: .callout)
            .scaledFont(for: .monospacedSystemFont(ofSize: 16, weight: .regular))
        view.adjustsFontForContentSizeCategory = true
        view.autocapitalizationType = .none
        view.autocorrectionType = .no
        view.spellCheckingType = .no
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.smartInsertDeleteType = .no
        view.keyboardType = .asciiCapable
        view.backgroundColor = .clear
        view.textContainerInset = UIEdgeInsets(
            top: 12, left: NotebookNumberedTextView.plainInset, bottom: 12, right: 12)
        view.delegate = context.coordinator
        context.coordinator.view = view
        view.text = text
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        if view.text != text { view.text = text }
        if let line = showLine {
            let range = Self.range(ofLine: line, in: view.text as NSString)
            view.becomeFirstResponder()
            view.selectedRange = range
            view.scrollRangeToVisible(range)
            DispatchQueue.main.async { showLine = nil }
        }
        if let replacement, replacement.id != context.coordinator.replaced {
            context.coordinator.replaced = replacement.id
            DispatchQueue.main.async {
                Self.replaceAll(
                    in: view, with: replacement.text, selecting: NSRange(location: 0, length: 0), text: $text)
                self.replacement = nil
            }
        }
    }

    /// Puts in the text exactly as given. `replace(_:withText:)` goes through
    /// typing, where iOS can still turn `--` into a dash on the first paste,
    /// even with smart dashes off. Registers its own Undo instead.
    private static func replaceAll(
        in view: UITextView, with new: String, selecting selection: NSRange, text: Binding<String>
    ) {
        let old = view.text ?? ""
        let oldSelection = view.selectedRange
        view.undoManager?.registerUndo(withTarget: view) { view in
            replaceAll(in: view, with: old, selecting: oldSelection, text: text)
        }
        var attributes: [NSAttributedString.Key: Any] = [.foregroundColor: view.textColor ?? .label]
        if let font = view.font { attributes[.font] = font }
        let storage = view.textStorage
        storage.replaceCharacters(
            in: NSRange(location: 0, length: storage.length),
            with: NSAttributedString(string: new, attributes: attributes))
        let length = storage.length
        let location = min(selection.location, length)
        view.selectedRange = NSRange(location: location, length: min(selection.length, length - location))
        text.wrappedValue = view.text
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    final class Coordinator: NSObject, UITextViewDelegate {
        let text: Binding<String>
        var replaced: UUID?
        init(text: Binding<String>) {
            self.text = text
            super.init()
            // Undo doesn't always tell the delegate.
            for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
                NotificationCenter.default.addObserver(
                    self, selector: #selector(undoManagerDidChange), name: name, object: nil)
            }
        }
        weak var view: UITextView?
        func textViewDidChange(_ view: UITextView) { text.wrappedValue = view.text }
        func textViewDidChangeSelection(_ view: UITextView) { view.setNeedsLayout() }
        @objc private func undoManagerDidChange(_ notification: Notification) {
            guard let view, notification.object as? UndoManager === view.undoManager else { return }
            text.wrappedValue = view.text
        }
    }
}

/// A code editor with line numbers down the left, once there is a script.
/// Wrapped lines keep one number, so it matches an error's line.
private final class NotebookNumberedTextView: UITextView {
    /// The left inset without numbers, where the placeholder sits.
    static let plainInset: CGFloat = 12
    private let storage = NSTextStorage()
    private let gutter = Gutter()

    init() {
        // TextKit 1, for the line fragments the numbers line up with.
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layout.addTextContainer(container)
        super.init(frame: .zero, textContainer: container)
        gutter.textView = self
        addSubview(gutter)
        NotificationCenter.default.addObserver(
            self, selector: #selector(textDidEdit), name: NSTextStorage.didProcessEditingNotification,
            object: storage)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Counted once per edit, not on every scroll.
    private var cachedLines: NotebookCodeEditor.LineStarts?
    fileprivate var lines: NotebookCodeEditor.LineStarts {
        if let cachedLines { return cachedLines }
        let lines = NotebookCodeEditor.LineStarts(storage.string as NSString)
        cachedLines = lines
        return lines
    }

    @objc private func textDidEdit() {
        cachedLines = nil
        setNeedsLayout()
    }

    override func becomeFirstResponder() -> Bool {
        defer { setNeedsLayout() }
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        defer { setNeedsLayout() }
        return super.resignFirstResponder()
    }

    /// Scrolling, which doesn't always lay out the view again.
    override var bounds: CGRect {
        didSet { if bounds.origin != oldValue.origin { updateGutter() } }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateGutter()
    }

    private func updateGutter() {
        let numbered = storage.length > 0
        let width = numbered ? gutter.width : 0
        let left = numbered ? width + 6 : Self.plainInset
        if textContainerInset.left != left { textContainerInset.left = left }
        gutter.isHidden = !numbered
        // Only as tall as the screen, and redrawn as it scrolls.
        gutter.frame = CGRect(x: 0, y: contentOffset.y, width: width, height: bounds.height)
        gutter.setNeedsDisplay()
    }

    private final class Gutter: UIView {
        weak var textView: NotebookNumberedTextView?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isOpaque = false
            backgroundColor = .clear
            isUserInteractionEnabled = false
            isAccessibilityElement = false
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        private var font: UIFont {
            .monospacedDigitSystemFont(ofSize: (textView?.font?.pointSize ?? 16) * 0.85, weight: .regular)
        }

        var width: CGFloat {
            guard let textView else { return 0 }
            let digits = max(2, String(textView.lines.count).count)
            let digit = ("0" as NSString).size(withAttributes: [.font: font]).width
            return 10 + ceil(digit * CGFloat(digits))
        }

        override func draw(_ rect: CGRect) {
            guard let textView, let layout = textView.storage.layoutManagers.first else { return }
            let font = font
            let top = textView.textContainerInset.top
            let offset = textView.contentOffset.y
            let visible = CGRect(x: 0, y: offset - top, width: textView.textContainer.size.width, height: bounds.height)
            let lines = textView.lines
            let caret = textView.isFirstResponder ? lines.number(at: textView.selectedRange.location) : nil
            for row in NotebookCodeEditor.numberRows(
                layout: layout, container: textView.textContainer, lines: lines, in: visible,
                fallbackBaseline: textView.font?.ascender ?? font.ascender
            ) {
                let number = "\(row.number)" as NSString
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor: row.number == caret ? UIColor.secondaryLabel : UIColor.tertiaryLabel,
                ]
                let size = number.size(withAttributes: attributes)
                number.draw(
                    at: CGPoint(x: bounds.width - size.width, y: top + row.baseline - offset - font.ascender),
                    withAttributes: attributes)
            }
        }
    }
}
#else
private struct NotebookCodeEditor: NSViewRepresentable {
    @Binding var text: String
    /// A line to select, counted from 1, like an error's line.
    @Binding var showLine: Int?
    @Binding var replacement: Replacement?

    func makeNSView(context: Context) -> NSScrollView {
        // TextKit 1, for the line fragments the numbers line up with.
        let view = NSTextView(usingTextLayoutManager: false)
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.documentView = view
        view.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        view.isRichText = false
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.allowsUndo = true
        view.drawsBackground = false
        view.textContainerInset = NSSize(width: 8, height: 10)
        view.delegate = context.coordinator
        context.coordinator.view = view
        view.string = text
        scrollView.drawsBackground = false
        scrollView.verticalRulerView = NotebookLineNumberRuler(textView: view, scrollView: scrollView)
        scrollView.hasVerticalRuler = true
        (scrollView.verticalRulerView as? NotebookLineNumberRuler)?.update()
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let view = scrollView.documentView as? NSTextView else { return }
        if view.string != text { view.string = text }
        if let line = showLine {
            let range = Self.range(ofLine: line, in: view.string as NSString)
            view.window?.makeFirstResponder(view)
            view.setSelectedRange(range)
            view.scrollRangeToVisible(range)
            DispatchQueue.main.async { showLine = nil }
        }
        if let replacement, replacement.id != context.coordinator.replaced {
            context.coordinator.replaced = replacement.id
            DispatchQueue.main.async {
                // Through the text system, so Undo brings back the old script.
                let all = NSRange(location: 0, length: (view.string as NSString).length)
                if view.shouldChangeText(in: all, replacementString: replacement.text) {
                    view.replaceCharacters(in: all, with: replacement.text)
                    view.didChangeText()
                }
                text = view.string
                self.replacement = nil
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    final class Coordinator: NSObject, NSTextViewDelegate {
        let text: Binding<String>
        var replaced: UUID?
        init(text: Binding<String>) {
            self.text = text
            super.init()
            // Undo doesn't tell the delegate.
            for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
                NotificationCenter.default.addObserver(
                    self, selector: #selector(undoManagerDidChange), name: name, object: nil)
            }
        }
        weak var view: NSTextView?
        func textDidChange(_ notification: Notification) {
            if let view = notification.object as? NSTextView { text.wrappedValue = view.string }
        }
        @objc private func undoManagerDidChange(_ notification: Notification) {
            guard let view, notification.object as? UndoManager === view.undoManager else { return }
            text.wrappedValue = view.string
        }
    }
}

/// Line numbers beside a code editor, once there is a script. Wrapped
/// lines keep one number, so it matches an error's line.
private final class NotebookLineNumberRuler: NSRulerView {
    private weak var textView: NSTextView?

    init(textView: NSTextView, scrollView: NSScrollView) {
        self.textView = textView
        super.init(scrollView: scrollView, orientation: .verticalRuler)
        clientView = textView
        scrollView.contentView.postsBoundsChangedNotifications = true
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(redraw), name: NSView.boundsDidChangeNotification,
                           object: scrollView.contentView)
        center.addObserver(self, selector: #selector(redraw), name: NSTextView.didChangeSelectionNotification,
                           object: textView)
        if let storage = textView.textStorage {
            center.addObserver(self, selector: #selector(textDidEdit),
                               name: NSTextStorage.didProcessEditingNotification, object: storage)
        }
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    private var font: NSFont {
        .monospacedDigitSystemFont(ofSize: (textView?.font?.pointSize ?? NSFont.systemFontSize) * 0.85,
                                   weight: .regular)
    }

    @objc private func redraw() { needsDisplay = true }

    /// Counted once per edit, not on every scroll.
    private var cachedLines: NotebookCodeEditor.LineStarts?
    private var lines: NotebookCodeEditor.LineStarts {
        if let cachedLines { return cachedLines }
        let lines = NotebookCodeEditor.LineStarts((textView?.string ?? "") as NSString)
        cachedLines = lines
        return lines
    }

    /// After the edit, as the ruler can't change while text lays out.
    @objc private func textDidEdit() {
        cachedLines = nil
        DispatchQueue.main.async { [weak self] in self?.update() }
    }

    /// Fits the widest number, and hides the numbers while there's no script.
    func update() {
        guard let textView, let scrollView else { return }
        let digits = max(2, String(lines.count).count)
        let digit = ("0" as NSString).size(withAttributes: [.font: font]).width
        let thickness = 12 + ceil(digit * CGFloat(digits))
        if ruleThickness != thickness { ruleThickness = thickness }
        let visible = !textView.string.isEmpty
        if scrollView.rulersVisible != visible { scrollView.rulersVisible = visible }
        needsDisplay = true
    }

    /// No background or edge line: just the numbers.
    override func draw(_ dirtyRect: NSRect) { drawHashMarksAndLabels(in: dirtyRect) }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let textView, let layout = textView.layoutManager, let container = textView.textContainer
        else { return }
        let font = font
        let origin = convert(NSPoint(x: 0, y: textView.textContainerOrigin.y), from: textView).y
        let visible = NSRect(x: 0, y: rect.minY - origin, width: container.size.width, height: rect.height)
        let lines = lines
        let caret = textView.window?.firstResponder === textView
            ? lines.number(at: textView.selectedRange().location) : nil
        for row in NotebookCodeEditor.numberRows(
            layout: layout, container: container, lines: lines, in: visible,
            fallbackBaseline: textView.font?.ascender ?? font.ascender
        ) {
            let number = "\(row.number)" as NSString
            let attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: row.number == caret ? NSColor.secondaryLabelColor : NSColor.tertiaryLabelColor,
            ]
            let size = number.size(withAttributes: attributes)
            number.draw(
                at: NSPoint(x: ruleThickness - 4 - size.width, y: origin + row.baseline - font.ascender),
                withAttributes: attributes)
        }
    }
}
#endif

extension NotebookCodeEditor {
    /// Text that replaces everything, like a pasted script.
    struct Replacement: Equatable {
        let id = UUID()
        let text: String
    }

    /// Where the first character sits, for a placeholder in an empty editor.
    #if os(iOS)
    static let placeholderInsets = EdgeInsets(top: 12, leading: 17, bottom: 0, trailing: 16)
    #else
    static let placeholderInsets = EdgeInsets(top: 10, leading: 13, bottom: 0, trailing: 16)
    #endif

    /// The range of a line, counted from 1, without its line break.
    static func range(ofLine line: Int, in text: NSString) -> NSRange {
        LineStarts(text).range(ofLine: line)
    }

    /// Where each line of a script starts, split where JavaScript splits
    /// lines, so the numbers match an error's line.
    struct LineStarts {
        /// UTF-16 offsets; a final line break starts one more, empty line.
        private(set) var starts: [Int] = [0]
        /// Where each line's text ends, before its break.
        private(set) var ends: [Int] = []

        init(_ text: NSString) {
            let length = text.length
            var characters = [unichar](repeating: 0, count: length)
            text.getCharacters(&characters, range: NSRange(location: 0, length: length))
            var index = 0
            while index < length {
                let end = index
                switch characters[index] {
                case 0x0D:
                    if index + 1 < length, characters[index + 1] == 0x0A { index += 1 }
                case 0x0A, 0x2028, 0x2029:
                    break
                default:
                    index += 1
                    continue
                }
                ends.append(end)
                starts.append(index + 1)
                index += 1
            }
            ends.append(length)
        }

        var count: Int { starts.count }

        /// The line, counted from 1, that a position is on.
        func number(at location: Int) -> Int {
            var low = 0
            var high = starts.count - 1
            while low < high {
                let middle = (low + high + 1) / 2
                if starts[middle] <= location { low = middle } else { high = middle - 1 }
            }
            return low + 1
        }

        /// A line, counted from 1, without its break.
        func range(ofLine line: Int) -> NSRange {
            let index = min(max(line, 1), starts.count) - 1
            return NSRange(location: starts[index], length: ends[index] - starts[index])
        }
    }

    /// Where each line's number goes: the first row of each line between
    /// two heights, measured from the top of the text container.
    static func numberRows(
        layout: NSLayoutManager, container: NSTextContainer, lines: LineStarts,
        in visible: CGRect, fallbackBaseline: CGFloat
    ) -> [(number: Int, baseline: CGFloat)] {
        guard let length = layout.textStorage?.length, length > 0 else { return [] }
        let glyphs = layout.glyphRange(forBoundingRect: visible, in: container)
        let first = layout.characterIndexForGlyph(at: min(glyphs.location, max(layout.numberOfGlyphs - 1, 0)))
        var rows: [(number: Int, baseline: CGFloat)] = []
        var baselineOffset = fallbackBaseline
        for index in (lines.number(at: min(first, length)) - 1)..<lines.count {
            let start = lines.starts[index]
            let fragment: CGRect
            if start >= length {
                // The empty line after a final line break.
                fragment = layout.extraLineFragmentRect
                guard fragment.height > 0 else { break }
            } else {
                let glyph = layout.glyphIndexForCharacter(at: start)
                fragment = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                // An empty line's break sits lower than text would.
                if lines.ends[index] > start { baselineOffset = layout.location(forGlyphAt: glyph).y }
            }
            if fragment.minY > visible.maxY { break }
            if fragment.maxY >= visible.minY { rows.append((index + 1, fragment.minY + baselineOffset)) }
        }
        return rows
    }
}

/// Copies a problem with the script and sample, to send to whoever fixes
/// it, and says so for a moment.
private struct NotebookCopyErrorButton: View {
    let report: () -> String
    @State private var copied = false

    var body: some View {
        Button(copied ? "Copied" : "Copy Error") {
            #if os(macOS)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(report(), forType: .string)
            #else
            UIPasteboard.general.string = report()
            #endif
            copied = true
        }
        .buttonStyle(.borderless)
        .contentTransition(.identity)
        .accessibilityIdentifier("notebook-text-rule-copy-error")
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(2))
            copied = false
        }
    }
}

/// The system Paste control as plain text. Like any system paste control,
/// it pastes without asking first, which a button reading the pasteboard
/// can't; SwiftUI's PasteButton is always a filled shape.
#if os(iOS)
private struct NotebookPasteIcon: View {
    let paste: (String) -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        // The control keeps the colors it was made with, so a new look
        // needs a new control.
        NotebookPasteControl(paste: paste).id(colorScheme)
    }
}

private struct NotebookPasteControl: UIViewRepresentable {
    let paste: (String) -> Void

    func makeUIView(context: Context) -> UIPasteControl {
        let traits = UITraitCollection(userInterfaceStyle: context.environment.colorScheme == .dark ? .dark : .light)
        let configuration = UIPasteControl.Configuration()
        configuration.displayMode = .labelOnly
        // Close to the toolbar's glass; the control refuses to be clear.
        configuration.baseBackgroundColor = .tertiarySystemBackground.resolvedColor(with: traits)
        configuration.baseForegroundColor = .label.resolvedColor(with: traits)
        configuration.cornerStyle = .capsule
        let control = UIPasteControl(configuration: configuration)
        control.target = context.coordinator
        return control
    }

    func updateUIView(_ control: UIPasteControl, context: Context) {
        context.coordinator.paste = paste
    }

    func makeCoordinator() -> Receiver { Receiver(paste: paste) }

    final class Receiver: UIResponder {
        var paste: (String) -> Void

        init(paste: @escaping (String) -> Void) {
            self.paste = paste
            super.init()
            pasteConfiguration = UIPasteConfiguration(forAccepting: NSString.self)
        }

        /// Counts taps, so a slow paste can't land over a later one.
        private var pastes = 0

        override func paste(itemProviders: [NSItemProvider]) {
            pastes += 1
            let current = pastes
            guard let provider = itemProviders.first(where: { $0.canLoadObject(ofClass: NSString.self) })
            else { return }
            _ = provider.loadObject(ofClass: NSString.self) { object, _ in
                guard let text = (object as? NSString).map(String.init), !text.isEmpty else { return }
                Task { @MainActor in
                    if current == self.pastes { self.paste(text) }
                }
            }
        }
    }
}
#else
private struct NotebookPasteIcon: View {
    let paste: (String) -> Void

    var body: some View {
        PasteButton(payloadType: String.self) { pasted in
            guard let text = pasted.first, !text.isEmpty else { return }
            Task { @MainActor in paste(text) }
        }
        .labelStyle(.titleOnly)
    }
}
#endif

/// The hint in an empty Try It box.
private struct NotebookTextRuleSamplePlaceholder: View {
    let sample: String

    var body: some View {
        if sample.isEmpty {
            Text("Type something the rule should find.")
                .foregroundStyle(.tertiary)
                #if os(iOS)
                .padding(EdgeInsets(top: 18, leading: 20, bottom: 0, trailing: 16))
                #else
                .padding(EdgeInsets(top: 20, leading: 27, bottom: 0, trailing: 16))
                #endif
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}
