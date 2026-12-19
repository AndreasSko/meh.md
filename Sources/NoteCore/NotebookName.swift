import Foundation

enum NotebookName {
    enum Error: Swift.Error, Equatable, LocalizedError {
        case empty
        case whitespaceOnly
        case reserved
        case pathSeparator
        case controlCharacter
        case componentTooLong

        var errorDescription: String? {
            switch self {
            case .empty, .whitespaceOnly: String(localized: "Enter a name for this item.")
            case .reserved: String(localized: "Choose a name other than . or ..")
            case .pathSeparator: String(localized: "Names cannot contain / or \\.")
            case .controlCharacter: String(localized: "Names cannot contain control characters.")
            case .componentTooLong: String(localized: "This name is too long. Choose a shorter name.")
            }
        }
    }

    static func validate(_ name: String) throws {
        guard !name.isEmpty else {
            throw Error.empty
        }
        guard name != ".", name != ".." else {
            throw Error.reserved
        }
        guard !name.contains("/"), !name.contains("\\") else {
            throw Error.pathSeparator
        }
        guard
            name.unicodeScalars.allSatisfy({
                $0.properties.generalCategory != .control
            })
        else {
            throw Error.controlCharacter
        }
        guard
            !name.unicodeScalars.allSatisfy({
                CharacterSet.whitespacesAndNewlines.contains($0)
            })
        else {
            throw Error.whitespaceOnly
        }
        guard name.utf8.count <= 255 else {
            throw Error.componentTooLong
        }
    }

    static func collisionKey(_ name: String) -> String {
        name
            .precomposedStringWithCanonicalMapping
            .folding(
                options: [.caseInsensitive],
                locale: Locale(identifier: "en_US_POSIX")
            )
            .precomposedStringWithCanonicalMapping
    }

    /// `keepsExtension` keeps any extension, for files such as `Plan.pdf`.
    /// Notes keep only `.md` and `.markdown`, as older versions do, so
    /// every device shows a note under the same name.
    static func collisionName(
        _ name: String,
        id: UUID,
        attempt: Int = 1,
        keepsExtension: Bool = false
    ) -> String {
        let lowercased = name.lowercased(with: Locale(identifier: "en_US_POSIX"))
        var extensionLength: Int
        if lowercased.hasSuffix(".markdown") {
            extensionLength = 9
        } else if lowercased.hasSuffix(".md") {
            extensionLength = 3
        } else if keepsExtension, let dot = name.lastIndex(of: "."), dot != name.startIndex {
            extensionLength = name.distance(from: dot, to: name.endIndex)
        } else {
            extensionLength = 0
        }
        // The suffix must fit beside an extension; a huge one is just text.
        if name.suffix(extensionLength).utf8.count > 200 { extensionLength = 0 }

        let markdownExtension = String(name.suffix(extensionLength))
        var stem = String(name.dropLast(extensionLength))
        let shortID = id.uuidString.prefix(8)
        let suffix =
            attempt > 1
            ? " (\(shortID)-\(attempt))"
            : " (\(shortID))"
        let stemByteLimit = 255 - suffix.utf8.count - markdownExtension.utf8.count

        while stem.utf8.count > stemByteLimit {
            stem.removeLast()
        }
        return stem + suffix + markdownExtension
    }
}
