import Automerge
import Foundation

/// The first note of a new notebook. Every device builds the exact same
/// Automerge change from `text`, so welcome notes created offline on several
/// devices share one history and merge on first sync.
///
/// To change the text, also use a new `id` and `heads`: disconnected
/// histories cannot merge. `NotebookWelcomeNoteTests` prints the new heads.
public struct NotebookWelcomeNote: Sendable {
    public let id: UUID
    let name: String
    let heads: Set<String>
    let text: String

    public static let english = Self(
        id: UUID(uuidString: "CE0DE997-2CAB-4B2F-9420-77D607896935")!,
        name: "Hi •_•",
        heads: ["f0f72859b7ee8039158b323907fd4c7ed04fb0aaf52f8f1c04eea403bd806ecb"],
        text: englishText)

    public static let german = Self(
        id: UUID(uuidString: "4840E4A8-2C3A-4E2E-9438-594788FDB50B")!,
        name: "Hi •_•",
        heads: ["fc8382931381e7a305a38e74fe14f95d8e60d3b203a1a36c480ff3afd1a590ba"],
        text: germanText)

    static let versions = [english, german]

    func snapshot() throws -> NoteSnapshot {
        let date = Date(timeIntervalSince1970: 1_792_195_200)
        return try NoteDocument(
            noteID: id, text: text,
            metadata: NoteMetadata(createdAt: date, modifiedAt: date),
            actor: ActorId(uuid: UUID(uuidString: "A51A9304-C091-428A-AD8E-DE78E527E77B")!)
        ).snapshot()
    }

    private static let englishText = """
        I'm your first note. Edit me, keep me, or just throw me away.

        meh.md is meant to be simple: Markdown notes and iCloud sync that just works. Edit the same note on multiple devices, even offline. Changes merge automatically, without conflicts 🙌

        ### A few things you can try out

        - [ ] Style a word or sentence with the formatting bar.
        - [ ] Type `[[` to link another note.
        - [ ] Open meh.md on another device. I'll be there.

        ### Good to know

        - Recent notes wait at the top of Files. Pin the ones you love.
        - Long-press (or right-click) a note or folder to use it as a **template** or **snippet**.
        - Rewrite as often as you like. Every version stays in **…** › **Version History**.

        New to Markdown? Tap (or click) this line to peek behind it: **bold**, *italic*, ~~strike~~, ==highlight==, `code`. Or switch to **Markdown Source** to see it all.

        > P.S. I built meh.md as the notes app I always wanted: minimal, Markdown, great sync.
        > Almost boring (dare I say "meh"?), but in a good way: It just works 👌
        > Hope it does for you too :)
        > 
        > Andreas

        (P.P.S. meh.md is still a work in progress. If you notice a bug, feel free to send feedback on [GitHub](https://github.com/AndreasSko/meh.md) or via the settings.)
        """

    private static let germanText = """
        Ich bin deine erste Notiz. Schreib einfach los oder wirf mich in den Papierkorb.

        In meh.md schreibst du in Markdown. Du kannst dieselbe Notiz auf mehreren Geräten bearbeiten, auch offline. iCloud synchronisiert deine Änderungen, sobald du wieder online bist 🙌

        ### Probier’s aus

        - [ ] Markiere ein Wort und wähle in der Formatierungsleiste **Fett**.
        - [ ] Tippe `[[` ein, um eine andere Notiz zu verlinken.
        - [ ] Öffne diese Notiz auf einem anderen Gerät.

        ### Gut zu wissen

        - Hefte deine wichtigsten Notizen unter **Zuletzt** an.
        - Halte eine Notiz oder einen Ordner gedrückt (am Mac: Rechtsklick). So legst du **Vorlagen** und **Snippets** an.
        - Unter **…** › **Versionsverlauf** findest du frühere Versionen deiner Notiz.

        Tippe oder klicke auf diese Zeile, um zu sehen, wie Markdown funktioniert: **fett**, *kursiv*, ~~durchgestrichen~~, ==markiert==, `Code`. Im **Quelltext** siehst du alle Zeichen auf einmal.

        > P.S. Mit meh.md habe ich mir die Notizen-App gebaut, die ich immer haben wollte: schlicht, mit Markdown und zuverlässigem Sync.
        > Fast schon langweilig. Ein bisschen „meh“ eben. Aber im besten Sinne: Es funktioniert einfach 👌
        > Hoffentlich auch für dich :)
        >
        > Andreas

        (P.P.S. Ich arbeite noch an meh.md. Falls dir ein Fehler auffällt, sag mir gern auf [GitHub](https://github.com/AndreasSko/meh.md) oder über die Einstellungen Bescheid.)
        """
}
