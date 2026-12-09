import XCTest
@testable import ClutterBuster

/// The Finder-style item menu: names for copies and aliases, which commands apply to which
/// kind of item, and the file operations, with throwaway files under the temporary folder.
/// Nothing here touches the real layout, ledger, Desktop or clipboard.
@MainActor
final class FileItemCommandsTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        root = base.appendingPathComponent("CBMenuTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    @discardableResult
    private func makeFile(_ name: String, text: String = "hello") throws -> URL {
        let url = root.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func makeFolder(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func names(_ url: URL? = nil) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: (url ?? root).path)) ?? []).sorted()
    }

    // MARK: Copy names

    private func copyName(_ name: String, isFolder: Bool = false, taken: Set<String> = []) -> String {
        FileItemCommands.copyName(of: name, isFolder: isFolder) { taken.contains($0) }
    }

    func testCopyNameAddsCopyBeforeTheExtension() {
        XCTAssertEqual(copyName("report.pdf"), "report copy.pdf")
        XCTAssertEqual(copyName("notes"), "notes copy")
    }

    func testCopyNameCountsOnWhenTaken() {
        XCTAssertEqual(copyName("a.txt", taken: ["a copy.txt"]), "a copy 2.txt")
        XCTAssertEqual(copyName("a.txt", taken: ["a copy.txt", "a copy 2.txt"]), "a copy 3.txt")
        // A gap is filled first.
        XCTAssertEqual(copyName("a.txt", taken: ["a copy 2.txt"]), "a copy.txt")
    }

    func testCopyOfACopyCountsOnLikeFinder() {
        XCTAssertEqual(copyName("a copy.txt", taken: ["a.txt", "a copy.txt"]), "a copy 2.txt")
        XCTAssertEqual(copyName("a copy 2.txt", taken: ["a.txt", "a copy.txt", "a copy 2.txt"]), "a copy 3.txt")
    }

    func testCopyNameOfAMultiDotNameSplitsAtTheLastDot() {
        XCTAssertEqual(copyName("archive.tar.gz"), "archive.tar copy.gz")
        XCTAssertEqual(copyName("v1.2.3.txt", taken: ["v1.2.3 copy.txt"]), "v1.2.3 copy 2.txt")
    }

    func testCopyNameOfAFolderKeepsItsDots() {
        XCTAssertEqual(copyName("Project v1.2", isFolder: true), "Project v1.2 copy")
        XCTAssertEqual(copyName("Project v1.2", isFolder: true, taken: ["Project v1.2 copy"]), "Project v1.2 copy 2")
    }

    func testCopyNameOfADotFileHasNoExtension() {
        XCTAssertEqual(copyName(".bashrc"), ".bashrc copy")
    }

    func testCopyNameOfAPackageKeepsItsExtension() {
        XCTAssertEqual(copyName("Thing.app"), "Thing copy.app")
    }

    func testCopyNameOfNameThatIsJustCopyIsKept() {
        XCTAssertEqual(copyName("copy"), "copy copy")
    }

    // MARK: Alias names

    private func aliasName(_ name: String, taken: Set<String> = []) -> String {
        FileItemCommands.aliasName(of: name) { taken.contains($0) }
    }

    func testAliasNameKeepsTheWholeName() {
        XCTAssertEqual(aliasName("report.pdf"), "report.pdf alias")
        XCTAssertEqual(aliasName("folder"), "folder alias")
        XCTAssertEqual(aliasName("archive.tar.gz"), "archive.tar.gz alias")
    }

    func testAliasNameOfAnAppDropsDotApp() {
        XCTAssertEqual(aliasName("Safari.app"), "Safari alias")
    }

    func testAliasNameCountsOnWhenTaken() {
        XCTAssertEqual(aliasName("a.txt", taken: ["a.txt alias"]), "a.txt alias 2")
        XCTAssertEqual(aliasName("a.txt", taken: ["a.txt alias", "a.txt alias 2"]), "a.txt alias 3")
    }

    // MARK: Which commands apply

    func testKindOfFileFolderAndMissing() throws {
        XCTAssertEqual(FileItemCommands.kind(of: try makeFile("a.txt")), .file)
        XCTAssertEqual(FileItemCommands.kind(of: try makeFolder("dir")), .folder)
        XCTAssertEqual(FileItemCommands.kind(of: root.appendingPathComponent("gone.txt")), .missing)
    }

    func testKindOfAnInstalledApp() {
        XCTAssertEqual(FileItemCommands.kind(of: URL(fileURLWithPath: "/System/Applications/TextEdit.app")), .installedApp)
    }

    func testAnAppOutsideApplicationsIsAnOrdinaryFile() throws {
        let app = try makeFolder("Thing.app")
        XCTAssertEqual(FileItemCommands.kind(of: app), .file)
    }

    func testFilesAndFoldersGetEveryCommand() {
        for kind in [FileItemCommands.Kind.file, .folder] {
            let a = FileItemCommands.availability(for: kind)
            XCTAssertTrue(a.open && a.openWith && a.showInFinder && a.getInfo && a.rename && a.duplicate)
            XCTAssertTrue(a.makeAlias && a.moveToTrash && a.copy && a.copyPath && a.share && a.removeFromFence)
        }
    }

    func testInstalledAppsCantBeRenamedDuplicatedOrTrashed() {
        let a = FileItemCommands.availability(for: .installedApp)
        XCTAssertFalse(a.rename)
        XCTAssertFalse(a.duplicate)
        XCTAssertFalse(a.moveToTrash)
        XCTAssertTrue(a.open && a.openWith && a.getInfo && a.copy && a.share && a.showInFinder && a.copyPath && a.makeAlias)
    }

    func testAMissingFileOffersOnlyShowInFinderCopyPathAndRemove() {
        let a = FileItemCommands.availability(for: .missing, parentExists: true)
        XCTAssertEqual(a, FileItemCommands.Availability(showInFinder: true, copyPath: true, removeFromFence: true))
        XCTAssertFalse(FileItemCommands.availability(for: .missing, parentExists: false).showInFinder)
    }

    // MARK: Duplicate

    private func setHidden(_ url: URL, _ hidden: Bool) throws {
        var url = url
        var values = URLResourceValues()
        values.isHidden = hidden
        try url.setResourceValues(values)
    }

    func testDuplicateMakesACopyNextToTheOriginal() throws {
        let file = try makeFile("a.txt", text: "data")
        let copy = try FileItemCommands.duplicate(file, clearHidden: false)
        XCTAssertEqual(copy.lastPathComponent, "a copy.txt")
        XCTAssertEqual(try String(contentsOf: copy, encoding: .utf8), "data")
        XCTAssertEqual(names(), ["a copy.txt", "a.txt"])
        let second = try FileItemCommands.duplicate(file, clearHidden: false)
        XCTAssertEqual(second.lastPathComponent, "a copy 2.txt")
    }

    func testDuplicateOfAFolderCopiesItsContents() throws {
        let folder = try makeFolder("Project v1.2")
        try "x".write(to: folder.appendingPathComponent("inner.txt"), atomically: true, encoding: .utf8)
        let copy = try FileItemCommands.duplicate(folder, clearHidden: false)
        XCTAssertEqual(copy.lastPathComponent, "Project v1.2 copy")
        XCTAssertEqual(names(copy), ["inner.txt"])
    }

    func testDuplicateNeverReplacesAnExistingFile() throws {
        let file = try makeFile("a.txt")
        try makeFile("a copy.txt", text: "mine")
        let copy = try FileItemCommands.duplicate(file, clearHidden: false)
        XCTAssertEqual(copy.lastPathComponent, "a copy 2.txt")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("a copy.txt"), encoding: .utf8), "mine")
    }

    func testDuplicateLeavesNoTemporaryFileBehind() throws {
        let file = try makeFile("a.txt")
        _ = try FileItemCommands.duplicate(file, clearHidden: false)
        XCTAssertFalse(names().contains { $0.hasPrefix(".CBCopy") })
    }

    func testDuplicateOfAMissingFileFails() {
        XCTAssertThrowsError(try FileItemCommands.duplicate(root.appendingPathComponent("gone.txt"), clearHidden: false))
        XCTAssertTrue(names().isEmpty)
    }

    func testCopyOfAHiddenFileIsVisibleWhenAskedTo() throws {
        let file = try makeFile("a.txt")
        try setHidden(file, true)
        let copy = try FileItemCommands.duplicate(file, clearHidden: true)
        XCTAssertFalse(HiddenFiles.isHidden(copy))
        XCTAssertTrue(HiddenFiles.isHidden(file), "the original stays hidden")
    }

    func testCopyOfAFileTheUserHidThemselvesStaysHidden() throws {
        let file = try makeFile("a.txt")
        try setHidden(file, true)
        let copy = try FileItemCommands.duplicate(file, clearHidden: false)
        XCTAssertTrue(HiddenFiles.isHidden(copy))
    }

    // MARK: Make Alias

    func testAliasIsABookmarkFileThatFindsTheOriginal() throws {
        let file = try makeFile("a.txt")
        let alias = try FileItemCommands.makeAlias(of: file, in: root, clearHidden: false)
        XCTAssertEqual(alias.lastPathComponent, "a.txt alias")
        let data = try URL.bookmarkData(withContentsOf: alias)
        var stale = false
        let resolved = try URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
        XCTAssertEqual(resolved.resolvingSymlinksInPath().path, file.resolvingSymlinksInPath().path)
        XCTAssertEqual(try FileItemCommands.makeAlias(of: file, in: root, clearHidden: false).lastPathComponent, "a.txt alias 2")
    }

    func testAliasOfAHiddenFileIsVisible() throws {
        let file = try makeFile("a.txt")
        try setHidden(file, true)
        let alias = try FileItemCommands.makeAlias(of: file, in: root, clearHidden: true)
        XCTAssertFalse(HiddenFiles.isHidden(alias))
    }

    func testAliasOfAMissingFileFailsAndLeavesNothing() {
        XCTAssertThrowsError(try FileItemCommands.makeAlias(of: root.appendingPathComponent("gone.txt"), in: root, clearHidden: false))
        XCTAssertTrue(names().isEmpty)
    }

    // MARK: Through the coordinator

    private struct Setup {
        let coordinator: FenceCoordinator
        let store: FenceStore
        let ledger: HiddenFiles
        let fenceID: UUID
        let tabID: UUID
        let pasteboard: NSPasteboard
    }

    private func makeSetup() -> Setup {
        let store = FenceStore(fileURL: root.appendingPathComponent("layout.json"))
        let ledger = HiddenFiles(fileURL: root.appendingPathComponent("hidden.json"))
        let coordinator = FenceCoordinator(store: store, desktop: DesktopIconService(hiddenFiles: ledger))
        let fence = Fence(title: "CB TEST", frame: CGRect(x: 0, y: 0, width: 400, height: 300), color: .slate, iconsPerRow: 4)
        store.add(fence)
        coordinator.showProblem = { _, _ in }
        coordinator.canOpenTrash = { _ in true }
        // A stand-in Trash under the test folder, so nothing lands in the real one.
        let trash = root.appendingPathComponent("Trash", isDirectory: true)
        try? FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        coordinator.trashFile = { url in
            let destination = trash.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: destination)
            return destination
        }
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("CBMenuTest-\(UUID().uuidString)"))
        coordinator.pasteboard = pasteboard
        return Setup(coordinator: coordinator, store: store, ledger: ledger, fenceID: fence.id, tabID: fence.tabs[0].id, pasteboard: pasteboard)
    }

    private func addItem(_ setup: Setup, _ url: URL) -> FenceItem {
        let item = FenceItem(path: url.standardizedFileURL.path, originalDesktopPosition: nil, bookmark: ItemBookmark.make(for: url), tabID: setup.tabID)
        setup.store.update(setup.fenceID) { $0.items.append(item) }
        return item
    }

    private func itemCount(_ setup: Setup) -> Int { setup.store.fence(setup.fenceID)?.items.count ?? 0 }

    func testDuplicateThroughTheCoordinatorDoesNotFenceTheCopy() throws {
        let setup = makeSetup()
        let item = addItem(setup, try makeFile("a.txt"))
        let done = expectation(description: "duplicated")
        var copy: URL?
        setup.coordinator.duplicate(item.id) { copy = $0; done.fulfill() }
        wait(for: [done], timeout: 10)
        XCTAssertEqual(copy?.lastPathComponent, "a copy.txt")
        XCTAssertEqual(itemCount(setup), 1, "the copy isn't added to the fence")
        XCTAssertTrue(setup.ledger.paths.isEmpty, "and isn't recorded as hidden")
    }

    func testDuplicateOfALedgeredFileGivesAVisibleCopy() throws {
        let setup = makeSetup()
        let file = try makeFile("a.txt")
        let item = addItem(setup, file)
        // The ledger and the flag, as for a fenced Desktop file.
        setup.ledger.hide([file])
        XCTAssertTrue(HiddenFiles.isHidden(file))
        let done = expectation(description: "duplicated")
        var copy: URL?
        setup.coordinator.duplicate(item.id) { copy = $0; done.fulfill() }
        wait(for: [done], timeout: 10)
        let made = try XCTUnwrap(copy)
        XCTAssertFalse(HiddenFiles.isHidden(made))
        XCTAssertTrue(HiddenFiles.isHidden(file))
        XCTAssertEqual(setup.ledger.paths, [file.standardizedFileURL.path], "the ledger still holds only the original")
    }

    func testDuplicateOfAMissingFileShowsAProblem() throws {
        let setup = makeSetup()
        let file = try makeFile("a.txt")
        let item = addItem(setup, file)
        try FileManager.default.removeItem(at: file)
        var shown: [String] = []
        setup.coordinator.showProblem = { title, _ in shown.append(title) }
        let done = expectation(description: "finished")
        setup.coordinator.duplicate(item.id) { _ in done.fulfill() }
        wait(for: [done], timeout: 10)
        XCTAssertEqual(shown.count, 1)
        XCTAssertEqual(itemCount(setup), 1)
    }

    func testMakeAliasThroughTheCoordinatorLeavesTheFenceAlone() throws {
        let setup = makeSetup()
        let item = addItem(setup, try makeFile("a.txt"))
        let alias = setup.coordinator.makeAlias(item.id)
        XCTAssertEqual(alias?.lastPathComponent, "a.txt alias")
        XCTAssertEqual(itemCount(setup), 1)
    }

    func testCopyPutsTheFileOnTheGivenPasteboardOnly() throws {
        let setup = makeSetup()
        let file = try makeFile("a.txt")
        let item = addItem(setup, file)
        setup.coordinator.copyFile(item)
        let urls = setup.pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        XCTAssertEqual(urls?.map { $0.resolvingSymlinksInPath().path }, [file.resolvingSymlinksInPath().path])
        setup.pasteboard.releaseGlobally()
    }

    func testCopyPathPutsThePathAsText() throws {
        let setup = makeSetup()
        let file = try makeFile("a.txt")
        let item = addItem(setup, file)
        setup.coordinator.copyPath(item)
        XCTAssertEqual(setup.pasteboard.string(forType: .string), file.standardizedFileURL.path)
        setup.pasteboard.releaseGlobally()
    }

    // MARK: The new-file watcher

    /// A watcher over a folder that holds a fenced, hidden file, like the Desktop.
    private func watchFolderWithFencedFile(_ setup: Setup) throws -> (DesktopWatcher, URL, delivered: () -> [URL]) {
        let file = try makeFile("CBMenuTest-watched.txt")
        _ = addItem(setup, file)
        setup.ledger.hide([file])
        var delivered: [URL] = []
        let watcher = DesktopWatcher(folder: root)
        watcher.isFenced = { path in setup.store.fences.contains { $0.items.contains { $0.path == path } } }
        watcher.onNewFiles = { delivered += $0 }
        watcher.start()
        return (watcher, file, { delivered })
    }

    func testDuplicateOfAFencedHiddenFileIsAVisibleNewFileForTheWatcher() throws {
        let setup = makeSetup()
        let (watcher, file, _) = try watchFolderWithFencedFile(setup)
        defer { watcher.stop() }
        watcher.scanNow()
        XCTAssertEqual(watcher.pendingCount, 0, "the fenced original is known")
        let copy = try FileItemCommands.duplicate(file, clearHidden: true)
        watcher.scanNow()
        XCTAssertEqual(watcher.pendingCount, 1, "the copy is offered like any new file")
        XCTAssertFalse(HiddenFiles.isHidden(copy))
        XCTAssertFalse(setup.ledger.paths.contains(copy.standardizedFileURL.path))
        XCTAssertEqual(itemCount(setup), 1, "and it wasn't fenced")
    }

    func testAliasOfAFencedHiddenFileIsAVisibleNewFileForTheWatcher() throws {
        let setup = makeSetup()
        let (watcher, file, _) = try watchFolderWithFencedFile(setup)
        defer { watcher.stop() }
        let alias = try FileItemCommands.makeAlias(of: file, in: root, clearHidden: true)
        watcher.scanNow()
        XCTAssertEqual(watcher.pendingCount, 1)
        XCTAssertFalse(HiddenFiles.isHidden(alias))
        XCTAssertEqual(itemCount(setup), 1)
    }

    func testACopyRenamedIntoPlaceFromItsTemporaryNameIsStillNew() throws {
        let setup = makeSetup()
        let (watcher, _, _) = try watchFolderWithFencedFile(setup)
        defer { watcher.stop() }
        // The watcher happens to look while the copy still has its temporary name.
        let temporary = try makeFile(".CBCopy-\(UUID().uuidString)")
        watcher.scanNow()
        XCTAssertEqual(watcher.pendingCount, 0)
        try FileManager.default.moveItem(at: temporary, to: root.appendingPathComponent("CBMenuTest-watched copy.txt"))
        watcher.scanNow()
        XCTAssertEqual(watcher.pendingCount, 1)
    }

    func testMoveToTrashTakesTheItemOutOfTheFenceAndClearsTheLedger() throws {
        let setup = makeSetup()
        let name = "CBMenuTest-trash-\(UUID().uuidString).txt"
        let file = try makeFile(name)
        let item = addItem(setup, file)
        setup.ledger.hide([file])
        XCTAssertTrue(setup.coordinator.moveToTrash(item.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("Trash/\(name)").path))
        XCTAssertFalse(HiddenFiles.isHidden(root.appendingPathComponent("Trash/\(name)")), "it isn't hidden in the Trash")
        XCTAssertEqual(itemCount(setup), 0)
        XCTAssertTrue(setup.ledger.paths.isEmpty)
        XCTAssertEqual(setup.coordinator.undoHistory.entries.count, 1, "undo is offered, since the file can be put back")
    }

    func testUndoingMoveToTrashPutsTheFileAndItsItemBack() throws {
        let setup = makeSetup()
        let file = try makeFile("CBMenuTest-undo.txt")
        let item = addItem(setup, file)
        XCTAssertTrue(setup.coordinator.moveToTrash(item.id))
        XCTAssertTrue(setup.coordinator.undoLast())
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(itemCount(setup), 1)
    }

    func testMoveToTrashOffersNoUndoWhenTheTrashIsClosed() throws {
        let setup = makeSetup()
        setup.coordinator.canOpenTrash = { _ in false }
        let name = "CBMenuTest-trash-\(UUID().uuidString).txt"
        let item = addItem(setup, try makeFile(name))
        XCTAssertTrue(setup.coordinator.moveToTrash(item.id))
        XCTAssertEqual(itemCount(setup), 0)
        XCTAssertTrue(setup.coordinator.undoHistory.entries.isEmpty)
    }

    func testMoveToTrashOfAMissingFileChangesNothing() throws {
        let setup = makeSetup()
        let file = try makeFile("a.txt")
        let item = addItem(setup, file)
        try FileManager.default.removeItem(at: file)
        XCTAssertFalse(setup.coordinator.moveToTrash(item.id))
        XCTAssertEqual(itemCount(setup), 1)
    }
}
