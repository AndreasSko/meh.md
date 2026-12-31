import AppIntents
import MehWidgetData
import WidgetKit

enum NotesWidgetContent: String, AppEnum {
    case recents
    case note

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Content"
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .recents: "Recents",
        .note: "One Note",
    ]
}

enum NotesWidgetTextSize: String, AppEnum {
    case auto
    case small
    case medium
    case large

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Text Size"
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .auto: "Auto",
        .small: "Small",
        .medium: "Medium",
        .large: "Large",
    ]
}

struct NotesWidgetIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Notes"
    static let description = IntentDescription("Shows Recents or one note.")

    @Parameter(title: "Show", default: .recents)
    var content: NotesWidgetContent

    // Edit Widget shows the count that fits the widget's size and
    // previews. Without an explicit `.stepper` it draws a text field that
    // ignores the range. The ranges repeat `MehWidgetRecentsLayout.most`;
    // small and medium with previews always show 3.
    @Parameter(title: "Number of Notes", default: 5, controlStyle: .stepper, inclusiveRange: (3, 5))
    var smallCount: Int

    @Parameter(title: "Number of Notes", default: 5, controlStyle: .stepper, inclusiveRange: (3, 6))
    var mediumCount: Int

    @Parameter(title: "Number of Notes", default: 5, controlStyle: .stepper, inclusiveRange: (3, 12))
    var largeCount: Int

    @Parameter(title: "Number of Notes", default: 5, controlStyle: .stepper, inclusiveRange: (3, 8))
    var largePreviewCount: Int

    @Parameter(title: "Show Previews", default: false)
    var previews: Bool

    @Parameter(title: "Note")
    var note: NoteEntity?

    @Parameter(title: "Text Size", default: .auto)
    var textSize: NotesWidgetTextSize

    static var parameterSummary: some ParameterSummary {
        When(\.$content, .equalTo, .note) {
            Summary("Show \(\.$content)") {
                \.$note
                \.$textSize
            }
        } otherwise: {
            When(\.$previews, .equalTo, true) {
                When(widgetFamily: .oneOf, [.systemLarge, .systemExtraLarge]) {
                    Summary("Show \(\.$content)") {
                        \.$largePreviewCount
                        \.$previews
                    }
                } otherwise: {
                    Summary("Show \(\.$content)") { \.$previews }
                }
            } otherwise: {
                Switch(.widgetFamily) {
                    Case(.systemSmall) {
                        Summary("Show \(\.$content)") {
                            \.$smallCount
                            \.$previews
                        }
                    }
                    Case(.systemMedium) {
                        Summary("Show \(\.$content)") {
                            \.$mediumCount
                            \.$previews
                        }
                    }
                    DefaultCase {
                        Summary("Show \(\.$content)") {
                            \.$largeCount
                            \.$previews
                        }
                    }
                }
            }
        }
    }

    func count(for size: MehWidgetRecentsLayout.Size) -> Int {
        switch (size, previews) {
        case (.small, false): smallCount
        case (.medium, false): mediumCount
        case (.large, false), (.extraLarge, false): largeCount
        case (.large, true), (.extraLarge, true): largePreviewCount
        case (.small, true), (.medium, true):
            MehWidgetRecentsLayout.most(previews: true, size: size)
        }
    }
}
