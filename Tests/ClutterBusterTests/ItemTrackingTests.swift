import XCTest
@testable import ClutterBuster

/// Fence items following renamed and moved files, with throwaway files under the temporary
/// folder. Nothing here touches the real layout, ledger or Desktop.
@MainActor
final class ItemTrackingTests: XCTestCase {
    private var root: URL!
    private var savedSettleTime: TimeInterval!

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        root = base.appendingPathComponent("CBRenameTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        savedSettleTime = ItemTracker.settleTime
    }

    override func tearDown() {
        ItemTracker.settleTime = savedSettleTime
        try? FileManager.default.removeItem(at: root)
    }

    @discardableResult
    private func makeFile(_ name: String, in folder: URL? = nil, text: String = "hello") throws -> URL {
        let url = (folder ?? root).appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func makeFolder(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func path(_ url: URL) -> String { url.standardizedFileURL.path }

    private struct Setup {
        let coordinator: FenceCoordinator
        let store: FenceStore
        let ledger: HiddenFiles
        let fenceID: UUID
        let tabID: UUID
    }

    /// A coordinator on a layout and ledger of its own, with one fence.
    private func makeSetup() -> Setup {
        let store = FenceStore(fileURL: root.appendingPathComponent("layout.json"))
        let ledger = HiddenFiles(fileURL: root.appendingPathComponent("hidden.json"))
        let coordinator = FenceCoordinator(store: store, desktop: DesktopIconService(hiddenFiles: ledger))
        let fence = Fence(title: "CB TEST", frame: CGRect(x: 0, y: 0, width: 400, height: 300), color: .slate, iconsPerRow: 4)
        store.add(fence)
        coordinator.showProblem = { _, _ in }
        coordinator.canOpenTrash = { _ in true }
        return Setup(coordinator: coordinator, store: store, ledger: ledger, fenceID: fence.id, tabID: fence.tabs[0].id)
    }

    private func addItem(_ setup: Setup, _ url: URL, position: CGPoint? = CGPoint(x: 10, y: 20)) -> FenceItem {
        let item = FenceItem(path: path(url), originalDesktopPosition: position, bookmark: ItemBookmark.make(for: url), tabID: setup.tabID)
        setup.store.update(setup.fenceID) { $0.items.append(item) }
        return item
    }

    private func current(_ setup: Setup, _ item: FenceItem) -> FenceItem? {
        setup.store.fence(setup.fenceID)?.items.first { $0.id == item.id }
    }

    // MARK: Bookmarks in the model

    func testItemJSONFromBeforeBookmarksDecodesWithoutOne() throws {
        let json = #"{"id":"6F1A7D0E-1111-4222-8333-444455556666","kind":"file","path":"/tmp/a.txt","addedAt":0}"#
        let item = try JSONDecoder().decode(FenceItem.self, from: Data(json.utf8))
        XCTAssertNil(item.bookmark)
        XCTAssertEqual(item.path, "/tmp/a.txt")
        XCTAssertEqual(item.kind, .file)
    }

    func testBookmarkIsEncodedOnlyWhenSet() throws {
        var item = FenceItem(path: "/tmp/a.txt")
        let plain = try String(decoding: JSONEncoder().encode(item), as: UTF8.self)
        XCTAssertFalse(plain.contains("bookmark"))
        item.bookmark = Data([1, 2, 3])
        let data = try JSONEncoder().encode(item)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("bookmark"))
        XCTAssertEqual(try JSONDecoder().decode(FenceItem.self, from: data).bookmark, Data([1, 2, 3]))
    }

    func testBookmarkIsMadeForAnExistingFileOnly() throws {
        let file = try makeFile("CBRenameTest-a.txt")
        XCTAssertNotNil(ItemBookmark.make(for: file))
        XCTAssertNil(ItemBookmark.make(for: root.appendingPathComponent("CBRenameTest-missing.txt")))
    }

    func testAddedFilesGetABookmarkAndBackfillFillsOldItems() throws {
        let setup = makeSetup()
        let added = try makeFile("CBRenameTest-added.txt")
        setup.coordinator.addItems([added], to: setup.fenceID)
        XCTAssertNotNil(setup.store.fence(setup.fenceID)?.items.first?.bookmark)

        // An item from an older layout has no bookmark; one whose file is gone can't get one.
        let old = try makeFile("CBRenameTest-old.txt")
        let gone = root.appendingPathComponent("CBRenameTest-gone.txt")
        setup.store.update(setup.fenceID) {
            $0.items.append(FenceItem(path: self.path(old), tabID: setup.tabID))
            $0.items.append(FenceItem(path: self.path(gone), tabID: setup.tabID))
        }
        setup.coordinator.backfillBookmarks()
        let items = setup.store.fence(setup.fenceID)!.items
        XCTAssertNotNil(items.first { $0.path == path(old) }?.bookmark)
        XCTAssertNil(items.first { $0.path == path(gone) }?.bookmark)
    }

    // MARK: Resolving

    func testBookmarkFollowsARename() throws {
        let file = try makeFile("CBRenameTest-before.txt")
        let bookmark = try XCTUnwrap(ItemBookmark.make(for: file))
        let renamed = root.appendingPathComponent("CBRenameTest-after.txt")
        try FileManager.default.moveItem(at: file, to: renamed)
        let result = ItemBookmark.follow(bookmark, from: path(file))
        XCTAssertEqual(result.outcome, .renamed(renamed.standardizedFileURL))
    }

    func testBookmarkFollowsAMoveToAnotherFolder() throws {
        let file = try makeFile("CBRenameTest-move.txt")
        let bookmark = try XCTUnwrap(ItemBookmark.make(for: file))
        let folder = try makeFolder("elsewhere")
        let moved = folder.appendingPathComponent("CBRenameTest-move.txt")
        try FileManager.default.moveItem(at: file, to: moved)
        XCTAssertEqual(ItemBookmark.follow(bookmark, from: path(file)).outcome, .moved(moved.standardizedFileURL))
    }

    func testBookmarkFollowsAFolderRename() throws {
        let folder = try makeFolder("CBRenameTest-folder")
        let bookmark = try XCTUnwrap(ItemBookmark.make(for: folder))
        let renamed = root.appendingPathComponent("CBRenameTest-folder renamed", isDirectory: true)
        try FileManager.default.moveItem(at: folder, to: renamed)
        XCTAssertEqual(ItemBookmark.follow(bookmark, from: path(folder)).outcome, .renamed(renamed.standardizedFileURL))
    }

    func testGoneFileIsUnresolvable() throws {
        let file = try makeFile("CBRenameTest-gone.txt")
        let bookmark = try XCTUnwrap(ItemBookmark.make(for: file))
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(ItemBookmark.follow(bookmark, from: path(file)).outcome, .unresolvable)
    }

    func testTrashPaths() {
        let home = URL(fileURLWithPath: "/Users/someone")
        XCTAssertTrue(ItemBookmark.isInTrash(URL(fileURLWithPath: "/Users/someone/.Trash/a.txt"), home: home))
        XCTAssertTrue(ItemBookmark.isInTrash(URL(fileURLWithPath: "/Volumes/Backup/.Trashes/501/a.txt"), home: home))
        XCTAssertFalse(ItemBookmark.isInTrash(URL(fileURLWithPath: "/Users/someone/Desktop/a.txt"), home: home))
        XCTAssertFalse(ItemBookmark.isInTrash(URL(fileURLWithPath: "/Users/someone/.TrashBackup/a.txt"), home: home))
        XCTAssertEqual(
            ItemBookmark.classify(oldPath: "/Users/someone/Desktop/a.txt", resolved: URL(fileURLWithPath: "/Users/someone/Desktop/b.txt")),
            .renamed(URL(fileURLWithPath: "/Users/someone/Desktop/b.txt"))
        )
        XCTAssertEqual(
            ItemBookmark.classify(oldPath: "/Users/someone/Desktop/a.txt", resolved: URL(fileURLWithPath: "/Users/someone/Documents/a.txt")),
            .moved(URL(fileURLWithPath: "/Users/someone/Documents/a.txt"))
        )
    }

    func testBookmarkResolvesToTheTrash() throws {
        let file = try makeFile("CBRenameTest-trash-\(UUID().uuidString).txt")
        let bookmark = try XCTUnwrap(ItemBookmark.make(for: file))
        var trashed: NSURL?
        do {
            try FileManager.default.trashItem(at: file, resultingItemURL: &trashed)
        } catch {
            throw XCTSkip("couldn't move a test file to the Trash: \(error)")
        }
        defer { trashed.map { try? FileManager.default.removeItem(at: $0 as URL) } }
        guard case .trashed(let url) = ItemBookmark.follow(bookmark, from: path(file)).outcome else {
            return XCTFail("a file in the Trash should resolve as trashed")
        }
        XCTAssertEqual(url.resolvingSymlinksInPath().path, (trashed! as URL).resolvingSymlinksInPath().path)
    }

    // MARK: The ledger

    func testLedgerEntryMovesWithARenameAndTheFlagTravels() throws {
        let ledger = HiddenFiles(fileURL: root.appendingPathComponent("hidden.json"))
        let file = try makeFile("CBRenameTest-hidden.txt")
        XCTAssertEqual(ledger.hide([file]), [path(file)])
        XCTAssertTrue(HiddenFiles.isHidden(file))

        let renamed = root.appendingPathComponent("CBRenameTest-hidden renamed.txt")
        try FileManager.default.moveItem(at: file, to: renamed)
        XCTAssertTrue(ledger.rename(from: path(file), to: path(renamed)))
        XCTAssertEqual(ledger.paths, [path(renamed)])
        XCTAssertTrue(HiddenFiles.isHidden(renamed), "the flag is on the file, so it travels")
        XCTAssertEqual(HiddenFiles(fileURL: root.appendingPathComponent("hidden.json")).paths, [path(renamed)], "and it's saved")
        XCTAssertFalse(ledger.rename(from: "/tmp/CBRenameTest-not-hidden", to: "/tmp/CBRenameTest-other"))
    }

    func testLedgerReleaseClearsTheFlagWhereTheFileIsNow() throws {
        let ledger = HiddenFiles(fileURL: root.appendingPathComponent("hidden.json"))
        let file = try makeFile("CBRenameTest-leaving.txt")
        ledger.hide([file])
        let folder = try makeFolder("elsewhere")
        let moved = folder.appendingPathComponent(file.lastPathComponent)
        try FileManager.default.moveItem(at: file, to: moved)
        XCTAssertTrue(ledger.release(path(file), nowAt: moved))
        XCTAssertTrue(ledger.paths.isEmpty)
        XCTAssertFalse(HiddenFiles.isHidden(moved))
        // A file that was hidden by the user, not by us, is left alone.
        let theirs = try makeFile("CBRenameTest-theirs.txt")
        var url = theirs
        var values = URLResourceValues()
        values.isHidden = true
        try url.setResourceValues(values)
        XCTAssertFalse(ledger.release(path(theirs), nowAt: theirs))
        XCTAssertTrue(HiddenFiles.isHidden(theirs))
    }

    // MARK: Following

    func testRenamedItemFollowsAndKeepsItsPlaceTabAndPosition() throws {
        let setup = makeSetup()
        let first = try makeFile("CBRenameTest-first.txt")
        let target = try makeFile("CBRenameTest-target.txt")
        let last = try makeFile("CBRenameTest-last.txt")
        _ = addItem(setup, first)
        let item = addItem(setup, target, position: CGPoint(x: 123, y: 456))
        _ = addItem(setup, last)
        setup.ledger.hide([target])

        let renamed = root.appendingPathComponent("CBRenameTest-target renamed.txt")
        try FileManager.default.moveItem(at: target, to: renamed)
        XCTAssertFalse(setup.coordinator.followMissingItems(reason: "test", immediate: true))

        let items = setup.store.fence(setup.fenceID)!.items
        XCTAssertEqual(items.count, 3)
        XCTAssertEqual(items[1].id, item.id, "it keeps its place")
        XCTAssertEqual(items[1].path, path(renamed))
        XCTAssertEqual(items[1].tabID, setup.tabID)
        XCTAssertEqual(items[1].originalDesktopPosition, CGPoint(x: 123, y: 456))
        XCTAssertEqual(items[1].displayName, "CBRenameTest-target renamed.txt")
        XCTAssertEqual(setup.ledger.paths, [path(renamed)])
        XCTAssertTrue(HiddenFiles.isHidden(renamed))
        let resolved = try XCTUnwrap(items[1].bookmark.flatMap(ItemBookmark.resolve))
        XCTAssertEqual(resolved.url.path, path(renamed), "the bookmark was made again for the new name")
    }

    func testMovedItemFollowsAsAPlainReference() throws {
        let setup = makeSetup()
        let file = try makeFile("CBRenameTest-moving.txt")
        let item = addItem(setup, file)
        setup.ledger.hide([file])
        let folder = try makeFolder("elsewhere")
        let moved = folder.appendingPathComponent(file.lastPathComponent)
        try FileManager.default.moveItem(at: file, to: moved)

        setup.coordinator.followMissingItems(reason: "test", immediate: true)
        let updated = try XCTUnwrap(current(setup, item))
        XCTAssertEqual(updated.path, path(moved))
        XCTAssertNil(updated.originalDesktopPosition, "it isn't on the Desktop any more")
        XCTAssertTrue(setup.ledger.paths.isEmpty)
        XCTAssertFalse(HiddenFiles.isHidden(moved), "it's no longer on the Desktop, so it isn't hidden")
    }

    func testTrashedItemLeavesTheFenceAndUndoPutsTheFileBack() throws {
        let setup = makeSetup()
        let before = try makeFile("CBRenameTest-before.txt")
        let file = try makeFile("CBRenameTest-trashed-\(UUID().uuidString).txt")
        _ = addItem(setup, before)
        let item = addItem(setup, file)
        setup.ledger.hide([file])
        var trashed: NSURL?
        do {
            try FileManager.default.trashItem(at: file, resultingItemURL: &trashed)
        } catch {
            throw XCTSkip("couldn't move a test file to the Trash: \(error)")
        }
        defer {
            if let trashed, FileManager.default.fileExists(atPath: (trashed as URL).path) { try? FileManager.default.removeItem(at: trashed as URL) }
        }

        setup.coordinator.followMissingItems(reason: "test", immediate: true)
        XCTAssertNil(current(setup, item), "a trashed file leaves the fence")
        XCTAssertTrue(setup.ledger.paths.isEmpty)
        XCTAssertFalse(HiddenFiles.isHidden(trashed! as URL), "its hidden flag is cleared")
        XCTAssertEqual(setup.coordinator.undoHistory.entries.count, 1)
        XCTAssertTrue(setup.coordinator.undoHistory.menuTitle.contains("Trash"))

        XCTAssertTrue(setup.coordinator.undoLast())
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "undo takes it out of the Trash")
        let items = setup.store.fence(setup.fenceID)!.items
        XCTAssertEqual(items.map(\.path), [path(before), path(file)], "and the item is back in its place")
        XCTAssertNotNil(items[1].bookmark)
    }

    func testNoUndoIsOfferedWhenTheTrashIsClosedToTheApp() throws {
        let setup = makeSetup()
        setup.coordinator.canOpenTrash = { _ in false }
        let file = try makeFile("CBRenameTest-closed-\(UUID().uuidString).txt")
        let item = addItem(setup, file)
        var trashed: NSURL?
        do {
            try FileManager.default.trashItem(at: file, resultingItemURL: &trashed)
        } catch {
            throw XCTSkip("couldn't move a test file to the Trash: \(error)")
        }
        defer {
            if let trashed, FileManager.default.fileExists(atPath: (trashed as URL).path) { try? FileManager.default.removeItem(at: trashed as URL) }
        }
        setup.coordinator.followMissingItems(reason: "test", immediate: true)
        XCTAssertNil(current(setup, item), "a trashed file still leaves the fence")
        XCTAssertTrue(setup.coordinator.undoHistory.entries.isEmpty, "but an undo that can only fail isn't offered")
    }

    func testUndoOfATrashedItemFailsGracefullyWhenSomethingIsInTheWay() throws {
        let setup = makeSetup()
        let file = try makeFile("CBRenameTest-blocked-\(UUID().uuidString).txt")
        _ = addItem(setup, file)
        var trashed: NSURL?
        do {
            try FileManager.default.trashItem(at: file, resultingItemURL: &trashed)
        } catch {
            throw XCTSkip("couldn't move a test file to the Trash: \(error)")
        }
        defer {
            if let trashed, FileManager.default.fileExists(atPath: (trashed as URL).path) { try? FileManager.default.removeItem(at: trashed as URL) }
        }
        setup.coordinator.followMissingItems(reason: "test", immediate: true)
        try makeFile(file.lastPathComponent, text: "a different file")
        var problems: [String] = []
        setup.coordinator.showProblem = { message, _ in problems.append(message) }
        XCTAssertTrue(setup.coordinator.undoLast())
        XCTAssertEqual(problems.count, 1)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "a different file", "nothing was overwritten")
        XCTAssertTrue(setup.store.fence(setup.fenceID)!.items.isEmpty)
    }

    func testUnresolvableItemStaysInTheFence() throws {
        let setup = makeSetup()
        let file = try makeFile("CBRenameTest-vanishing.txt")
        let item = addItem(setup, file)
        try FileManager.default.removeItem(at: file)
        setup.coordinator.followMissingItems(reason: "test", immediate: true)
        XCTAssertEqual(current(setup, item)?.path, path(file), "it stays, as with an unmounted drive")
        XCTAssertTrue(setup.coordinator.undoHistory.entries.isEmpty)
    }

    func testItemWithoutABookmarkIsLeftAlone() throws {
        let setup = makeSetup()
        let file = try makeFile("CBRenameTest-plain.txt")
        let item = FenceItem(path: path(file), tabID: setup.tabID)
        setup.store.update(setup.fenceID) { $0.items.append(item) }
        try FileManager.default.moveItem(at: file, to: root.appendingPathComponent("CBRenameTest-plain 2.txt"))
        setup.coordinator.followMissingItems(reason: "test", immediate: true)
        XCTAssertEqual(current(setup, item)?.path, path(file))
    }

    func testItemWhoseFileIsStillThereIsNeverChanged() throws {
        let setup = makeSetup()
        let file = try makeFile("CBRenameTest-present.txt")
        let item = addItem(setup, file)
        setup.coordinator.followMissingItems(reason: "test", immediate: true)
        XCTAssertEqual(current(setup, item)?.path, path(file))
        XCTAssertEqual(current(setup, item)?.bookmark, item.bookmark)
    }

    func testAMissingFileHasToSettleBeforeItsItemFollows() throws {
        ItemTracker.settleTime = 0.05
        let setup = makeSetup()
        let file = try makeFile("CBRenameTest-safe-save.txt")
        let item = addItem(setup, file)
        let backup = root.appendingPathComponent("CBRenameTest-safe-save.txt~")
        try FileManager.default.moveItem(at: file, to: backup)

        XCTAssertTrue(setup.coordinator.followMissingItems(reason: "test", immediate: false), "just went missing")
        XCTAssertEqual(current(setup, item)?.path, path(file))
        // The app writes the new file under the old name before the wait is over.
        try "new".write(to: file, atomically: true, encoding: .utf8)
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertFalse(setup.coordinator.followMissingItems(reason: "test", immediate: false))
        XCTAssertEqual(current(setup, item)?.path, path(file), "it was never followed to the backup")

        // A file that stays missing is followed once it has settled. The new file at the old path
        // isn't the one the bookmark knew, so the bookmark was made again for it.
        let renamed = root.appendingPathComponent("CBRenameTest-safe-save renamed.txt")
        try FileManager.default.moveItem(at: file, to: renamed)
        XCTAssertTrue(setup.coordinator.followMissingItems(reason: "test", immediate: false))
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertFalse(setup.coordinator.followMissingItems(reason: "test", immediate: false))
        XCTAssertEqual(current(setup, item)?.path, path(renamed))
    }

    func testTrackedFoldersAreTheDesktopAndTheParentsOfBookmarkedFiles() throws {
        let setup = makeSetup()
        _ = addItem(setup, try makeFile("CBRenameTest-tracked.txt"))
        XCTAssertEqual(
            setup.coordinator.trackedFolders(),
            [DesktopIconService.desktopURL.standardizedFileURL.path, path(root)]
        )
    }

    // MARK: The new-file watcher

    func testFollowedMoveOntoTheWatchedFolderIsNotNew() throws {
        ItemTracker.settleTime = 0.05
        let watched = try makeFolder("watched")
        let elsewhere = try makeFolder("elsewhere")
        let setup = makeSetup()
        let file = try makeFile("CBRenameTest-arrives.txt", in: elsewhere)
        let item = addItem(setup, file)

        var delivered: [URL] = []
        let watcher = DesktopWatcher(folder: watched)
        watcher.isFenced = { path in setup.store.fences.contains { $0.items.contains { $0.path == path } } }
        watcher.beforeNewItems = { setup.coordinator.followMissingItems(reason: "test", immediate: false) }
        watcher.onNewFiles = { delivered += $0 }
        watcher.start()
        defer { watcher.stop() }

        let arrived = watched.appendingPathComponent(file.lastPathComponent)
        try FileManager.default.moveItem(at: file, to: arrived)
        watcher.scanNow()
        XCTAssertEqual(watcher.pendingCount, 0, "held back while the missing file settles")
        Thread.sleep(forTimeInterval: 0.1)
        watcher.scanNow()
        XCTAssertEqual(current(setup, item)?.path, path(arrived), "the item followed before the watcher judged the file")
        XCTAssertEqual(watcher.pendingCount, 0, "so the file never looked new")
        XCTAssertTrue(delivered.isEmpty)
    }

    func testAFileThatIsNotFencedIsStillNewWhenItArrives() throws {
        let watched = try makeFolder("watched")
        let watcher = DesktopWatcher(folder: watched)
        watcher.isFenced = { _ in false }
        watcher.beforeNewItems = { false }
        watcher.start()
        defer { watcher.stop() }
        try makeFile("CBRenameTest-new.txt", in: watched)
        watcher.scanNow()
        XCTAssertEqual(watcher.pendingCount, 1)
    }

    func testRenamedFenceFileInTheWatchedFolderIsNotNew() throws {
        let watched = try makeFolder("watched")
        let setup = makeSetup()
        let file = try makeFile("CBRenameTest-in-place.txt", in: watched)
        let item = addItem(setup, file)
        setup.ledger.hide([file])

        let watcher = DesktopWatcher(folder: watched)
        watcher.isFenced = { path in setup.store.fences.contains { $0.items.contains { $0.path == path } } }
        watcher.beforeNewItems = { setup.coordinator.followMissingItems(reason: "test", immediate: true) }
        watcher.start()
        defer { watcher.stop() }

        let renamed = watched.appendingPathComponent("CBRenameTest-in-place renamed.txt")
        try FileManager.default.moveItem(at: file, to: renamed)
        watcher.scanNow()
        XCTAssertEqual(watcher.pendingCount, 0)
        XCTAssertEqual(current(setup, item)?.path, path(renamed))
    }
}
