import AppKit
import UniformTypeIdentifiers

/// The commands of a file or folder item's Finder-style menu (see `FileItemMenu`): each acts on
/// the real file, as the same command would on the Desktop. Problems are shown in an alert with
/// the reason, and nothing is ever overwritten.
extension FenceCoordinator {
    /// An app that can open a file, for the Open With menu.
    struct AppChoice: Equatable {
        let url: URL
        /// The name shown in the menu, with the version added when two apps share a name.
        let name: String
        let isDefault: Bool
    }

    /// The apps that can open `url`, the default one first, then the rest by name. The same app
    /// listed twice is shown once; two different copies of an app get their versions added.
    static func applications(toOpen url: URL) -> [AppChoice] {
        let workspace = NSWorkspace.shared
        let defaultApp = workspace.urlForApplication(toOpen: url)?.standardizedFileURL
        var seen: Set<String> = []
        var urls: [URL] = []
        for app in ([defaultApp].compactMap { $0 }) + workspace.urlsForApplications(toOpen: url).map(\.standardizedFileURL) {
            guard seen.insert(app.path).inserted else { continue }
            urls.append(app)
        }
        func name(_ app: URL) -> String { FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "") }
        let counts = Dictionary(grouping: urls, by: name).mapValues(\.count)
        let choices = urls.map { app -> AppChoice in
            var title = name(app)
            if counts[title, default: 0] > 1, let version = Bundle(url: app)?.infoDictionary?["CFBundleShortVersionString"] as? String {
                title += " (\(version))"
            }
            return AppChoice(url: app, name: title, isDefault: app == defaultApp)
        }
        return choices.sorted { a, b in
            a.isDefault != b.isDefault ? a.isDefault : a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    private func problem(_ title: String, _ detail: String, _ log: String) {
        Log.write(log)
        showProblem(title, detail)
    }

    /// The item's file, if it's there; otherwise says it can't be found.
    private func presentFile(_ item: FenceItem, doing what: String) -> URL? {
        guard item.isFile, !item.path.isEmpty else { return nil }
        guard Self.fileExists(item.path) else {
            problem("\u{201C}\(item.finderName)\u{201D} can\u{2019}t be found", "It was moved or deleted, so it can\u{2019}t be \(what).", "\(what): \"\(item.finderName)\" can't be found")
            return nil
        }
        return item.url
    }

    // MARK: Open With

    /// Opens the item's file with `app`. With `makeDefault` the app also becomes the one that
    /// opens every file of this type, as Finder's Always Open With does.
    func openWith(_ item: FenceItem, app: URL, makeDefault: Bool = false) {
        guard let url = presentFile(item, doing: "opened") else { return }
        let appName = FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")
        Log.write("open with: \"\(item.finderName)\" with \(appName)\(makeDefault ? ", always" : "")")
        endPeek(.openedItem)
        lowerRaisedFence()
        NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) { [weak self] _, error in
            guard let error else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.problem(
                        "\u{201C}\(item.finderName)\u{201D} couldn\u{2019}t be opened with \(appName)", error.localizedDescription,
                        "open with: couldn't open \"\(item.finderName)\" with \(appName): \(error.localizedDescription)"
                    )
                }
            }
        }
        if makeDefault { setDefaultApp(app, for: url, appName: appName) }
    }

    /// Whether Always Open With applies: a file has a type to set the default for; a folder doesn't.
    static func canChooseDefault(for url: URL) -> Bool { !FolderDrop.isFolder(url.path) }

    private func setDefaultApp(_ app: URL, for url: URL, appName: String) {
        NSWorkspace.shared.setDefaultApplication(at: app, toOpenContentTypeOfFileAt: url) { [weak self] error in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let error {
                        self?.problem(
                            "Couldn\u{2019}t make \(appName) the default", error.localizedDescription,
                            "open with: couldn't make \(appName) the default for \"\(url.lastPathComponent)\": \(error.localizedDescription)"
                        )
                    } else {
                        Log.write("open with: \(appName) now opens every file like \"\(url.lastPathComponent)\"")
                    }
                }
            }
        }
    }

    /// Other…: asks for an app, then opens the file with it. Run after the menu has closed.
    func chooseAppAndOpen(_ item: FenceItem) {
        guard let url = presentFile(item, doing: "opened") else { return }
        let panel = NSOpenPanel()
        panel.title = "Open With"
        panel.message = "Choose an app to open \u{201C}\(item.finderName)\u{201D}."
        panel.prompt = "Open"
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.treatsFilePackagesAsDirectories = false
        var always: NSButton?
        if Self.canChooseDefault(for: url) {
            let box = NSButton(checkboxWithTitle: "Always Open With", target: nil, action: nil)
            box.sizeToFit()
            panel.accessoryView = box
            if #available(macOS 10.11, *) { panel.isAccessoryViewDisclosed = true }
            always = box
        }
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let app = panel.url else { return }
        openWith(item, app: app, makeDefault: always?.state == .on)
    }

    // MARK: Get Info

    func showInfo(_ item: FenceItem) {
        guard let url = presentFile(item, doing: "shown") else { return }
        Log.write("get info: \"\(item.finderName)\"")
        endPeek(.revealedInFinder)
        lowerRaisedFence()
        desktop.showInfo(of: url) { [weak self] reason in
            guard let reason else { return }
            self?.problem(
                "Couldn\u{2019}t show info for \u{201C}\(item.finderName)\u{201D}", reason,
                "get info: couldn't show \"\(item.finderName)\": \(reason)"
            )
        }
    }

    // MARK: Duplicate and Make Alias

    /// Duplicate: a copy next to the original, named like Finder's. The copy isn't added to the
    /// fence; on the Desktop it shows as a new file, which the new-file watcher may offer. A copy
    /// of a file Clutter Buster hid isn't hidden. `completion` gets the copy, or nil.
    func duplicate(_ itemID: UUID, completion: ((URL?) -> Void)? = nil) {
        guard let item = fencedItem(itemID), let source = presentFile(item, doing: "duplicated") else {
            completion?(nil)
            return
        }
        guard FileItemCommands.kind(of: source) != .installedApp else {
            problem(
                "\u{201C}\(item.finderName)\u{201D} can\u{2019}t be duplicated", "It\u{2019}s an installed app, so Clutter Buster leaves it in its Applications folder.",
                "duplicate: \"\(item.finderName)\" is an installed app"
            )
            completion?(nil)
            return
        }
        let wasHidden = desktop.hiddenFiles.paths.contains(source.standardizedFileURL.path)
        Log.write("duplicate: \"\(item.finderName)\"\(wasHidden ? " (hidden by Clutter Buster; the copy won't be)" : "")")
        // Copying a big folder takes a while; the fences stay responsive meanwhile.
        Task.detached(priority: .userInitiated) { [weak self] in
            let result = Result { try FileItemCommands.duplicate(source, clearHidden: wasHidden) }
            await self?.duplicateFinished(item, result, completion)
        }
    }

    private func duplicateFinished(_ item: FenceItem, _ result: Result<URL, Error>, _ completion: ((URL?) -> Void)?) {
        switch result {
        case .success(let copy):
            Log.write("duplicate: \"\(item.finderName)\" is now also \"\(copy.lastPathComponent)\" in \"\(copy.deletingLastPathComponent().path)\"")
            completion?(copy)
        case .failure(let error):
            problem(
                "\u{201C}\(item.finderName)\u{201D} couldn\u{2019}t be duplicated", error.localizedDescription,
                "duplicate: couldn't copy \"\(item.finderName)\": \(error.localizedDescription)"
            )
            completion?(nil)
        }
    }

    /// Make Alias: a Finder alias named "name alias" next to the original, or on the Desktop for
    /// an installed app or a folder that can't be written to. Not added to the fence.
    @discardableResult
    func makeAlias(_ itemID: UUID) -> URL? {
        guard let item = fencedItem(itemID), let source = presentFile(item, doing: "aliased") else { return nil }
        var folder = source.deletingLastPathComponent()
        if FileItemCommands.kind(of: source) == .installedApp || !FileManager.default.isWritableFile(atPath: folder.path) {
            folder = DesktopIconService.desktopURL
        }
        let wasHidden = desktop.hiddenFiles.paths.contains(source.standardizedFileURL.path)
        do {
            let alias = try FileItemCommands.makeAlias(of: source, in: folder, clearHidden: wasHidden)
            Log.write("make alias: \"\(alias.lastPathComponent)\" for \"\(item.finderName)\" in \"\(folder.path)\"")
            return alias
        } catch {
            problem(
                "Couldn\u{2019}t make an alias of \u{201C}\(item.finderName)\u{201D}", error.localizedDescription,
                "make alias: couldn't alias \"\(item.finderName)\": \(error.localizedDescription)"
            )
            return nil
        }
    }

    // MARK: Move to Trash

    /// Move to Trash: the file goes to the Trash and its item leaves the fence, the same way as
    /// when the file is trashed in Finder (`followTrashed`), with an Undo only if the file can be
    /// put back. A hidden Desktop file is unhidden first, so it isn't invisible in the Trash; if
    /// the Trash refuses it, it's hidden again.
    @discardableResult
    func moveToTrash(_ itemID: UUID) -> Bool {
        guard let fenceID = fenceID(holding: itemID), let item = fencedItem(itemID),
              let url = presentFile(item, doing: "moved to the Trash") else { return false }
        guard FileItemCommands.kind(of: url) != .installedApp else {
            problem(
                "\u{201C}\(item.finderName)\u{201D} can\u{2019}t be moved to the Trash", "It\u{2019}s an installed app, so Clutter Buster leaves it in its Applications folder.",
                "trash: \"\(item.finderName)\" is an installed app"
            )
            return false
        }
        let ledgered = desktop.hiddenFiles.paths.contains(url.standardizedFileURL.path)
        if item.isOnDesktop { unhide([item], placing: false) }
        let trashURL: URL
        do {
            trashURL = try trashFile(url)
        } catch {
            if ledgered { hide([item]) }
            problem(
                "\u{201C}\(item.finderName)\u{201D} couldn\u{2019}t be moved to the Trash", error.localizedDescription,
                "trash: couldn't move \"\(item.finderName)\" to the Trash: \(error.localizedDescription)"
            )
            return false
        }
        Log.write("trash: moved \"\(item.finderName)\" to the Trash")
        followTrashed(item, in: fenceID, to: trashURL, reason: "Move to Trash")
        return true
    }

    // MARK: Copy

    /// Copy "name": the file itself goes on the pasteboard, so Command-V in Finder pastes a copy.
    func copyFile(_ item: FenceItem) {
        guard let url = presentFile(item, doing: "copied") else { return }
        pasteboard.clearContents()
        pasteboard.writeObjects([url as NSURL])
        Log.write("copy: \"\(item.finderName)\" is on the pasteboard")
    }

    func copyPath(_ item: FenceItem) {
        guard item.isFile, !item.path.isEmpty else { return }
        pasteboard.clearContents()
        pasteboard.setString(item.path, forType: .string)
        Log.write("copy path: \"\(item.path)\"")
    }
}
