import Foundation

/// The logic behind a file item's Finder-style menu that needs no window: which commands apply
/// to which kind of item, the names copies and aliases get, and the file operations for them.
enum FileItemCommands {
    /// What a file item's path holds right now.
    enum Kind: Equatable {
        case file
        case folder
        /// An app in /Applications and the like. macOS refuses to rename, copy or trash these
        /// without an admin password, so those commands are greyed out.
        case installedApp
        /// The file is gone from its path, which the tracker shows dimmed.
        case missing
    }

    /// Which of the menu's commands are enabled.
    struct Availability: Equatable {
        var open = false
        var openWith = false
        var showInFinder = false
        var getInfo = false
        var rename = false
        var duplicate = false
        var makeAlias = false
        var moveToTrash = false
        var copy = false
        var copyPath = false
        var share = false
        var removeFromFence = true
    }

    struct Failure: Error, LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    static func kind(of url: URL) -> Kind {
        guard exists(url) else { return .missing }
        if FolderDrop.isInstalledApp(url) { return .installedApp }
        return FolderDrop.isFolder(url.path) ? .folder : .file
    }

    /// `parentExists`: a missing file can still be shown in Finder when its folder is there.
    static func availability(for kind: Kind, parentExists: Bool = true) -> Availability {
        var available = Availability()
        available.copyPath = true
        switch kind {
        case .missing:
            available.showInFinder = parentExists
        case .file, .folder:
            available = Availability(
                open: true, openWith: true, showInFinder: true, getInfo: true, rename: true, duplicate: true,
                makeAlias: true, moveToTrash: true, copy: true, copyPath: true, share: true
            )
        case .installedApp:
            available = Availability(
                open: true, openWith: true, showInFinder: true, getInfo: true, rename: false, duplicate: false,
                makeAlias: true, moveToTrash: false, copy: true, copyPath: true, share: true
            )
        }
        return available
    }

    // MARK: Names

    /// Finder's name for a copy: "name copy.ext", then "name copy 2.ext" and so on, the first one
    /// that's free. Folders keep any dots in their names. Copying a copy counts on from it, so
    /// "name copy.ext" gives "name copy 2.ext" rather than "name copy copy.ext".
    static func copyName(of name: String, isFolder: Bool, exists: (String) -> Bool) -> String {
        let ext = isFolder ? "" : (name as NSString).pathExtension
        var stem = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        if let range = stem.range(of: #" copy( \d+)?$"#, options: .regularExpression), range.lowerBound != stem.startIndex {
            stem = String(stem[..<range.lowerBound])
        }
        let suffix = ext.isEmpty ? "" : "." + ext
        var number = 1
        while true {
            let candidate = (number == 1 ? "\(stem) copy" : "\(stem) copy \(number)") + suffix
            if !exists(candidate) { return candidate }
            number += 1
        }
    }

    /// Finder's name for an alias: the whole name and " alias", as in "report.pdf alias". An app
    /// drops its ".app", as Finder shows it. Then "name alias 2" and so on.
    static func aliasName(of name: String, exists: (String) -> Bool) -> String {
        let base = (name as NSString).pathExtension.lowercased() == "app" ? (name as NSString).deletingPathExtension : name
        var number = 1
        while true {
            let candidate = number == 1 ? "\(base) alias" : "\(base) alias \(number)"
            if !exists(candidate) { return candidate }
            number += 1
        }
    }

    static func copyDestination(of source: URL, in folder: URL? = nil) -> URL {
        let folder = folder ?? source.deletingLastPathComponent()
        let name = copyName(of: source.lastPathComponent, isFolder: FolderDrop.isFolder(source.path)) { exists(folder.appendingPathComponent($0)) }
        return folder.appendingPathComponent(name)
    }

    static func aliasDestination(of source: URL, in folder: URL) -> URL {
        folder.appendingPathComponent(aliasName(of: source.lastPathComponent) { exists(folder.appendingPathComponent($0)) })
    }

    /// Also true for a broken symlink, which `fileExists` follows and misses.
    private static func exists(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
    }

    // MARK: Files

    /// Copies `source` next to itself under a free name and returns the copy. With `clearHidden`,
    /// for a file Clutter Buster hid, the copy doesn't keep the hidden flag it inherits; the copy
    /// isn't fenced, so nothing would ever unhide it. Nothing is overwritten.
    ///
    /// The copy is made under a temporary dotted name and renamed once it's finished and visible,
    /// so a watcher of the folder never sees it half-copied or hidden: it first sees a finished,
    /// visible file, which is a new file like any other.
    static func duplicate(_ source: URL, clearHidden: Bool) throws -> URL {
        let folder = source.deletingLastPathComponent()
        let temporary = folder.appendingPathComponent(".CBCopy-\(UUID().uuidString)")
        do {
            try FileManager.default.copyItem(at: source, to: temporary)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw Failure(reason: error.localizedDescription)
        }
        // The temporary name is a dotfile, which stays hidden by name until it's renamed.
        if clearHidden { HiddenFiles.showCopy(temporary) }
        do {
            // A name taken in the meantime fails the move; the next free one is tried.
            for _ in 0..<5 {
                let destination = copyDestination(of: source)
                do {
                    try FileManager.default.moveItem(at: temporary, to: destination)
                    if clearHidden { HiddenFiles.showCopy(destination) }
                    return destination
                } catch let error as CocoaError where error.code == .fileWriteFileExists {
                    continue
                }
            }
            throw Failure(reason: "A free name for the copy couldn\u{2019}t be found.")
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error is Failure ? error : Failure(reason: error.localizedDescription)
        }
    }

    /// Writes a Finder alias for `source` into `folder` and returns it. Nothing is overwritten.
    static func makeAlias(of source: URL, in folder: URL, clearHidden: Bool) throws -> URL {
        let destination = aliasDestination(of: source, in: folder)
        guard !exists(destination) else { throw Failure(reason: "\u{201C}\(destination.lastPathComponent)\u{201D} already exists.") }
        do {
            let data = try source.bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
            try URL.writeBookmarkData(data, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw Failure(reason: error.localizedDescription)
        }
        if clearHidden { HiddenFiles.showCopy(destination) }
        return destination
    }
}
