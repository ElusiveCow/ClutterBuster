import AppKit

/// Fence items follow their files when they're renamed or moved elsewhere, which Finder and
/// other apps do without telling the fence. Each file item keeps a bookmark (`ItemBookmark`);
/// `ItemTracker` notices that a path may have changed, and `followMissingItems` resolves the
/// bookmarks of the items whose files are gone from their paths.
extension FenceCoordinator {
    static func fileExists(_ path: String) -> Bool {
        // Not `fileExists`, which follows symlinks and misses a broken one.
        (try? FileManager.default.attributesOfItem(atPath: path)) != nil
    }

    /// How long an item whose file couldn't be found is left alone by checks that aren't
    /// launch or activation.
    static let lostRetryInterval: TimeInterval = 30

    // MARK: Tracking

    func startTracking() {
        tracker.folders = { [weak self] in self?.trackedFolders() ?? [] }
        tracker.check = { [weak self] immediate, reason in
            self?.followMissingItems(reason: reason, immediate: immediate) ?? false
        }
        tracker.start()
    }

    /// The Desktop, which holds most fenced files, and the folder of every other fenced file.
    func trackedFolders() -> Set<String> {
        var folders: Set<String> = [DesktopIconService.desktopURL.standardizedFileURL.path]
        for fence in store.fences {
            for item in fence.items where item.isFile && item.bookmark != nil && !item.path.isEmpty {
                folders.insert(item.url.deletingLastPathComponent().standardizedFileURL.path)
            }
        }
        return folders
    }

    // MARK: Bookmarks

    /// Gives file items that lack a bookmark one, if their file is there, and makes the
    /// bookmarks that have gone stale, or that point at another file than the one now at the
    /// item's path, again. Items whose files are missing are left as they are.
    func backfillBookmarks() {
        var made = 0
        var refreshed = 0
        var failed = 0
        for fence in store.fences {
            var updates: [(UUID, Data)] = []
            for item in fence.items where item.isFile && !item.path.isEmpty && Self.fileExists(item.path) {
                itemInodes[item.id] = DesktopWatcher.inode(of: item.url)
                if let bookmark = item.bookmark {
                    // The file at the path wins: a bookmark for another file, say the backup an
                    // app left when it saved over this one, would lead the item astray.
                    if let resolved = ItemBookmark.resolve(bookmark),
                       !resolved.isStale,
                       resolved.url.resolvingSymlinksInPath().path == item.url.resolvingSymlinksInPath().path { continue }
                    guard let fresh = ItemBookmark.make(for: item.url) else { continue }
                    updates.append((item.id, fresh))
                    refreshed += 1
                } else if let data = ItemBookmark.make(for: item.url) {
                    updates.append((item.id, data))
                    made += 1
                } else {
                    failed += 1
                }
            }
            guard !updates.isEmpty else { continue }
            store.update(fence.id) { fence in
                for (id, data) in updates {
                    guard let index = fence.items.firstIndex(where: { $0.id == id }) else { continue }
                    fence.items[index].bookmark = data
                }
            }
        }
        if made + refreshed + failed > 0 {
            Log.write("bookmarks: made \(made), refreshed \(refreshed) stale, \(failed) file(s) couldn't have one")
        }
    }

    // MARK: Following

    /// Finds the file items whose files are gone from their paths and follows each by its
    /// bookmark: a rename in the same folder or a move to another keeps the item, and a file
    /// in the Trash takes it out of the fence. An item whose file can't be found stays as it is,
    /// so a drive that's unplugged for a while doesn't lose its items.
    ///
    /// Unless `immediate`, a file has to stay missing for `ItemTracker.settleTime` first. Returns
    /// true if some item is missing but not settled yet, so the caller checks again.
    @discardableResult
    func followMissingItems(reason: String, immediate: Bool) -> Bool {
        let now = Date()
        var unsettled = false
        var live: Set<UUID> = []
        for fence in store.fences {
            for item in fence.items where item.isFile && !item.path.isEmpty {
                live.insert(item.id)
                guard !Self.fileExists(item.path) else {
                    itemMissingSince[item.id] = nil
                    itemLostAt[item.id] = nil
                    refreshIfReplaced(item, in: fence.id)
                    continue
                }
                guard let bookmark = item.bookmark else { continue }
                if !immediate, let lost = itemLostAt[item.id], now.timeIntervalSince(lost) < Self.lostRetryInterval { continue }
                let since = itemMissingSince[item.id] ?? now
                itemMissingSince[item.id] = since
                if !immediate, now.timeIntervalSince(since) < ItemTracker.settleTime {
                    unsettled = true
                    continue
                }
                itemMissingSince[item.id] = nil
                switch ItemBookmark.follow(bookmark, from: item.path).outcome {
                case .renamed(let url): follow(item, in: fence.id, to: url, moved: false, reason: reason)
                case .moved(let url): follow(item, in: fence.id, to: url, moved: true, reason: reason)
                case .trashed(let url): followTrashed(item, in: fence.id, to: url, reason: reason)
                case .unresolvable:
                    if itemLostAt[item.id] == nil {
                        Log.write("tracker: couldn't find \"\(item.finderName)\" (was \(item.path)); its item stays in \"\(fence.title)\" (\(reason))")
                    }
                    itemLostAt[item.id] = now
                }
            }
        }
        itemInodes = itemInodes.filter { live.contains($0.key) }
        itemMissingSince = itemMissingSince.filter { live.contains($0.key) }
        itemLostAt = itemLostAt.filter { live.contains($0.key) }
        return unsettled
    }

    /// A file saved over, or swapped for another under the same name, isn't the file the bookmark
    /// knows, so the bookmark is made again. Otherwise renaming the new file later would send the
    /// item to the old one.
    private func refreshIfReplaced(_ item: FenceItem, in fenceID: UUID) {
        guard item.bookmark != nil, let inode = DesktopWatcher.inode(of: item.url) else { return }
        defer { itemInodes[item.id] = inode }
        if let known = itemInodes[item.id] {
            guard known != inode else { return }
        } else if let bookmark = item.bookmark, let resolved = ItemBookmark.resolve(bookmark), !resolved.isStale,
                  resolved.url.resolvingSymlinksInPath().path == item.url.resolvingSymlinksInPath().path {
            // First look at this item: its bookmark is for the file that's there.
            return
        }
        guard let fresh = ItemBookmark.make(for: item.url) else { return }
        store.update(fenceID) { fence in
            guard let index = fence.items.firstIndex(where: { $0.id == item.id }) else { return }
            fence.items[index].bookmark = fresh
        }
        Log.write("tracker: \"\(item.finderName)\" was replaced by another file under the same name, so its bookmark was made again")
    }

    /// The item's file is now at `url`. A rename keeps everything about the item, including
    /// its Desktop position, and its hidden file's ledger entry and flag move with it. A move
    /// to another folder makes it a plain reference: a hidden Desktop file is let go (it isn't
    /// on the Desktop any more), and a file that arrived on the Desktop is hidden like the rest.
    func follow(_ item: FenceItem, in fenceID: UUID, to url: URL, moved: Bool, reason: String) {
        guard let fence = store.fence(fenceID) else { return }
        let old = item.path
        let new = url.standardizedFileURL.path
        if let other = store.fences.first(where: { $0.items.contains { $0.id != item.id && $0.isFile && $0.path == new } }) {
            Log.write("tracker: \"\(item.finderName)\" is now \"\(new)\", which \"\(other.title)\" holds already; its item stays as it is")
            itemLostAt[item.id] = Date()
            return
        }
        var updated = item
        itemInodes[item.id] = DesktopWatcher.inode(of: url)
        store.update(fenceID) { fence in
            guard let index = fence.items.firstIndex(where: { $0.id == item.id }) else { return }
            fence.items[index].path = new
            fence.items[index].bookmark = ItemBookmark.make(for: url) ?? item.bookmark
            if moved { fence.items[index].originalDesktopPosition = nil }
            updated = fence.items[index]
        }
        // A file that comes to the Desktop isn't a new file, and neither is one renamed there.
        if DesktopIconService.isOnDesktop(url) { postPlaced([new]) }
        let ledgered = desktop.hiddenFiles.paths.contains(old)
        if moved {
            desktop.hiddenFiles.release(old, nowAt: url)
        } else {
            desktop.hiddenFiles.rename(from: old, to: new)
        }
        if revealed.remove(old) != nil, !moved { revealed.insert(new) }
        let what = moved ? "moved to \"\(url.deletingLastPathComponent().path)\" as" : "renamed"
        Log.write("follow: \"\((old as NSString).lastPathComponent)\" was \(what) \"\(url.lastPathComponent)\"; its item in \"\(fence.title)\" follows\(ledgered ? (moved ? ", and it's no longer hidden" : ", and stays hidden") : "") (\(reason))")
        // Hidden again if it was on the Desktop but visible, as after a rename while the app
        // wasn't running; a file already hidden by us stays so.
        hide([updated])
    }

    /// The item's file is in the Trash: the item leaves the fence, and the file's hidden flag
    /// and ledger entry, if we set them, go. If the file can go back where it was, Undo does that.
    private func followTrashed(_ item: FenceItem, in fenceID: UUID, to trashURL: URL, reason: String) {
        guard let fence = store.fence(fenceID), let index = fence.items.firstIndex(where: { $0.id == item.id }) else { return }
        store.update(fenceID) { $0.items.removeAll { $0.id == item.id } }
        if selectedItemID == item.id { selectedItemID = nil }
        revealed.remove(item.path)
        let wasHidden = desktop.hiddenFiles.release(item.path, nowAt: trashURL)
        Log.write("tracker: \"\(item.finderName)\" was moved to the Trash, so it's removed from \"\(fence.title)\"\(wasHidden ? " and no longer hidden" : "") (\(reason))")
        let parent = item.url.deletingLastPathComponent().path
        guard !Self.fileExists(item.path), Self.fileExists(parent) else {
            Log.write("  not undoable: its old place is taken")
            return
        }
        // macOS keeps the Trash closed to apps without Full Disk Access, and an undo that can only
        // fail is worse than none. (The file can still go back with Finder's Put Back.)
        guard canOpenTrash(trashURL.deletingLastPathComponent()) else {
            Log.write("  not undoable: the Trash is closed to Clutter Buster (no Full Disk Access)")
            return
        }
        let name = Self.quoted(item.finderName)
        recordUndo(
            "Remove \(name) (moved to the Trash)",
            toast: .init(symbol: "trash", message: "\(name) went to the Trash, so it left \(Self.quoted(fence.title))")
        ) { $0.restoreFromTrash(item, at: index, into: fenceID, from: trashURL) }
    }

    /// Undo for a file that was trashed: takes it out of the Trash, back to its old path, and
    /// puts its item back. Anything that changed meanwhile stops it, with a message.
    private func restoreFromTrash(_ item: FenceItem, at index: Int, into fenceID: UUID, from trashURL: URL) {
        let name = Self.quoted(item.finderName)
        func stop(_ reason: String) {
            Log.write("  couldn't put \"\(item.finderName)\" back: \(reason)")
            showProblem("Couldn\u{2019}t put \(name) back", reason)
        }
        guard store.fence(fenceID) != nil else { return stop("Its fence is gone.") }
        guard Self.fileExists(trashURL.path) else { return stop("It isn\u{2019}t in the Trash any more.") }
        guard !Self.fileExists(item.path) else { return stop("Something else is at \(item.path) now.") }
        if let bookmark = item.bookmark, let resolved = ItemBookmark.resolve(bookmark),
           resolved.url.resolvingSymlinksInPath().path != trashURL.resolvingSymlinksInPath().path {
            return stop("The file in the Trash has changed since.")
        }
        // The file coming back to the Desktop isn't a new file.
        postPlaced([item.path])
        do {
            try FileManager.default.moveItem(at: trashURL, to: item.url)
        } catch {
            return stop(error.localizedDescription)
        }
        var restored = item
        restored.bookmark = ItemBookmark.make(for: item.url) ?? item.bookmark
        putBack(restored, at: index, into: fenceID)
    }

    /// Tells the new-file watcher that Clutter Buster put these files where they are.
    func postPlaced(_ paths: [String]) {
        NotificationCenter.default.post(name: .clutterBusterDidPlaceFiles, object: self, userInfo: [HiddenFiles.pathsKey: paths])
    }

    // MARK: Alerts

    static func showProblemAlert(_ message: String, _ detail: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        alert.informativeText = detail
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
