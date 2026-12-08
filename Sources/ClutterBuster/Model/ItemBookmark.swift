import Foundation

/// Bookmarks that let a fence item follow its file when it's renamed or moved elsewhere.
/// They're ordinary bookmarks, not security-scoped ones, since the app isn't sandboxed. A
/// bookmark finds the file by its identity on the volume, so it still resolves after the
/// path it was made for is gone.
enum ItemBookmark {
    static func make(for url: URL) -> Data? {
        try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    struct Resolved: Equatable {
        let url: URL
        /// The system says the bookmark should be made again.
        let isStale: Bool
    }

    /// Where the bookmark's file is now, or nil if it can't be found. Never shows UI or mounts
    /// a volume, so an unplugged drive just fails.
    static func resolve(_ data: Data) -> Resolved? {
        var stale = false
        guard let url = try? URL(
            resolvingBookmarkData: data, options: [.withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &stale
        ) else { return nil }
        let standard = url.standardizedFileURL
        guard (try? FileManager.default.attributesOfItem(atPath: standard.path)) != nil else { return nil }
        return Resolved(url: standard, isStale: stale)
    }

    /// What became of a file that's no longer at its old path.
    enum Outcome: Equatable {
        /// Still in the same folder under another name.
        case renamed(URL)
        /// In another folder.
        case moved(URL)
        /// In the Trash.
        case trashed(URL)
        /// Not found, or it can't be known where it went. The item is left as it is.
        case unresolvable
    }

    /// Follows a file that has gone from `path`.
    static func follow(_ data: Data, from path: String) -> (outcome: Outcome, isStale: Bool) {
        guard let resolved = resolve(data) else { return (.unresolvable, false) }
        return (classify(oldPath: path, resolved: resolved.url), resolved.isStale)
    }

    static func classify(oldPath: String, resolved: URL) -> Outcome {
        let new = resolved.standardizedFileURL
        if new.path == URL(fileURLWithPath: oldPath).standardizedFileURL.path { return .unresolvable }
        if isInTrash(new) { return .trashed(new) }
        let oldFolder = URL(fileURLWithPath: oldPath).deletingLastPathComponent().resolvingSymlinksInPath().path
        let newFolder = new.deletingLastPathComponent().resolvingSymlinksInPath().path
        return oldFolder == newFolder ? .renamed(new) : .moved(new)
    }

    /// In the user's Trash, or the one on another volume.
    static func isInTrash(_ url: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        let path = url.standardizedFileURL.path
        if path.hasPrefix(home.appendingPathComponent(".Trash").standardizedFileURL.path + "/") { return true }
        if path.hasPrefix("/.Trashes/") { return true }
        return path.hasPrefix("/Volumes/") && path.contains("/.Trashes/")
    }
}
