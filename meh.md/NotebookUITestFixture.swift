import CoreGraphics
import CoreText
import Foundation
import ImageIO
import NoteCore

#if DEBUG
/// Fictional data is created only in an explicitly isolated preview run.
/// Catalog UUIDs are generated once and remain stable when the run relaunches.
enum NotebookUITestFixture: String, CaseIterable {
    case writing
    case syncStatus = "sync-status"
    case historyRestore = "history-restore"
    case historyTour = "history-tour"
    case linkTour = "link-tour"
    case readingMode = "reading-mode"
    case dragOrder = "drag-order"
    case dragNested = "drag-nested"
    case dragSubtree = "drag-subtree"
    case dragLongList = "drag-long-list"
    case storageLarge = "storage-large"
    case flair
    case readme
    case longNote = "long-note"
    case snippets
    case snippetsNested = "snippets-nested"
    case markdownTour = "markdown-tour"
    case rendering
    case conflicts
    case trees
    case textRules = "text-rules"
    case attachments

    static let historyOriginalSource = "Morning light over the ridge."
    static let historyCurrentSource = "Morning light over the ridge.\nClear."

    /// Underline headings, rules, plain addresses, and escapes.
    static let markdownTourSource = """
        Lisbon in May
        =============

        Three slow days by the river.

        Before we leave
        ---------------

        1) Book the tram tour
        2) Pack the camera

        ***

        ## Day one ##

        Tickets: https://www.visitlisbon.com and <https://example.com/tram>.
        Prices are in \\*euros\\*, tips are optional.

        ---

        Pastéis at four.

        """

    /// Many screens of lists between prose, quotes, code and rules, so
    /// TextKit only estimates most lines. Every item's first word names its
    /// kind and its number is unique, for screenshots to find each one.
    static let renderingJournal: String = {
        let prose = "The fictional Cedar Observatory team measured the clouds "
            + "above Lake Amber, with sentences long enough to wrap across "
            + "the width of the editor."
        let sections = (1...18).map { section in
            var blocks = [
                "# Field journal \(section)",
                String(repeating: prose + " ", count: 1 + section % 3)
                    .trimmingCharacters(in: .whitespaces),
            ]
            if section.isMultiple(of: 2) {
                blocks.append("Items for section \(section):\n"
                    + "- Amber lantern \(section)\n- Cedar basket \(section)")
            } else {
                blocks.append("- Amber lantern \(section)\n"
                    + "- Blue compass \(section) with a long description that "
                    + "wraps across several lines of the editor\n"
                    + "- Cedar basket \(section)")
            }
            blocks.append(section.isMultiple(of: 3)
                ? "> Patient observation \(section)\n> continues here."
                : "```\nlet section = \(section)\n```")
            blocks.append("---")
            if section % 4 == 1 {
                blocks.append("- [ ] Map \(section)\n- [x] Route \(section)")
            }
            return blocks.joined(separator: "\n\n")
        }
        return (sections + ["End of the journal."]).joined(separator: "\n\n") + "\n"
    }()

    static let literalSource =
        "# Fictional voyage\n\nLiteral **Markdown** stays intact."

    static func requested(
        environment: [String: String], isPreview: Bool, directory: URL
    ) -> Self? {
        // A loopback test workspace is as disposable as a preview run, so
        // a two-device check can start one device with sample content.
        if !isPreview, environment["MEH_SYNC_TEST_TRANSPORT"] == "loopback",
           let url = environment["MEH_SYNC_URL"].flatMap(URL.init(string:)),
           url.scheme == "http", ["127.0.0.1", "localhost", "::1"].contains(url.host ?? ""),
           directory.deletingLastPathComponent().deletingLastPathComponent()
               .lastPathComponent == "SyncWorkspaces",
           let name = environment["MEH_NOTEBOOK_TEST_FIXTURE"] {
            return Self(rawValue: name)
        }
        guard isPreview, environment["MEH_NOTEBOOK_PREVIEW"] == "1",
              environment["MEH_SYNC_TEST_TRANSPORT"] == nil,
              environment["MEH_SYNC_URL"] == nil,
              environment["MEH_SYNC_CLOUDKIT"] != "1",
              let run = environment["MEH_NOTEBOOK_PREVIEW_RUN"],
              run.range(of: "^[A-Za-z0-9_-]{1,64}$",
                        options: .regularExpression) != nil,
              directory.lastPathComponent == run,
              directory.deletingLastPathComponent().lastPathComponent
                == "NotebookPreviewTests" else { return nil }
        if let name = environment["MEH_NOTEBOOK_TEST_FIXTURE"] {
            guard let fixture = Self(rawValue: name) else {
                print("Unknown MEH_NOTEBOOK_TEST_FIXTURE: \(name)")
                return nil
            }
            return fixture
        }
        switch environment["MEH_NOTEBOOK_DRAG_FIXTURE"] {
        case "long-list": return .dragLongList
        default: return nil
        }
    }

    static func seedIfRequested(
        _ replica: NotebookReplica, isPreview: Bool, directory: URL,
        documentsDirectory: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async throws {
        guard let fixture = requested(
            environment: environment, isPreview: isPreview, directory: directory
        ) else { return }
        // Reopening the same run must retain IDs and any scenario edits.
        if replica.orderedChildren(parentID: nil).isEmpty {
            try await fixture.seed(replica)
        }
        // Use the real publisher only inside the same explicit preview run.
        // App-model tests omit this argument and keep all fixture files local.
        if fixture == .storageLarge, let documentsDirectory {
            let documents = documentsDirectory.standardizedFileURL
            let support = directory.standardizedFileURL
            guard documents.isFileURL, support.isFileURL,
                  documents.lastPathComponent == support.lastPathComponent,
                  documents.deletingLastPathComponent().lastPathComponent
                    == "NotebookPreviewTests",
                  support.deletingLastPathComponent().lastPathComponent
                    == "NotebookPreviewTests",
                  let catalog = replica.catalogSnapshot else { return }
            let publisher = NotebookMarkdownPublisher(
                directory: documents.appending(path: "Notebook Copies"))
            let notes = try await replica.persistedNoteSnapshots()
            try await publisher.publish(
                catalog: catalog, placements: replica.placements, notes: notes)
        }
    }

    private func seed(_ replica: NotebookReplica) async throws {
        switch self {
        case .attachments:
            try await seedAttachments(replica)
        case .storageLarge:
            #if !NOTEBOOK_PERFORMANCE_HOST
            try await seedStorageLarge(replica)
            #endif
        case .historyRestore:
            let id = try await replica.createNote(
                name: "Recovery Sketch.md", text: Self.historyOriginalSource)
            let session = try await replica.openNote(id)
            try session.replaceAll(with: Self.historyCurrentSource)
            try await session.flush()
        case .writing:
            _ = try await replica.createNote(
                name: "Fictional field notes.md", text: Self.literalSource)
            _ = try await replica.createNote(
                name: "Save boundary.md", text: "# Save boundary\n\nFictional notes.")
        case .syncStatus:
            for name in ["Field notes", "Tide chart", "Island sketch"] {
                _ = try await replica.createNote(
                    name: "\(name).md",
                    text: "# \(name)\n\nFictional sync status sample."
                )
            }
            let deletedID = try await replica.createNote(
                name: "Old waypoint.md",
                text: "Fictional note scheduled for deletion cleanup."
            )
            _ = try await replica.trashItems([deletedID])
            let deletion = try replica.deletionSelection(rootID: deletedID)
            try await replica.permanentlyDelete(deletion)
        case .dragOrder:
            for name in ["Charlie", "Alpha", "Bravo"] {
                _ = try await replica.createNote(
                    name: "\(name).md",
                    text: name == "Bravo" ? Self.literalSource : "# Fictional \(name)")
            }
            let journeys = try await replica.createFolder(name: "Journeys")
            _ = try await replica.createFolder(name: "Weekend", parentID: journeys)
        case .dragNested, .dragLongList:
            if self == .dragLongList {
                for number in 1 ... 48 {
                    _ = try await replica.createNote(
                        name: String(format: "%02d Field observation.md", number),
                        text: "# Fictional observation \(number)\n\nSample voyage notes.\n")
                }
            } else {
                _ = try await replica.createNote(
                    name: "Travel checklist.md",
                    text: "# Fictional voyage\n\nSample checklist.\n")
            }
            let journeys = try await replica.createFolder(name: "Journeys")
            let weekend = try await replica.createFolder(
                name: "Weekend", parentID: journeys)
            if self == .dragLongList {
                _ = try await replica.createNote(
                    name: "Island.md",
                    text: "# Fictional island\n\nA sample itinerary.\n",
                    parentID: weekend)
            }
        case .flair:
            let home = try await replica.createFolder(name: "Home")
            _ = try await replica.createNote(
                name: "Garden plan.md",
                text: """
                    Tomatoes along the fence, ==herbs== by the door.

                    - [x] Buy seeds
                    - [ ] Water on Sunday

                    > Plant now, worry later.

                    """,
                parentID: home)
            _ = try await replica.createNote(
                name: "Weekend.md",
                text: """
                    Pick up the ==blue paint== before Saturday. Details are \
                    in [[Garden plan]].

                    - [x] Call the hardware store
                    - [x] Measure the fence
                    - [ ] Paint, two coats

                    > Good enough is good enough.

                    """,
                parentID: home)
            _ = try await replica.createNote(
                name: "Pancakes.md",
                text: "Flour, milk, two eggs, a pinch of salt.\n")
        case .markdownTour:
            _ = try await replica.createNote(
                name: "Lisbon in May.md", text: Self.markdownTourSource)
        case .rendering:
            _ = try await replica.createNote(
                name: "Field journal.md", text: Self.renderingJournal)
            _ = try await replica.createNote(
                name: "Harbor log.md",
                text: "# Harbor log\n\nThe ferry left on time.\n\n"
                    + "- Amber lantern 90\n- Cedar basket 90\n")
        case .longNote:
            let paragraphs = (1...60).map {
                "Paragraph \($0) of a fictional journal. The morning was quiet, "
                + "the harbor wind was light, and the ferry to the island left "
                + "a little later than the timetable promised."
            }
            _ = try await replica.createNote(
                name: "Island journal.md",
                text: "# Island journal\n\n"
                    + paragraphs.joined(separator: "\n\n") + "\n")
        // Performance probes link Release NoteCore, which omits the DEBUG
        // history API these fixtures need.
        case .readme:
            #if !NOTEBOOK_PERFORMANCE_HOST
            if let variant = ProcessInfo.processInfo.environment["MEH_STORE_DRAFT"] {
                try await seedStoreDraft(replica, variant: variant)
            } else {
                try await seedReadme(replica)
            }
            #endif
        case .trees:
            for name in ["Alder", "Birch", "Cedar", "Dogwood", "Elm", "Fir"] {
                _ = try await replica.createNote(
                    name: "\(name).md", text: "# \(name)\n\nNotes on the \(name.lowercased()).\n")
            }
        case .conflicts:
            #if !NOTEBOOK_PERFORMANCE_HOST
            try await seedConflicts(replica)
            #endif
        case .snippets:
            // One registered folder flattens its root, leaving Training as
            // the folder the snippet menu expands.
            let snippets = try await replica.createFolder(name: "Snippets")
            let training = try await replica.createFolder(name: "Training", parentID: snippets)
            for (name, text) in [
                ("Legs", "{{date:short}} – Legs\n- Squats: \n- Lunges: \n"),
                ("Push", "{{date:short}} – Push\n- Dips: \n- Push-ups: \n"),
                ("Pull", "{{date:short}} – Pull\n- Pull-ups: \n- Ring rows: \n"),
            ] {
                _ = try await replica.createNote(name: "\(name).md", text: text,
                                                 parentID: training)
            }
            _ = try await replica.createNote(name: "Log entry.md", text: "**{{date:short}}** – ",
                                             parentID: snippets)
            try await replica.setSnippetSource(snippets, enabled: true)
            _ = try await replica.createNote(
                name: "Training log.md",
                text: "20.10 – Pull\n- Pull-ups: 7, 7\n- Ring rows: 12, 10\n\n")
        case .snippetsNested:
            // A registered folder deep inside a collapsed folder, so
            // revealing it must expand and scroll in one go.
            for name in ["Projects", "Areas"] {
                _ = try await replica.createFolder(name: name)
            }
            let resources = try await replica.createFolder(name: "Resources")
            for name in ["Birds", "Books", "Cooking", "Gardening", "Hiking",
                         "Music", "Photography", "Recipes", "Sailing",
                         "Stars", "Tides", "Travel", "Weather"] {
                _ = try await replica.createFolder(
                    name: name, parentID: resources)
            }
            let snippets = try await replica.createFolder(
                name: "Snippets", parentID: resources)
            _ = try await replica.createNote(
                name: "Log entry.md", text: "**{{date:short}}** – ",
                parentID: snippets)
            try await replica.setSnippetSource(snippets, enabled: true)
            _ = try await replica.createFolder(name: "Archive")
        case .historyTour:
            #if !NOTEBOOK_PERFORMANCE_HOST
            try await seedHistoryTour(replica)
            #endif
        case .textRules:
            try await seedTextRules(replica)
        case .linkTour:
            try await seedLinkTour(replica)
        case .readingMode:
            // Talk notes that lead with a link and hold tasks, for Reading
            // Mode's test and recordings.
            _ = try await replica.createNote(
                name: "Lightning talk.md",
                text: """
                    [[Speaker checklist]] first, then breathe.

                    ## Opening

                    - [x] Thank the hosts
                    - [ ] Why plain text lasts
                    - [ ] The lost-draft story

                    ## Demo

                    Open a note and read it out loud. No keyboard, no stray edits.

                    > Slow down. Nobody minds a pause.

                    """)
            _ = try await replica.createNote(
                name: "Speaker checklist.md",
                text: "- [x] Water on the lectern\n- [x] Phone on silent\n"
                    + "- [ ] Spare clicker batteries\n")
        case .dragSubtree:
            _ = try await replica.createNote(
                name: "Packing list.md", text: Self.literalSource)
            let trips = try await replica.createFolder(name: "Trips")
            _ = try await replica.createFolder(name: "Island", parentID: trips)
            _ = try await replica.createFolder(name: "Archive")
        }
    }

    /// A study note with Bible references and a travel note with times,
    /// for Text Rules recordings. The rules themselves are added in the
    /// recording, in Settings.
    /// A trip folder with a note and the files that belong to it, all
    /// drawn here, so the fixture holds no real documents.
    private func seedAttachments(_ replica: NotebookReplica) async throws {
        let trip = try await replica.createFolder(name: "Lisbon in May")
        _ = try await replica.createNote(
            name: "Packing list.md",
            text: "# Packing list\n\n- [ ] Boarding pass\n- [x] Tram map\n- [ ] Sun hat\n",
            parentID: trip)
        let source = FileManager.default.temporaryDirectory
            .appending(path: "meh-fixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: source) }
        let files = [
            ("Boarding pass.pdf", Self.fixturePDF(lines: [
                "MEH AIR  ·  Flight MH 205", "Porto → Lisbon", "Seat 14A  ·  Gate 7",
                "Passenger: A. Example"])),
            ("Tram 28.png", Self.fixtureImage()),
            ("Budget.csv", Data("Item,Euro\nTram pass,22\nPastéis,9\nFado,35\n".utf8)),
        ]
        var urls: [URL] = []
        for (name, data) in files {
            let url = source.appending(path: name)
            try data.write(to: url)
            urls.append(url)
        }
        let plan = try await NotebookImportScanner(attachments: replica.attachments)
            .scan(urls: urls)
        try await replica.importMarkdown(plan, parentID: trip)
        _ = try await replica.createNote(
            name: "Trip notes.md",
            text: """
                Tram 28 climbs through Alfama. Get on at Martim Moniz, early.

                ![Tram 28 at Graça](Tram%2028.png)

                The flight leaves from gate 7:

                ![](Boarding%20pass.pdf)

                What we spent is in the [budget](Budget.csv).

                ![](Old%20map.png)

                """,
            parentID: trip)
    }

    private static func fixturePDF(lines: [String]) -> Data {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 420, height: 260)
        guard let consumer = CGDataConsumer(data: data),
              let context = CGContext(consumer: consumer, mediaBox: &box, nil)
        else { return Data() }
        context.beginPDFPage(nil)
        context.setFillColor(CGColor(red: 1, green: 0.85, blue: 0.2, alpha: 1))
        context.fill(CGRect(x: 0, y: 200, width: 420, height: 60))
        for (index, line) in lines.enumerated() {
            let font = CTFontCreateWithName(
                "Helvetica-Bold" as CFString, index == 0 ? 20 : 16, nil)
            let text = NSAttributedString(string: line, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
            ])
            context.textPosition = CGPoint(x: 24, y: 218 - CGFloat(index) * 44)
            CTLineDraw(CTLineCreateWithAttributedString(text), context)
        }
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }

    private static func fixtureImage() -> Data {
        // Photo-sized, so Quick Look scales it down to fit as it does a
        // real picture.
        let scale = 4
        guard let context = CGContext(
            data: nil, width: 480 * scale, height: 320 * scale, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return Data() }
        context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        context.setFillColor(CGColor(red: 0.55, green: 0.8, blue: 0.95, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 480, height: 320))
        context.setFillColor(CGColor(red: 0.98, green: 0.78, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: 110, y: 90, width: 260, height: 120))
        context.setFillColor(CGColor(red: 0.2, green: 0.2, blue: 0.25, alpha: 1))
        context.fill(CGRect(x: 0, y: 70, width: 480, height: 8))
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.9))
        for index in 0..<4 {
            context.fill(CGRect(x: 130 + index * 58, y: 150, width: 40, height: 40))
        }
        let output = NSMutableData()
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(
                output, "public.png" as CFString, 1, nil)
        else { return Data() }
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
        return output as Data
    }

    private func seedTextRules(_ replica: NotebookReplica) async throws {
        _ = try await replica.createNote(
            name: "Bible study.md",
            text: [
                "# Love and hope",
                "The main thought comes from John 3:16. Paul describes love in "
                    + "1 Corinthians 13:4-7, and Romans 8:38, 39 shows that "
                    + "nothing can separate us from it.",
                "- Psalm 23 for comfort\n- Hope in Revelation 21:3, 4",
                "Group meeting on Monday at 7:30 with Mark and Ruth.",
            ].joined(separator: "\n\n") + "\n")
        _ = try await replica.createNote(
            name: "Travel day.md",
            text: [
                "# Lisbon",
                "Drive to the airport 50m\nSecurity and waiting 1h 30m\n"
                    + "Flight 2h 55m\nTime zone -1h",
                "Travel day =",
            ].joined(separator: "\n\n") + "\n")
    }

    /// A trip note linking to a packing list that links on, for link
    /// navigation recordings. Each link leads its note, so a test can tap it.
    private func seedLinkTour(_ replica: NotebookReplica) async throws {
        let days = [
            ("Thursday", "Tram 28 up to the castle, then lunch in Alfama."),
            ("Friday", "Belém in the morning, LX Factory, sunset at the river."),
            ("Saturday", "Sintra by train. Cascais if there is time left."),
            ("Sunday", "Nothing. Coffee, a book and a long walk."),
        ]
        let plan = days.map { day, text in
            "## \(day)\n\n\(text) Leave room for getting lost on the way."
        }
        _ = try await replica.createNote(
            name: "Lisbon in May.md",
            text: (["[[Packing list]] first. Four days, no plans before ten."] + plan)
                .joined(separator: "\n\n") + "\n")
        _ = try await replica.createNote(
            name: "Packing list.md",
            text: "[[Camera gear]] goes in the small bag.\n\n"
                + "- [x] Passport\n- [ ] Chargers\n- [ ] Sunscreen\n")
        _ = try await replica.createNote(
            name: "Camera gear.md",
            text: "- The **good** camera\n- Two batteries\n- The small tripod\n")
    }

    #if !NOTEBOOK_PERFORMANCE_HOST
    /// Hundreds of notes in one write; the fixture batch API is DEBUG-only.
    private func seedStorageLarge(_ replica: NotebookReplica) async throws {
        let field = try await replica.createFolder(name: "Field journals")
        let coast = try await replica.createFolder(name: "Coastal surveys", parentID: field)
        let station = try await replica.createFolder(name: "Station logbooks", parentID: field)
        let destinations = [field, coast, station]
        let now = Date()
        var notes: [NotebookReplica.FixtureNote] = []
        for number in 1 ... 320 {
            let title = String(format: "%03d Fictional observation", number)
            let paragraph = "Observation \(number): imaginary tide charts, lantern signals, "
                + "and migrating paper boats at the fictional Northwind station.\n"
            // Vary content and history independently: disk-heavy notes need
            // not have the longest current Markdown source.
            let repeats = number % 16 == 0 ? 1_000 : 4 + number % 28
            let source = "# \(title)\n\n" + String(repeating: paragraph, count: repeats)
            // Revisions an hour after the created text give History a
            // separate earlier version, as later editing would.
            let revisions = number % 16 == 0 ? Array(1 ... 4) : []
            let created = now.addingTimeInterval(revisions.isEmpty ? 0 : -3600)
            let history = [.init(date: created, text: source)] + revisions.map {
                NotebookReplica.FixtureEdit(
                    date: now.addingTimeInterval(Double($0)),
                    text: source + "\nFictional revision \($0).\n")
            }
            notes.append(.init(
                name: "\(title).md", history: history,
                parentID: destinations[(number - 1) % destinations.count]))
        }
        for number in 1 ... 7 {
            notes.append(.init(
                name: "Discarded fictional draft \(number).md",
                history: [.init(date: now, text: "# Discarded fictional draft\n\n"
                    + String(repeating: "Imaginary harbor planning.\n", count: number * 90))]))
        }
        let trash = Array(try await replica.createNotes(notes).suffix(7))
        _ = try await replica.trashItems(trash)
    }
    #endif

    #if !NOTEBOOK_PERFORMANCE_HOST
    /// The Lisbon trip note and its packing list, for History recordings.
    private func seedHistoryTour(_ replica: NotebookReplica) async throws {
        _ = try await replica.createNote(
            name: "Packing list.md",
            text: "- [x] Passport\n- [ ] Chargers\n- [ ] Sunscreen\n")
        _ = try await replica.createNote(name: "Lisbon in May.md", history: Self.lisbonHistory())
    }

    /// A trip note written over two weeks: quiet days, busy evenings, a
    /// typed sentence and a removed task.
    private static func lisbonHistory() -> [NotebookReplica.FixtureEdit] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: .now)
        func at(_ daysAgo: Int, _ hour: Int, _ minute: Int) -> Date {
            let day = calendar.date(byAdding: .day, value: -daysAgo, to: today)!
            return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day)!
        }
        var intro = "Four days, see everything."
        let packing = " What to bring is in [[Packing list]]."
        var todo = ["- [ ] Book flights", "- [ ] Find a place in Alfama", "- [ ] Rent a car"]
        var plan = ["| Thu | Museums |"]
        var quote = ""
        var linksPacking = false
        var text: String {
            var lines = [intro + (linksPacking ? packing : ""), "", "## To do", ""] + todo
            if !plan.isEmpty {
                lines += ["", "## Plan", "", "| Day | What |", "| --- | --- |"] + plan
            }
            if !quote.isEmpty { lines += ["", quote] }
            return lines.joined(separator: "\n") + "\n"
        }
        var history: [NotebookReplica.FixtureEdit] = []
        func edit(_ date: Date, typed: Bool = false) {
            history.append(.init(date: date, text: text, isTyped: typed))
        }
        plan = []
        edit(at(13, 20, 10))
        plan = ["| Thu | Museums |"]
        edit(at(13, 20, 42))
        plan.append("| Fri | Belém |")
        edit(at(11, 9, 5))
        todo[0] = "- [x] Book flights"
        edit(at(9, 18, 5))
        plan[0] = "| Thu | Tram 28, castle |"
        edit(at(9, 18, 21))
        plan.append("| Sat | Sintra |")
        edit(at(9, 21, 30))
        todo.append("- [ ] Reserve dinner in ==Bairro Alto==")
        linksPacking = true
        edit(at(6, 19, 12))
        plan[1] = "| Fri | Belém, *pastéis* |"
        edit(at(6, 22, 40))
        // One version that edits, rewrites and removes lines, so History
        // has a clearly visible change to show.
        intro = "Four days, no plans before ten."
        todo.remove(at: 2)
        todo[1] = "- [x] Find a place in Alfama"
        edit(at(3, 8, 50))
        plan[0] = "| Thu | Tram 28, castle, Alfama |"
        edit(at(3, 12, 15))
        plan[0] = "| Thu | Tram 28, castle, Alfama, fado |"
        edit(at(3, 15, 7))
        todo.append("- [ ] Charge the **good** camera")
        edit(at(3, 17, 30))
        quote = "> Slow down. It's a holiday."
        edit(at(3, 18, 42), typed: true)
        plan[1] = "| Fri | Belém, LX Factory, sunset |"
        edit(at(3, 21, 5))
        plan.append("| Sun | Nothing 🏖️ |")
        edit(at(1, 10, 20))
        plan[2] = "| Sat | Sintra *and* Cascais |"
        edit(at(1, 21, 55))
        plan.removeLast()
        edit(min(at(0, 9, 30), Date.now.addingTimeInterval(-600)))
        return history
    }

    /// The sample notebook behind the README screenshots, sorted the PARA
    /// way. The Lisbon note leads Recents, and its previous version has the
    /// overplanned trip. The weekly review comes from a template.
    /// Every flag the Files list explains, as two devices editing at the
    /// same time leave them.
    private func seedConflicts(_ replica: NotebookReplica) async throws {
        let inbox = try await replica.createFolder(name: "Inbox")
        let projects = try await replica.createFolder(name: "Projects")
        let archive = try await replica.createFolder(name: "Archive")
        let oldTrips = try await replica.createFolder(name: "Old trips")
        let ideas = try await replica.createNote(
            name: "Trip ideas.md", text: "Three slow days somewhere by the sea.\n",
            parentID: inbox)
        let roadmap = try await replica.createNote(
            name: "Track-It roadmap.md", text: "Widgets first, then sharing.\n",
            parentID: projects)
        _ = try await replica.createNote(
            name: "Packing list.md", text: "Passport, chargers, good camera.\n",
            parentID: inbox)
        let packing = try await replica.createNote(
            name: "Packing list 2.md", text: "Sunscreen and comfortable shoes.\n",
            parentID: inbox)
        let rome = try await replica.createNote(
            name: "Rome 2023.md", text: "Cacio e pepe at the corner place.\n")
        _ = try await replica.createNote(
            name: "Groceries.md", text: "For Saturday: oat milk, lemons, coffee.\n",
            parentID: inbox)
        try await replica.applyConcurrentEdits([
            [
                .rename(ideas, "Lisbon ideas.md"),
                .move(roadmap, to: archive),
                .rename(packing, "Packing list.md"),
                .permanentlyDelete(oldTrips),
            ],
            [
                .rename(ideas, "Porto ideas.md"),
                .move(roadmap, to: inbox),
                .move(rome, to: oldTrips),
            ],
        ])
    }

    private func seedStoreLabs(_ replica: NotebookReplica) async throws {
        let talks = try await replica.createFolder(name: "Talks")
        let talk = try await replica.createNote(name: "Communication.md", text: """
            - Remember the first day you arrived?
                - Probably all of us were nervous
                    - I know I was..
                - How many did you already know?
            - So what did you do, after you settled?
                - You spent time together
                    - Went for a walk
                    - Cooked together
                    - Played games
                    - ..And? Talked
            """, parentID: talks)
        // Keep the countdown useful whenever the gallery is recaptured.
        let vacation = Calendar(identifier: .gregorian).date(byAdding: .day, value: 26, to: .now)!
        let date = vacation.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
        let examples = try await replica.createNote(name: "Rule examples.md", text: """
            Pull Ups (+40kg): 8, 7, 6

            Fix #142 before Friday

            Vacation \(date)
            """)
        let reps = #"""
            rule({
              api: 1, name: "Total reps",
              block({ text }) {
                const sets = text.match(/: (\d+(?:, \d+)+)$/);
                if (!sets) return {};
                const total = sets[1].split(", ").reduce((sum, n) => sum + Number(n), 0);
                return { decorations: [{ kind: "insert", at: text.length, side: "after",
                  text: "  " + total + " reps", style: "muted" }] };
              }
            });
            """#
        try await replica.addTextRule(NotebookTextRule(source: .script(source: reps)))
        let link = NotebookTextLinkRule(
            name: "Issues", find: "#([0-9]+)", isRegularExpression: true,
            url: "https://github.com/AndreasSko/meh.md/issues/$1"
        )
        try await replica.addTextRule(NotebookTextRule(source: .link(rule: link)))
        let countdown = #"""
            rule({
              api: 1, name: "Countdown", uses: ["today"],
              block({ text }, state, context) {
                const date = text.match(/\d{4}-\d{2}-\d{2}$/);
                if (!date) return {};
                // March-based Gregorian day number. Rules have no Date object.
                function day(iso) {
                  let [y, m, d] = iso.split("-").map(Number);
                  if (m < 3) { y--; m += 12; }
                  return 365*y + Math.floor(y/4) - Math.floor(y/100) + Math.floor(y/400)
                    + Math.floor((153*(m-3)+2)/5) + d;
                }
                const days = day(date[0]) - day(context.today);
                return { decorations: [{ kind: "insert", at: text.length, side: "after",
                  text: "  in " + days + " days", style: "muted" }] };
              }
            });
            """#
        try await replica.addTextRule(NotebookTextRule(source: .script(source: countdown)))
        try await replica.recordRecentActivity(for: talk)
        try await replica.recordRecentActivity(for: examples)
    }

    private func seedStoreDraft(_ replica: NotebookReplica, variant: String) async throws {
        if variant == "labs" { return try await seedStoreLabs(replica) }
        let inbox = try await replica.createFolder(name: "Inbox")
        try await replica.setDefaultNewNoteParentID(inbox)
        let projects = try await replica.createFolder(name: "1 - Projects")
        let areas = try await replica.createFolder(name: "2 - Areas")
        let resources = try await replica.createFolder(name: "3 - Resources")
        _ = try await replica.createFolder(name: "4 - Archive")
        let project = try await replica.createFolder(name: "meh.md", parentID: projects)
        for title in ["Ideas", "Bugs"] {
            _ = try await replica.createNote(name: title + ".md", text: "", parentID: project)
        }
        let intro = try await replica.createNote(name: "meh.md.md", text: """
            The notes app I've always wanted.

            ## Must have
            - [x] Markdown
            - [x] Native iPhone, iPad and Mac apps
            - [x] Really good iCloud sync
            - [x] Works offline
            - [x] Folders AND recent notes
            - [x] No extra account or subscription

            ## Nice to have
            - [x] Version history
            - [x] Snippets and templates
            - [x] Widgets

            ## Open
            - [ ] Finish the App Store screenshots

            [[Ideas]] · [[Bugs]]
            """, parentID: project)
        // A talkative first draft followed by the working notes kept below it.
        let first = """
            ## Make time

            When I say we should catch up, I want to suggest a day. If I have half an hour for coffee, that’s enough.

            Leave a few evenings free. I’d like to be able to say yes when someone calls on short notice.

            ## Keep learning

            I like working things out on my own. I also remember how much easier my first week was because someone pulled up a chair next to me.

            I want to keep enough time and energy for other people, too.

            When I figure something out, I want to pass it on.

            ## Notes

            - Help others grow
              - Notice what they’re good at
              - Teach them what I know
              - Be happy when they get better at it than me
            - Stay in touch
              - See [[Project Staying in Touch]]

            ### If I had no limits

            - Coffee with someone different every day
            - Invite friends over more often
            - Learn every calisthenics skill
              - Finally hold a full planche
            - Visit friends around the world

            ### My roles
            - Friend
            - Developer
            - Mentor
            """
        let calendar = Calendar.current
        let day = calendar.startOfDay(for: .now)
        func revision(_ daysAgo: Int, _ hour: Int, _ minute: Int, _ text: String) -> NotebookReplica.FixtureEdit {
            let date = calendar.date(byAdding: .day, value: -daysAgo, to: day)!
            return .init(date: calendar.date(bySettingHour: hour, minute: minute, second: 0, of: date)!, text: text)
        }
        let sections = first.components(separatedBy: "\n\n")
        var edits = sections.indices.dropLast().map { index in
            revision(4 + (sections.count - index) * 2, 9, 10,
                     sections.prefix(index + 1).joined(separator: "\n\n"))
        }
        let planche = "Finally hold a full planche"
        let second = first.replacingOccurrences(of: planche, with: "Train twice a week")
        edits += [
            revision(3, 17, 15, first.replacingOccurrences(of: planche, with: "Work on holds")),
            revision(1, 8, 50, first),
            revision(1, 11, 12, second),
            revision(1, 19, 35, second.components(separatedBy: "## Notes")[0]),
        ]
        let history = try await replica.createNote(name: "Mission Statement.md", history: edits, parentID: areas)
        let items = variant == "milk" ? ["Milk"] : variant == "oats" ? ["Oatmeal"] : ["Milk", "Oatmeal"]
        let shopping = try await replica.createNote(name: "Shopping.md",
            text: (["Bananas", "Greek yoghurt"] + items).map { "- [ ] " + $0 }.joined(separator: "\n"),
            parentID: inbox)
        let snippets = try await replica.createFolder(name: "Snippets", parentID: resources)
        for (name, exercises) in [
            ("Push", ["Straight Bar Dips", "Iron Cross", "Elevated Pike PushUps", "Ring Dips",
                      "Ring Flys", "Ring PushUps", "Hanging Max Out", "Bodyweight Squats"]),
            ("Pull", ["One Arm PullUps", "PullUps", "Ring Rows", "Ring Chin-ups", "Hanging Max Out"]),
            ("Leg Day", ["Bulgarian Split Squats", "Nordic Hamstring Curls", "Box Jumps"]),
        ] {
            let text = "{{date:short}} - " + name + ":\n" + exercises.map { "- " + $0 + ": " }.joined(separator: "\n")
            _ = try await replica.createNote(name: name + ".md", text: text, parentID: snippets)
        }
        try await replica.setSnippetSource(snippets, enabled: true)
        let training = try await replica.createNote(name: "Training Log 2026.md", text: """
            06.12 - Leg Day:
            - Bulgarian Split Squats: 14l(32kg), 14r(32kg)
            - Nordic Hamstring Curls: 8, 7
            - Box Jumps: 8, 8, 7

            08.12 - Pull:
            - One Arm PullUps: 5l, 5r, 3l, 3r
            - PullUps (+40kg): 8, 7
            - Ring Rows: 20
            - Ring Chin-ups (+32kg): 8, 8
            - Hanging Max Out: 40s, 30s


            """, parentID: areas)
        let diary = try await replica.createNote(name: "Diary.md", text: "Sunday. First snow this year.", parentID: areas)
        let goals = try await replica.createNote(name: "Today's Goals.md",
            text: "- [x] Call grandma\n- [x] Pick up parcel\n- [ ] Ring workout\n- [ ] Finish the screenshots", parentID: areas)
        let pad = try await replica.createNote(name: "Scratchpad.md", text: "Desk 142 × 68 cm\nSpare key?", parentID: areas)
        let contact = try await replica.createNote(name: "Project Staying in Touch.md", text: """
            ## This week
            - [x] Coffee break with Jude
            - [ ] Who to go for lunch with?
            - [ ] Ask Ben about Saturday

            ## Overdue
            - Simon & Laura
            - Daniel
            - Sarah
            - Chris

            ## Ideas
            - Bouldering!
            - Brunch
            - Go for a walk
            - Broadcasting on Monday?
            """, parentID: areas)
        if variant == "contact" {
            for id in [shopping, goals, diary, training, contact] {
                try await replica.recordRecentActivity(for: id)
            }
            return
        }
        let recent = variant == "library" ? [shopping, goals, diary, training, pad] : [history, shopping, intro, training]
        for id in recent { try await replica.recordRecentActivity(for: id) }
    }

    private func seedReadme(_ replica: NotebookReplica) async throws {
        let inbox = try await replica.createFolder(name: "Inbox")
        let projects = try await replica.createFolder(name: "Projects")
        let areas = try await replica.createFolder(name: "Areas")
        let resources = try await replica.createFolder(name: "Resources")
        let archive = try await replica.createFolder(name: "Archive")
        try await replica.setDefaultNewNoteParentID(inbox)
        // Older edits, so Recents and the widgets show a range of times.
        func written(hoursAgo: Double, _ text: String) -> [NotebookReplica.FixtureEdit] {
            [.init(date: .now.addingTimeInterval(-hoursAgo * 3_600), text: text)]
        }

        _ = try await replica.createNote(
            name: "Call landlord.md",
            text: "Heating makes the weird noise again. Ask about the window too.\n",
            parentID: inbox)
        let groceries = try await replica.createNote(
            name: "Groceries.md",
            history: written(hoursAgo: 3, "For Saturday: oat milk, lemons, coffee.\n"),
            parentID: inbox)
        _ = try await replica.createNote(
            name: "Packing list.md",
            history: written(hoursAgo: 30, """
                Light. Everything else can be bought there.

                - [x] Passport
                - [x] Good camera
                - [ ] Chargers
                - [ ] Sunscreen
                - [ ] Comfortable shoes
                """),
            parentID: resources)
        let book = try await replica.createNote(
            name: "Book notes.md",
            history: written(hoursAgo: 24 * 9, "> We are what we repeatedly do.\n"),
            parentID: resources)
        _ = try await replica.createNote(
            name: "Barcelona 2025.md",
            text: """
                Best tapas: the tiny place behind the market. No name, no website.

                Packed way too much. Next time, stick to the [[Packing list]].
                """,
            parentID: archive)

        let templates = try await replica.createFolder(name: "Templates", parentID: resources)
        let weekly = try await replica.createNote(
            name: "Weekly review.md",
            text: "## Good\n\n- \n\n## Meh\n\n- \n\n## Next week\n\n- \n",
            parentID: templates)
        try await replica.setTemplateSource(weekly, enabled: true)
        try await replica.setTemplateSettings(
            NotebookTemplateSettings(destination: .folder(areas),
                                     filenamePattern: "Weekly review {{date}}"),
            for: weekly)

        // A workout log that repeats the same exercises, one snippet per day.
        let snippets = try await replica.createFolder(name: "Snippets", parentID: resources)
        let workouts = [
            ("Pull", ["Pull-ups (+20 kg)", "Ring rows", "Chin-ups", "Reverse ring flys",
                      "Dead hang"]),
            ("Push", ["Dips (+15 kg)", "Pike push-ups", "Lateral raises (9 kg)",
                      "Ring push-ups"]),
            ("Legs", ["Squats (60 kg)", "Bulgarian split squats", "Nordic curls",
                      "Calf raises"]),
        ]
        for (name, exercises) in workouts {
            let text = "## {{date:short}} · \(name)\n\n"
                + exercises.map { "- \($0): " }.joined(separator: "\n") + "\n"
            _ = try await replica.createNote(name: "\(name).md", text: text, parentID: snippets)
        }
        try await replica.setSnippetSource(snippets, enabled: true)
        let training = try await replica.createNote(
            name: "Training log.md",
            history: written(hoursAgo: 24 * 2 + 5, """
                ## 10/19 · Pull

                - Pull-ups (+20 kg): 9, 8
                - Ring rows: 21, 23
                - Chin-ups: 7, 7, 7
                - Reverse ring flys: 10, 10
                - Dead hang: 45 s, 35 s

                ## 10/20 · Push

                - Dips (+15 kg): 12, 8
                - Pike push-ups: 22, 18
                - Lateral raises (9 kg): 10, 11
                - Ring push-ups: 15, 12

                ## 10/22 · Legs

                - Squats (60 kg): 10, 10, 8
                - Bulgarian split squats: 12, 12
                - Nordic curls: 5, 4
                - Calf raises: 20, 20


                """),
            parentID: areas)

        let review = try await replica.createNoteFromTemplate(
            weekly, name: "Weekly review 2026-10-24")
        let reviewSession = try await replica.openNote(review)
        try reviewSession.replaceAll(with: """
            ## Good

            - Lisbon is booked 🎉
            - Finally found that sync bug

            ## Meh

            - Too many meetings. Again.

            ## Next week

            - Decide on the new laptop
            - Go through the [[Packing list]] for Lisbon
            """)
        try await reviewSession.flush()

        let lisbon = try await replica.createNote(
            name: "Lisbon in May.md", history: Self.lisbonHistory(), parentID: projects)
        for id in [book, training, groceries, review, lisbon] {
            try await replica.recordRecentActivity(for: id)
        }
        try await replica.setPinnedInRecents(true, for: lisbon)
    }
    #endif
}
#endif
