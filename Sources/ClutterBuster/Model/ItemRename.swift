import Foundation

/// The pure side of renaming an item in a fence: which names are allowed, what Finder
/// pre-selects when editing one, and what it asks when the extension changes.
enum ItemRename {
    enum Problem: Equatable {
        case empty
        case forbiddenCharacter(Character)
        case tooLong

        var message: String {
            switch self {
            case .empty: "Type a name."
            case .forbiddenCharacter(let character): "Names can\u{2019}t contain \u{201C}\(character)\u{201D}. Please choose a different name."
            case .tooLong: "That name is too long. Please choose a shorter name."
            }
        }
    }

    static let forbiddenCharacters: Set<Character> = ["/", ":"]
    /// The longest a name can be on disk.
    static let maxBytes = 255

    /// What's typed, without the spaces and line breaks around it.
    static func cleaned(_ typed: String) -> String {
        typed.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Why `name`, already cleaned, can't be used for a file or folder. Nil if it can.
    static func validate(_ name: String) -> Problem? {
        guard !name.isEmpty, name != ".", name != ".." else { return .empty }
        if let bad = name.first(where: forbiddenCharacters.contains) { return .forbiddenCharacter(bad) }
        if name.contains("\0") { return .forbiddenCharacter("\0") }
        if name.utf8.count > maxBytes { return .tooLong }
        return nil
    }

    /// A change that only swaps letter case, which a case-insensitive volume treats as the
    /// same name.
    static func isCaseOnlyChange(from old: String, to new: String) -> Bool {
        old != new && old.compare(new, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) == .orderedSame
    }

    /// The part of the name selected when editing starts: everything before the extension,
    /// as in Finder. A folder, or a name without an extension, is selected whole.
    static func selectionRange(in name: String, isFolder: Bool) -> NSRange {
        let whole = NSRange(location: 0, length: (name as NSString).length)
        guard !isFolder else { return whole }
        let ext = (name as NSString).pathExtension
        guard !ext.isEmpty else { return whole }
        let length = whole.length - (ext as NSString).length - 1
        return length > 0 ? NSRange(location: 0, length: length) : whole
    }

    struct ExtensionChange: Equatable {
        /// Without the dot; never empty, since adding an extension isn't asked about.
        let from: String
        /// Without the dot; empty when the extension is removed.
        let to: String

        var isRemoval: Bool { to.isEmpty }

        var messageText: String {
            isRemoval
                ? "Are you sure you want to remove the extension \u{201C}.\(from)\u{201D}?"
                : "Are you sure you want to change the extension from \u{201C}.\(from)\u{201D} to \u{201C}.\(to)\u{201D}?"
        }

        var informativeText: String {
            isRemoval
                ? "If you remove the extension, your document may open in a different application."
                : "If you make this change, your document may open in a different application."
        }

        /// The button that goes ahead: "Use .xyz", or "Remove" for no extension.
        var useTitle: String { isRemoval ? "Remove" : "Use .\(to)" }
        var keepTitle: String { "Keep .\(from)" }
    }

    /// What Finder asks about: a file that had an extension and would get another, or none.
    /// Folders, and files without an extension, rename freely. Letter case doesn't count.
    static func extensionChange(from old: String, to new: String, isFolder: Bool) -> ExtensionChange? {
        guard !isFolder else { return nil }
        let oldExtension = (old as NSString).pathExtension
        let newExtension = (new as NSString).pathExtension
        guard !oldExtension.isEmpty, oldExtension.caseInsensitiveCompare(newExtension) != .orderedSame else { return nil }
        return ExtensionChange(from: oldExtension, to: newExtension)
    }

    /// `typed` with the old extension put back, for "Keep .xyz".
    static func name(_ typed: String, keeping change: ExtensionChange) -> String {
        var base = typed
        if !change.to.isEmpty, base.lowercased().hasSuffix("." + change.to.lowercased()) {
            base.removeLast(change.to.count + 1)
        }
        while base.hasSuffix(".") { base.removeLast() }
        return base.isEmpty ? typed : base + "." + change.from
    }
}
