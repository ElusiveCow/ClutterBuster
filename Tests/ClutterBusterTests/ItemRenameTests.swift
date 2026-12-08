import XCTest
@testable import ClutterBuster

/// The rules for renaming an item in a fence, and `FenceCoordinator.rename` with throwaway files
/// under the temporary folder.
final class ItemRenameRulesTests: XCTestCase {
    func testValidation() {
        XCTAssertNil(ItemRename.validate("Report.pdf"))
        XCTAssertNil(ItemRename.validate(".hidden"))
        XCTAssertNil(ItemRename.validate("na\u{ef}ve caf\u{e9} \u{1F600}"))
        XCTAssertEqual(ItemRename.validate(""), .empty)
        XCTAssertEqual(ItemRename.validate("."), .empty)
        XCTAssertEqual(ItemRename.validate(".."), .empty)
        XCTAssertEqual(ItemRename.validate("a/b"), .forbiddenCharacter("/"))
        XCTAssertEqual(ItemRename.validate("a:b"), .forbiddenCharacter(":"))
        XCTAssertEqual(ItemRename.validate(String(repeating: "a", count: 255)), nil)
        XCTAssertEqual(ItemRename.validate(String(repeating: "a", count: 256)), .tooLong)
        XCTAssertEqual(ItemRename.validate(String(repeating: "\u{e9}", count: 128)), .tooLong, "bytes count, not letters")
        XCTAssertTrue(ItemRename.Problem.forbiddenCharacter(":").message.contains(":"))
    }

    func testTypedNamesAreTrimmed() {
        XCTAssertEqual(ItemRename.cleaned("  Report.pdf \n"), "Report.pdf")
        XCTAssertEqual(ItemRename.validate(ItemRename.cleaned("   ")), .empty)
    }

    func testCaseOnlyChanges() {
        XCTAssertTrue(ItemRename.isCaseOnlyChange(from: "report.txt", to: "Report.txt"))
        XCTAssertTrue(ItemRename.isCaseOnlyChange(from: "Report.TXT", to: "report.txt"))
        XCTAssertFalse(ItemRename.isCaseOnlyChange(from: "report.txt", to: "report.txt"))
        XCTAssertFalse(ItemRename.isCaseOnlyChange(from: "report.txt", to: "reports.txt"))
    }

    func testSelectionStopsBeforeTheExtension() {
        XCTAssertEqual(ItemRename.selectionRange(in: "report.pdf", isFolder: false), NSRange(location: 0, length: 6))
        XCTAssertEqual(ItemRename.selectionRange(in: "report.final.pdf", isFolder: false), NSRange(location: 0, length: 12))
        XCTAssertEqual(ItemRename.selectionRange(in: "archive.tar.gz", isFolder: false), NSRange(location: 0, length: 11))
        XCTAssertEqual(ItemRename.selectionRange(in: "Notes", isFolder: false), NSRange(location: 0, length: 5))
        XCTAssertEqual(ItemRename.selectionRange(in: ".gitignore", isFolder: false), NSRange(location: 0, length: 10))
        XCTAssertEqual(ItemRename.selectionRange(in: "file.", isFolder: false), NSRange(location: 0, length: 5))
        XCTAssertEqual(ItemRename.selectionRange(in: "Project v1.2", isFolder: true), NSRange(location: 0, length: 12), "a folder is selected whole")
        XCTAssertEqual(ItemRename.selectionRange(in: "\u{1F600}.png", isFolder: false), NSRange(location: 0, length: 2), "in UTF-16 units")
    }

    func testExtensionChanges() {
        let change = ItemRename.extensionChange(from: "report.txt", to: "report.md", isFolder: false)
        XCTAssertEqual(change, ItemRename.ExtensionChange(from: "txt", to: "md"))
        XCTAssertEqual(change?.useTitle, "Use .md")
        XCTAssertEqual(change?.keepTitle, "Keep .txt")
        XCTAssertTrue(change?.messageText.contains(".txt") == true && change?.messageText.contains(".md") == true)

        let removal = ItemRename.extensionChange(from: "report.txt", to: "report", isFolder: false)
        XCTAssertEqual(removal?.isRemoval, true)
        XCTAssertEqual(removal?.useTitle, "Remove")

        XCTAssertNil(ItemRename.extensionChange(from: "report.txt", to: "summary.txt", isFolder: false), "same extension")
        XCTAssertNil(ItemRename.extensionChange(from: "report.txt", to: "Report.TXT", isFolder: false), "letter case doesn't count")
        XCTAssertNil(ItemRename.extensionChange(from: "report", to: "report.txt", isFolder: false), "adding one isn't asked about")
        XCTAssertNil(ItemRename.extensionChange(from: "Notes v1.2", to: "Notes v1.3", isFolder: true), "folders rename freely")
        XCTAssertNil(ItemRename.extensionChange(from: ".gitignore", to: ".ignore", isFolder: false))
    }

    func testKeepingTheOldExtension() {
        let change = ItemRename.ExtensionChange(from: "txt", to: "md")
        XCTAssertEqual(ItemRename.name("summary.md", keeping: change), "summary.txt")
        XCTAssertEqual(ItemRename.name("summary.MD", keeping: change), "summary.txt")
        let removal = ItemRename.ExtensionChange(from: "txt", to: "")
        XCTAssertEqual(ItemRename.name("summary", keeping: removal), "summary.txt")
        XCTAssertEqual(ItemRename.name("summary.", keeping: removal), "summary.txt")
    }
}

@MainActor
final class ItemRenameTests: XCTestCase {
    private var root: URL!
    private var locked: [URL] = []

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        root = base.appendingPathComponent("CBRenameTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        for url in locked {
            var url = url
            var values = URLResourceValues()
            values.isUserImmutable = false
            try? url.setResourceValues(values)
        }
        try? FileManager.default.removeItem(at: root)
    }

    private struct Setup {
        let coordinator: FenceCoordinator
        let store: FenceStore
        let ledger: HiddenFiles
        let fenceID: UUID
        let tabID: UUID
        let problems: Problems
    }

    final class Problems {
        var shown: [(message: String, detail: String)] = []
        var extensionQuestions: [ItemRename.ExtensionChange] = []
        var answer: FenceCoordinator.ExtensionChoice = .use
    }

    private func makeSetup() -> Setup {
        let store = FenceStore(fileURL: root.appendingPathComponent("layout.json"))
        let ledger = HiddenFiles(fileURL: root.appendingPathComponent("hidden.json"))
        let coordinator = FenceCoordinator(store: store, desktop: DesktopIconService(hiddenFiles: ledger))
        let fence = Fence(title: "CB TEST Rename", frame: CGRect(x: 0, y: 0, width: 400, height: 300), color: .slate, iconsPerRow: 4)
        store.add(fence)
        let problems = Problems()
        coordinator.showProblem = { problems.shown.append(($0, $1)) }
        coordinator.askExtensionChange = { change in
            problems.extensionQuestions.append(change)
            return problems.answer
        }
        return Setup(coordinator: coordinator, store: store, ledger: ledger, fenceID: fence.id, tabID: fence.tabs[0].id, problems: problems)
    }

    @discardableResult
    private func makeFile(_ name: String, in folder: URL? = nil, text: String = "hello") throws -> URL {
        let url = (folder ?? root).appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func path(_ url: URL) -> String { url.standardizedFileURL.path }

    private func addItem(_ setup: Setup, _ url: URL, position: CGPoint? = CGPoint(x: 10, y: 20)) -> FenceItem {
        let item = FenceItem(path: path(url), originalDesktopPosition: position, bookmark: ItemBookmark.make(for: url), tabID: setup.tabID)
        setup.store.update(setup.fenceID) { $0.items.append(item) }
        return item
    }

    private func current(_ setup: Setup, _ item: FenceItem) -> FenceItem? {
        setup.store.fence(setup.fenceID)?.items.first { $0.id == item.id }
    }

    private func names() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: root.path).filter { !["layout.json", "hidden.json"].contains($0) }.sorted()
    }

    // MARK: Renaming files

    func testRenameChangesTheFileAndEverythingThatKnowsItsPath() throws {
        let setup = makeSetup()
        let first = try makeFile("CBRenameTest-first.txt")
        let target = try makeFile("CBRenameTest-target.txt", text: "target")
        let last = try makeFile("CBRenameTest-last.txt")
        _ = addItem(setup, first)
        let item = addItem(setup, target, position: CGPoint(x: 123, y: 456))
        _ = addItem(setup, last)
        setup.ledger.hide([target])
        setup.coordinator.selectedItemID = item.id
        var placed: [String] = []
        let observer = NotificationCenter.default.addObserver(forName: .clutterBusterDidPlaceFiles, object: nil, queue: nil) { note in
            placed += note.userInfo?[HiddenFiles.pathsKey] as? [String] ?? []
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let outcome = setup.coordinator.rename(item.id, in: setup.fenceID, to: "  CBRenameTest-renamed.txt ")
        XCTAssertEqual(outcome, .renamed)
        let renamed = root.appendingPathComponent("CBRenameTest-renamed.txt")
        XCTAssertEqual(try names(), ["CBRenameTest-first.txt", "CBRenameTest-last.txt", "CBRenameTest-renamed.txt"])
        XCTAssertEqual(try String(contentsOf: renamed, encoding: .utf8), "target")

        let items = setup.store.fence(setup.fenceID)!.items
        XCTAssertEqual(items.map(\.id).count, 3)
        XCTAssertEqual(items[1].id, item.id, "it keeps its place")
        XCTAssertEqual(items[1].path, path(renamed))
        XCTAssertEqual(items[1].tabID, setup.tabID)
        XCTAssertEqual(items[1].originalDesktopPosition, CGPoint(x: 123, y: 456), "and its saved Desktop position")
        XCTAssertEqual(items[1].displayName, "CBRenameTest-renamed.txt")
        XCTAssertEqual(try items[1].bookmark.flatMap(ItemBookmark.resolve).map(\.url.path), path(renamed), "and a bookmark for the new name")
        XCTAssertEqual(setup.ledger.paths, [path(renamed)], "the ledger entry moved")
        XCTAssertTrue(HiddenFiles.isHidden(renamed), "and the file stays hidden")
        XCTAssertEqual(setup.coordinator.selectedItemID, item.id)
        XCTAssertEqual(placed, [path(renamed)], "the new-file watcher was told it's ours")
        XCTAssertEqual(setup.coordinator.undoHistory.menuTitle, "Undo Rename \u{201C}CBRenameTest-target.txt\u{201D} to \u{201C}CBRenameTest-renamed.txt\u{201D}")
        XCTAssertTrue(setup.problems.shown.isEmpty)

        // The tracker has nothing to do afterwards: the item already points at the file.
        setup.coordinator.followMissingItems(reason: "test", immediate: true)
        XCTAssertEqual(setup.store.fence(setup.fenceID)!.items.map(\.path), items.map(\.path))
        XCTAssertEqual(setup.ledger.paths, [path(renamed)])
    }

    func testRenamingFollowsLabelsSortingAndSearch() throws {
        let setup = makeSetup()
        let b = addItem(setup, try makeFile("CBRenameTest-b.txt"))
        _ = addItem(setup, try makeFile("CBRenameTest-c.txt"))
        setup.coordinator.rename(b.id, in: setup.fenceID, to: "CBRenameTest-z.txt")
        let fence = setup.store.fence(setup.fenceID)!
        var sort = TabSort()
        sort.key = .name
        let sorted = sort.apply(to: fence.items)
        XCTAssertEqual(sorted.map(\.displayName), ["CBRenameTest-c.txt", "CBRenameTest-z.txt"])
        XCTAssertTrue(fence.items[0].matches("-z"))
        XCTAssertFalse(fence.items[0].matches("-b."))
    }

    func testRenamingAFolderKeepsItsFencedContents() throws {
        let setup = makeSetup()
        let folder = root.appendingPathComponent("CBRenameTest-folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let inside = try makeFile("inner.txt", in: folder)
        let folderItem = addItem(setup, folder)
        let innerItem = addItem(setup, inside)
        XCTAssertEqual(setup.coordinator.rename(folderItem.id, in: setup.fenceID, to: "CBRenameTest-folder 2"), .renamed)
        XCTAssertEqual(current(setup, innerItem)?.path, path(root.appendingPathComponent("CBRenameTest-folder 2/inner.txt")))
        XCTAssertTrue(setup.problems.shown.isEmpty, "a folder isn't asked about its \".2\"")
        XCTAssertTrue(setup.problems.extensionQuestions.isEmpty)
    }

    func testSameNameIsNoChange() throws {
        let setup = makeSetup()
        let item = addItem(setup, try makeFile("CBRenameTest-same.txt"))
        XCTAssertEqual(setup.coordinator.rename(item.id, in: setup.fenceID, to: " CBRenameTest-same.txt "), .unchanged)
        XCTAssertTrue(setup.coordinator.undoHistory.entries.isEmpty)
        XCTAssertTrue(setup.problems.shown.isEmpty)
    }

    func testRefusesEmptyAndForbiddenNames() throws {
        let setup = makeSetup()
        let file = try makeFile("CBRenameTest-keep.txt")
        let item = addItem(setup, file)
        for bad in ["", "   ", "a/b.txt", "a:b.txt"] {
            guard case .refused = setup.coordinator.rename(item.id, in: setup.fenceID, to: bad) else {
                return XCTFail("\"\(bad)\" should be refused")
            }
        }
        XCTAssertEqual(setup.problems.shown.count, 4)
        XCTAssertEqual(try names(), ["CBRenameTest-keep.txt"])
        XCTAssertEqual(current(setup, item)?.path, path(file))
        XCTAssertTrue(setup.coordinator.undoHistory.entries.isEmpty)
    }

    func testNeverOverwritesAFileWithTheNameYouTyped() throws {
        let setup = makeSetup()
        let mine = try makeFile("CBRenameTest-mine.txt", text: "mine")
        try makeFile("CBRenameTest-taken.txt", text: "theirs")
        let item = addItem(setup, mine)
        guard case .refused(let reason) = setup.coordinator.rename(item.id, in: setup.fenceID, to: "CBRenameTest-taken.txt") else {
            return XCTFail("a name that's taken should be refused")
        }
        XCTAssertTrue(reason.contains("already taken"))
        XCTAssertEqual(setup.problems.shown.count, 1)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("CBRenameTest-taken.txt"), encoding: .utf8), "theirs")
        XCTAssertEqual(try String(contentsOf: mine, encoding: .utf8), "mine")
        XCTAssertEqual(current(setup, item)?.path, path(mine))
    }

    func testInstalledAppsCantBeRenamed() {
        let setup = makeSetup()
        let app = FenceItem(path: "/Applications/CBRenameTest-Fake.app", tabID: setup.tabID)
        setup.store.update(setup.fenceID) { $0.items.append(app) }
        XCTAssertFalse(setup.coordinator.canRename(app))
        guard case .refused = setup.coordinator.rename(app.id, in: setup.fenceID, to: "Other.app") else {
            return XCTFail("an installed app can't be renamed")
        }
        XCTAssertEqual(setup.problems.shown.count, 1)
        XCTAssertEqual(current(setup, app)?.path, app.path)
        // An app that isn't installed, such as one on the Desktop, can.
        XCTAssertTrue(setup.coordinator.canRename(FenceItem(path: "/Users/someone/Desktop/Thing.app")))
    }

    func testNotesAndShortcutsCantBeRenamed() {
        let setup = makeSetup()
        let note = FenceItem.note("hello", tabID: setup.tabID)
        let shortcut = FenceItem.shortcut("Do it", tabID: setup.tabID)
        setup.store.update(setup.fenceID) { $0.items += [note, shortcut] }
        XCTAssertFalse(setup.coordinator.canRename(note))
        XCTAssertFalse(setup.coordinator.canRename(shortcut))
        guard case .refused = setup.coordinator.rename(note.id, in: setup.fenceID, to: "New") else { return XCTFail() }
        XCTAssertEqual(current(setup, note)?.text, "hello")
        XCTAssertEqual(current(setup, shortcut)?.title, "Do it")
    }

    func testAMissingFileCantBeRenamed() throws {
        let setup = makeSetup()
        let file = try makeFile("CBRenameTest-vanished.txt")
        let item = addItem(setup, file)
        try FileManager.default.removeItem(at: file)
        guard case .failed = setup.coordinator.rename(item.id, in: setup.fenceID, to: "CBRenameTest-other.txt") else {
            return XCTFail("a missing file can't be renamed")
        }
        XCTAssertEqual(setup.problems.shown.count, 1)
        XCTAssertEqual(try names(), [])
    }

    // MARK: Extensions

    func testChangingTheExtensionAsksAndUseGoesAhead() throws {
        let setup = makeSetup()
        let item = addItem(setup, try makeFile("CBRenameTest-ext.txt"))
        setup.problems.answer = .use
        XCTAssertEqual(setup.coordinator.rename(item.id, in: setup.fenceID, to: "CBRenameTest-ext.md"), .renamed)
        XCTAssertEqual(setup.problems.extensionQuestions, [ItemRename.ExtensionChange(from: "txt", to: "md")])
        XCTAssertEqual(try names(), ["CBRenameTest-ext.md"])
    }

    func testKeepingTheExtensionRenamesWithTheOldOne() throws {
        let setup = makeSetup()
        let item = addItem(setup, try makeFile("CBRenameTest-keep.txt"))
        setup.problems.answer = .keep
        XCTAssertEqual(setup.coordinator.rename(item.id, in: setup.fenceID, to: "CBRenameTest-kept.md"), .renamed)
        XCTAssertEqual(try names(), ["CBRenameTest-kept.txt"])
    }

    func testNoQuestionWhenTheExtensionOnlyChangesCaseOrNothing() throws {
        let setup = makeSetup()
        let item = addItem(setup, try makeFile("CBRenameTest-noask.txt"))
        setup.coordinator.rename(item.id, in: setup.fenceID, to: "CBRenameTest-noask2.TXT")
        setup.coordinator.rename(item.id, in: setup.fenceID, to: "CBRenameTest-other.TXT")
        XCTAssertTrue(setup.problems.extensionQuestions.isEmpty)
        XCTAssertEqual(try names(), ["CBRenameTest-other.TXT"])
    }

    // MARK: Case-only changes

    func testCaseOnlyChangeWorksOnThisVolume() throws {
        let setup = makeSetup()
        let file = try makeFile("cbrenametest-case.txt")
        let item = addItem(setup, file)
        setup.ledger.hide([file])
        XCTAssertEqual(setup.coordinator.rename(item.id, in: setup.fenceID, to: "CBRenameTest-Case.txt"), .renamed)
        XCTAssertEqual(try names(), ["CBRenameTest-Case.txt"], "no temporary name is left behind")
        let renamed = root.appendingPathComponent("CBRenameTest-Case.txt")
        XCTAssertEqual(current(setup, item)?.path, path(renamed))
        XCTAssertEqual(setup.ledger.paths, [path(renamed)])
        XCTAssertTrue(HiddenFiles.isHidden(renamed))
        XCTAssertTrue(setup.problems.shown.isEmpty)
        XCTAssertTrue(setup.coordinator.undoLast())
        XCTAssertEqual(try names(), ["cbrenametest-case.txt"])
    }

    // MARK: Errors

    func testALockedFileShowsTheReasonAndChangesNothing() throws {
        let setup = makeSetup()
        let file = try makeFile("CBRenameTest-locked.txt")
        let item = addItem(setup, file)
        var url = file
        var values = URLResourceValues()
        values.isUserImmutable = true
        try url.setResourceValues(values)
        locked.append(file)

        guard case .failed(let reason) = setup.coordinator.rename(item.id, in: setup.fenceID, to: "CBRenameTest-unlocked.txt") else {
            return XCTFail("a locked file can't be renamed")
        }
        XCTAssertFalse(reason.isEmpty)
        XCTAssertEqual(setup.problems.shown.count, 1)
        XCTAssertFalse(setup.problems.shown[0].detail.isEmpty)
        XCTAssertEqual(try names(), ["CBRenameTest-locked.txt"])
        XCTAssertEqual(current(setup, item)?.path, path(file))
        XCTAssertTrue(setup.coordinator.undoHistory.entries.isEmpty)
    }

    // MARK: Undo

    func testUndoRenamesTheFileBack() throws {
        let setup = makeSetup()
        let file = try makeFile("CBRenameTest-undo.txt")
        let item = addItem(setup, file, position: CGPoint(x: 5, y: 6))
        setup.ledger.hide([file])
        setup.coordinator.rename(item.id, in: setup.fenceID, to: "CBRenameTest-undone.txt")
        XCTAssertTrue(setup.coordinator.undoLast())

        XCTAssertEqual(try names(), ["CBRenameTest-undo.txt"])
        let back = try XCTUnwrap(current(setup, item))
        XCTAssertEqual(back.path, path(file))
        XCTAssertEqual(back.originalDesktopPosition, CGPoint(x: 5, y: 6))
        XCTAssertEqual(try back.bookmark.flatMap(ItemBookmark.resolve).map(\.url.path), path(file))
        XCTAssertEqual(setup.ledger.paths, [path(file)])
        XCTAssertTrue(HiddenFiles.isHidden(file))
        XCTAssertTrue(setup.problems.shown.isEmpty)
        XCTAssertTrue(setup.coordinator.undoHistory.entries.isEmpty, "undoing records nothing new")
    }

    func testUndoStopsWhenTheFileWasRenamedAgain() throws {
        let setup = makeSetup()
        let item = addItem(setup, try makeFile("CBRenameTest-one.txt"))
        setup.coordinator.rename(item.id, in: setup.fenceID, to: "CBRenameTest-two.txt")
        let first = try XCTUnwrap(setup.coordinator.undoHistory.last)
        setup.coordinator.rename(item.id, in: setup.fenceID, to: "CBRenameTest-three.txt")
        XCTAssertTrue(setup.coordinator.undoHistory.undo(first.id), "the older one, with a newer rename after it")
        XCTAssertEqual(setup.problems.shown.count, 1)
        XCTAssertEqual(try names(), ["CBRenameTest-three.txt"], "nothing was touched")
    }

    func testUndoStopsWhenTheOldNameIsTakenNow() throws {
        let setup = makeSetup()
        let item = addItem(setup, try makeFile("CBRenameTest-old.txt", text: "mine"))
        setup.coordinator.rename(item.id, in: setup.fenceID, to: "CBRenameTest-new.txt")
        try makeFile("CBRenameTest-old.txt", text: "someone else's")
        XCTAssertTrue(setup.coordinator.undoLast())
        XCTAssertEqual(setup.problems.shown.count, 1)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("CBRenameTest-old.txt"), encoding: .utf8), "someone else's")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("CBRenameTest-new.txt"), encoding: .utf8), "mine")
    }

    func testUndoStopsWhenTheFileWasReplaced() throws {
        let setup = makeSetup()
        let item = addItem(setup, try makeFile("CBRenameTest-orig.txt", text: "first"))
        setup.coordinator.rename(item.id, in: setup.fenceID, to: "CBRenameTest-renamed.txt")
        let renamed = root.appendingPathComponent("CBRenameTest-renamed.txt")
        try FileManager.default.removeItem(at: renamed)
        try "second".write(to: renamed, atomically: true, encoding: .utf8)
        XCTAssertTrue(setup.coordinator.undoLast())
        XCTAssertEqual(setup.problems.shown.count, 1)
        XCTAssertEqual(try names(), ["CBRenameTest-renamed.txt"])
    }

    func testUndoStopsWhenTheItemLeftTheFence() throws {
        let setup = makeSetup()
        let item = addItem(setup, try makeFile("CBRenameTest-leaves.txt"))
        setup.coordinator.rename(item.id, in: setup.fenceID, to: "CBRenameTest-left.txt")
        setup.store.update(setup.fenceID) { $0.items.removeAll() }
        XCTAssertTrue(setup.coordinator.undoLast())
        XCTAssertEqual(setup.problems.shown.count, 1)
        XCTAssertEqual(try names(), ["CBRenameTest-left.txt"])
    }

    // MARK: Links

    func testLinksRenameTheirTitleAndUndo() {
        let setup = makeSetup()
        let link = FenceItem.link(URL(string: "https://example.com/page")!, title: "Example page", tabID: setup.tabID)
        setup.store.update(setup.fenceID) { $0.items.append(link) }
        XCTAssertTrue(setup.coordinator.canRename(link))
        XCTAssertEqual(setup.coordinator.rename(link.id, in: setup.fenceID, to: "  Docs "), .renamed)
        XCTAssertEqual(current(setup, link)?.title, "Docs")
        XCTAssertEqual(current(setup, link)?.link, "https://example.com/page", "the address stays")
        XCTAssertEqual(setup.coordinator.undoHistory.menuTitle, "Undo Rename \u{201C}Example page\u{201D} to \u{201C}Docs\u{201D}")
        XCTAssertTrue(setup.coordinator.undoLast())
        XCTAssertEqual(current(setup, link)?.title, "Example page")
    }

    func testAnEmptyLinkTitleFallsBackToTheHostLikeEditLink() {
        let setup = makeSetup()
        let link = FenceItem.link(URL(string: "https://example.com/page")!, title: "Example page", tabID: setup.tabID)
        setup.store.update(setup.fenceID) { $0.items.append(link) }
        XCTAssertEqual(setup.coordinator.rename(link.id, in: setup.fenceID, to: "   "), .renamed)
        XCTAssertEqual(current(setup, link)?.title, "example.com")
        XCTAssertEqual(setup.coordinator.rename(link.id, in: setup.fenceID, to: "example.com"), .unchanged)
    }

    func testLinkTitlesMayHoldSlashesAndColons() {
        let setup = makeSetup()
        let link = FenceItem.link(URL(string: "https://example.com")!, title: "x", tabID: setup.tabID)
        setup.store.update(setup.fenceID) { $0.items.append(link) }
        XCTAssertEqual(setup.coordinator.rename(link.id, in: setup.fenceID, to: "Plans: 2026/27"), .renamed)
        XCTAssertEqual(current(setup, link)?.title, "Plans: 2026/27")
    }

    // MARK: The watcher

    func testARenameInTheFenceNeverLooksNewToTheWatcher() throws {
        let watched = root.appendingPathComponent("watched", isDirectory: true)
        try FileManager.default.createDirectory(at: watched, withIntermediateDirectories: true)
        let setup = makeSetup()
        let file = try makeFile("CBRenameTest-watched.txt", in: watched)
        let item = addItem(setup, file)
        setup.ledger.hide([file])
        var delivered: [URL] = []
        let watcher = DesktopWatcher(folder: watched)
        // Nothing here says the file is fenced, so only "ours" and "same file" can keep it quiet.
        watcher.isFenced = { _ in false }
        watcher.onNewFiles = { delivered += $0 }
        watcher.start()
        defer { watcher.stop() }

        XCTAssertEqual(setup.coordinator.rename(item.id, in: setup.fenceID, to: "CBRenameTest-watched renamed.txt"), .renamed)
        watcher.scanNow()
        XCTAssertEqual(watcher.pendingCount, 0)
        XCTAssertTrue(delivered.isEmpty)

        // The case-only route goes through a temporary name; that isn't new either.
        XCTAssertEqual(setup.coordinator.rename(item.id, in: setup.fenceID, to: "CBRenameTest-Watched Renamed.txt"), .renamed)
        watcher.scanNow()
        XCTAssertEqual(watcher.pendingCount, 0)
        XCTAssertTrue(delivered.isEmpty)
    }
}
