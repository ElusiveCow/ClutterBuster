import AppKit

/// Renaming an item in its fence: files and folders on disk, links by title.
extension FenceCoordinator {
    enum ExtensionChoice { case use, keep }

    enum RenameOutcome: Equatable {
        case renamed
        /// The name is what it was, or the rename was called off at the extension question.
        case unchanged
        /// The name can't be used. Said in an alert; editing starts again with the typed name.
        case refused(String)
        /// The file system said no, or the file is gone. Said in an alert.
        case failed(String)
    }

    /// How long a click on a selected item's name waits before it starts editing, longer than
    /// a double-click takes, as in Finder.
    static let renameClickDelay: TimeInterval = 1

    /// Files and folders that aren't installed apps, and links, can be renamed. Notes and
    /// Shortcuts can't.
    func canRename(_ item: FenceItem) -> Bool {
        switch item.kind {
        case .file: !item.path.isEmpty && !FolderDrop.isInstalledApp(item.url)
        case .link: true
        case .note, .shortcut: false
        }
    }

    // MARK: Doing it

    /// The one place that renames an item. A file or folder is renamed in its own folder with
    /// `FileManager.moveItem`, then its item follows: path, bookmark and the hidden-files ledger
    /// move to the new name, and a hidden Desktop file stays hidden. Names that are empty, hold a
    /// "/" or ":", or are taken are refused, never overwritten; an extension change asks first;
    /// and problems are shown in alerts. A link's title is what changes. Records an undo.
    @discardableResult
    func rename(_ itemID: UUID, in fenceID: UUID, to proposed: String) -> RenameOutcome {
        guard let fence = store.fence(fenceID), let item = fence.items.first(where: { $0.id == itemID }) else {
            return .failed("The item isn\u{2019}t in the fence any more.")
        }
        switch item.kind {
        case .link: return renameLink(item, in: fence, to: proposed)
        case .file: break
        case .note, .shortcut: return .refused("\(item.kindName ?? "This") items can\u{2019}t be renamed.")
        }

        let oldName = item.url.lastPathComponent
        func refuse(_ title: String, _ detail: String) -> RenameOutcome {
            Log.write("rename: refused \"\(oldName)\": \(detail)")
            showProblem(title, detail)
            return .refused(detail)
        }
        guard !FolderDrop.isInstalledApp(item.url) else {
            return refuse("\u{201C}\(oldName)\u{201D} can\u{2019}t be renamed", "It\u{2019}s an installed app, so Clutter Buster leaves its name alone.")
        }
        var name = ItemRename.cleaned(proposed)
        if let problem = ItemRename.validate(name) {
            return refuse("\u{201C}\(oldName)\u{201D} can\u{2019}t be renamed", problem.message)
        }
        guard Self.fileExists(item.path) else {
            Log.write("rename: \"\(oldName)\" can't be found")
            showProblem("\u{201C}\(oldName)\u{201D} can\u{2019}t be found", "It was moved or deleted, so it can\u{2019}t be renamed.")
            return .failed("It can\u{2019}t be found.")
        }
        guard name != oldName else { return .unchanged }

        if let change = ItemRename.extensionChange(from: oldName, to: name, isFolder: FolderDrop.isFolder(item.path)) {
            switch askExtensionChange(change) {
            case .use: break
            case .keep:
                name = ItemRename.name(name, keeping: change)
                if let problem = ItemRename.validate(name) {
                    return refuse("\u{201C}\(oldName)\u{201D} can\u{2019}t be renamed", problem.message)
                }
                guard name != oldName else { return .unchanged }
            }
        }

        switch renameFile(item, in: fenceID, to: name) {
        case .success(let url):
            let old = Self.quoted(oldName)
            let new = Self.quoted(url.lastPathComponent)
            let inode = DesktopWatcher.inode(of: url)
            recordUndo("Rename \(old) to \(new)", toast: .init(symbol: "pencil", message: "Renamed \(old) to \(new)")) {
                $0.undoRename(itemID, from: oldName, to: url.lastPathComponent, inode: inode)
            }
            return .renamed
        case .failure(let failure):
            if failure.isNameProblem { return refuse(failure.title, failure.detail) }
            Log.write("rename: couldn't rename \"\(oldName)\": \(failure.detail)")
            showProblem(failure.title, failure.detail)
            return .failed(failure.detail)
        }
    }

    struct RenameFailure: Error {
        let title: String
        let detail: String
        /// The name was the trouble, so editing can go on with it.
        let isNameProblem: Bool
    }

    /// Renames the file of `item` to `name` in its folder and updates everything that knows
    /// its path. Never replaces another file. Nothing is shown or recorded here.
    func renameFile(_ item: FenceItem, in fenceID: UUID, to name: String) -> Result<URL, RenameFailure> {
        let source = item.url
        let oldName = source.lastPathComponent
        let destination = source.deletingLastPathComponent().appendingPathComponent(name)
        let title = "\u{201C}\(oldName)\u{201D} can\u{2019}t be renamed"
        var sameFile = false
        if Self.fileExists(destination.path) {
            // On a case-insensitive volume the new name can be the file's own, in other letters.
            let existing = DesktopWatcher.inode(of: destination)
            sameFile = existing != nil && existing == DesktopWatcher.inode(of: source)
            guard sameFile else {
                return .failure(RenameFailure(
                    title: title, detail: "The name \u{201C}\(name)\u{201D} is already taken. Please choose a different name.", isNameProblem: true
                ))
            }
        }
        // Whoever watches the folder is told first, so the change is never taken for a new file.
        postPlaced([destination.path])
        do {
            if sameFile {
                // moveItem refuses a destination that exists, and a case-only change "exists",
                // so the file goes through a temporary name.
                let temporary = source.deletingLastPathComponent().appendingPathComponent(".CBRename-\(UUID().uuidString)")
                try FileManager.default.moveItem(at: source, to: temporary)
                do {
                    try FileManager.default.moveItem(at: temporary, to: destination)
                } catch {
                    try? FileManager.default.moveItem(at: temporary, to: source)
                    throw error
                }
            } else {
                try FileManager.default.moveItem(at: source, to: destination)
            }
        } catch {
            return .failure(RenameFailure(title: title, detail: error.localizedDescription, isNameProblem: false))
        }
        // Items inside a renamed folder follow it; the file itself keeps its item.
        renameDescendants(of: source.path, to: destination.path)
        follow(item, in: fenceID, to: destination, moved: false, reason: "renamed in the fence")
        Log.write("rename: \"\(oldName)\" is now \"\(name)\"")
        return .success(destination.standardizedFileURL)
    }

    private func renameDescendants(of old: String, to new: String) {
        for fence in store.fences where fence.items.contains(where: { $0.path.hasPrefix(old + "/") }) {
            store.update(fence.id) { fence in
                for index in fence.items.indices where fence.items[index].path.hasPrefix(old + "/") {
                    fence.items[index].path = new + fence.items[index].path.dropFirst(old.count)
                }
            }
        }
    }

    private func renameLink(_ item: FenceItem, in fence: Fence, to proposed: String) -> RenameOutcome {
        // Like Edit Link, an empty title goes back to the address's host.
        let typed = ItemRename.cleaned(proposed)
        let title = typed.isEmpty ? item.webURL?.host() : typed
        guard title != item.title, title != nil || item.title != nil else { return .unchanged }
        let before = item.displayName
        setLinkTitle(title, of: item.id, in: fence.id)
        let after = fencedItem(item.id)?.displayName ?? typed
        Log.write("link: renamed \"\(before)\" to \"\(after)\"")
        let old = Self.quoted(before)
        let new = Self.quoted(after)
        let oldTitle = item.title
        recordUndo("Rename \(old) to \(new)", toast: .init(symbol: "pencil", message: "Renamed \(old) to \(new)")) {
            $0.undoLinkRename(item.id, to: oldTitle, from: title)
        }
        return .renamed
    }

    private func setLinkTitle(_ title: String?, of itemID: UUID, in fenceID: UUID) {
        store.update(fenceID) { fence in
            guard let index = fence.items.firstIndex(where: { $0.id == itemID }) else { return }
            fence.items[index].title = title
        }
    }

    // MARK: Undo

    /// Renames the file back. If it was changed, moved or replaced since, nothing is touched.
    private func undoRename(_ itemID: UUID, from oldName: String, to newName: String, inode: UInt64?) {
        func stop(_ reason: String) {
            Log.write("  couldn't rename \"\(newName)\" back to \"\(oldName)\": \(reason)")
            showProblem("Couldn\u{2019}t undo the rename of \(Self.quoted(newName))", reason)
        }
        guard let fenceID = fenceID(holding: itemID), let item = fencedItem(itemID), item.isFile else {
            return stop("It isn\u{2019}t in a fence any more.")
        }
        guard item.url.lastPathComponent == newName, Self.fileExists(item.path) else {
            return stop("It has been renamed or moved since.")
        }
        guard inode == nil || DesktopWatcher.inode(of: item.url) == inode else {
            return stop("It has been replaced by another file since.")
        }
        switch renameFile(item, in: fenceID, to: oldName) {
        case .success: break
        case .failure(let failure): stop(failure.detail)
        }
    }

    private func undoLinkRename(_ itemID: UUID, to oldTitle: String?, from newTitle: String?) {
        guard let fenceID = fenceID(holding: itemID), let item = fencedItem(itemID), item.kind == .link else {
            Log.write("  the link is gone")
            showProblem("Couldn\u{2019}t undo the rename", "The link isn\u{2019}t in a fence any more.")
            return
        }
        guard item.title == newTitle else {
            Log.write("  the link was renamed again since")
            showProblem("Couldn\u{2019}t undo the rename", "The link has been renamed again since.")
            return
        }
        setLinkTitle(oldTitle, of: itemID, in: fenceID)
    }

    // MARK: Editing in the tile

    /// Starts editing an item's name in its tile, bringing the tile into view first. Returns false
    /// if the item can't be renamed or isn't there. `draft` is the text to start with when it
    /// isn't the item's name.
    @discardableResult
    func startRename(_ itemID: UUID, draft: String? = nil) -> Bool {
        guard fencesShowing, let fenceID = fenceID(holding: itemID), let fence = store.fence(fenceID),
              fence.holdsItems, let item = fence.items.first(where: { $0.id == itemID }) else { return false }
        guard canRename(item) else {
            Log.write("rename: \"\(item.finderName)\" can't be renamed")
            NSSound.beep()
            return false
        }
        if item.isFile, !Self.fileExists(item.path) {
            showProblem("\u{201C}\(item.finderName)\u{201D} can\u{2019}t be found", "It was moved or deleted, so it can\u{2019}t be renamed.")
            return false
        }
        if renamingItemID != itemID { commitRename() }
        renameClickWork?.cancel()
        closeNoteEditor()
        closeSettings()
        if fence.isCollapsed { toggleCollapse(fenceID) }
        if let tab = item.tabID, tab != fence.currentTab.id { selectTab(fenceID, tab) }
        raise(fenceID)
        NSApp.activate(ignoringOtherApps: true)
        selectedItemID = itemID
        renameDraft = draft
        renamingItemID = itemID
        Log.write("rename: editing the name of \"\(item.finderName)\" in \"\(fence.title)\"")
        return true
    }

    /// Return on the selected item: starts editing it, if this fence holds it and it can be renamed.
    func renameSelectedItem(in fenceID: UUID) -> Bool {
        guard renamingItemID == nil, let id = selectedItemID, fenceID == self.fenceID(holding: id) else { return false }
        return startRename(id)
    }

    /// The text field commits what's typed: Return, or the editing ending any other way.
    func finishRename(_ itemID: UUID, text: String?) {
        guard renamingItemID == itemID else { return }
        renamingItemID = nil
        renameDraft = nil
        renameField = nil
        guard let text, let fenceID = fenceID(holding: itemID) else { return }
        // After the field has gone, so an alert isn't raised from inside its own editing.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                // An emptied name just goes back to what it was; any other name that can't be used
                // stays in the field, so it can be fixed rather than typed again.
                if case .refused = self.rename(itemID, in: fenceID, to: text), !ItemRename.cleaned(text).isEmpty {
                    self.startRename(itemID, draft: text)
                }
            }
        }
    }

    /// Commits the name being edited, if any. A click anywhere else does this first.
    func commitRename() {
        guard let id = renamingItemID else { return }
        finishRename(id, text: (renameField as? RenameTextField)?.currentText ?? "")
    }

    func cancelRename() {
        guard let id = renamingItemID else { return }
        finishRename(id, text: nil)
        Log.write("rename: cancelled")
    }

    /// Waits `renameClickDelay`, then starts editing `itemID` if it's still the selected one.
    func scheduleRename(of itemID: UUID) {
        renameClickWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.selectedItemID == itemID, self.renamingItemID == nil else { return }
                self.startRename(itemID)
            }
        }
        renameClickWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.renameClickDelay, execute: work)
    }

    func cancelScheduledRename() {
        renameClickWork?.cancel()
        renameClickWork = nil
    }

    /// Every mouse-down in a fence window: it ends a wait for a rename, and commits one being
    /// typed unless the click is in its field.
    func fenceMouseDown(_ event: NSEvent) {
        cancelScheduledRename()
        guard renamingItemID != nil else { return }
        if let field = renameField, let window = field.window, event.window === window,
           let content = window.contentView, let hit = content.hitTest(content.superview?.convert(event.locationInWindow, from: nil) ?? .zero),
           hit === field || hit.isDescendant(of: field) { return }
        commitRename()
    }

    // MARK: Alerts

    static func showExtensionAlert(_ change: ItemRename.ExtensionChange) -> ExtensionChoice {
        let alert = NSAlert()
        alert.messageText = change.messageText
        alert.informativeText = change.informativeText
        alert.addButton(withTitle: change.useTitle)
        alert.addButton(withTitle: change.keepTitle)
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn ? .use : .keep
    }
}
