import AppKit
import SwiftUI

extension NSPasteboard.PasteboardType {
    /// The dragged item's ID, which fences, tabs and folder tiles read before anything else.
    /// Other apps get the file, link or text from `ItemDragPayload`.
    static let clutterBusterItem = NSPasteboard.PasteboardType("com.elusivecow.clutterbuster.item")
}

/// Handles clicks, drags and the context menu for one item tile. A click selects the item
/// and a double-click opens it; a drag carries it to the desktop or to another fence. A
/// folder's tile also takes drops into the folder.
struct ItemDragSource: NSViewRepresentable {
    let item: FenceItem
    let fenceID: UUID
    let iconSize: CGFloat
    /// Whether the tile shows its name, below the icon.
    let showsLabel: Bool
    /// Whether the name is being edited, which leaves clicks on it to the text field.
    let renaming: Bool
    let toolTip: String
    let coordinator: FenceCoordinator

    func makeNSView(context: Context) -> ItemDragView {
        let view = ItemDragView()
        update(view)
        return view
    }

    func updateNSView(_ view: ItemDragView, context: Context) {
        update(view)
    }

    private func update(_ view: ItemDragView) {
        view.item = item
        view.fenceID = fenceID
        view.iconSize = iconSize
        view.showsLabel = showsLabel
        view.renaming = renaming
        view.coordinator = coordinator
        view.toolTip = toolTip
        view.isFolder = item.isFile && FolderDrop.isFolder(item.path)
        coordinator.tileViews.setObject(view, forKey: item.id as NSUUID)
    }
}

final class ItemDragView: NSView, NSDraggingSource {
    var item: FenceItem?
    var fenceID: UUID?
    var iconSize: CGFloat = 48
    var showsLabel = true
    /// While the name is edited in a text field under this view, clicks on the name go to it.
    var renaming = false
    weak var coordinator: FenceCoordinator?
    /// Only folder tiles take drops. Anywhere else in the fence a drop adds to the fence.
    var isFolder = false {
        didSet {
            guard isFolder != oldValue else { return }
            if isFolder { registerForDraggedTypes([.fileURL, .clutterBusterItem]) } else { unregisterDraggedTypes() }
        }
    }

    /// The file menu on screen, kept here because menu items don't keep their targets alive.
    private var fileMenu: FileItemMenu?
    private var mouseDownEvent: NSEvent?
    private var isDragging = false
    private var payload: ItemDragPayload?
    private var springTimer: Timer?
    /// How long a drag rests on a folder tile before the folder opens in Finder.
    private static let springDelay: TimeInterval = 1

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// The part of the tile below the icon, where its name is.
    private func isOnName(_ point: NSPoint) -> Bool {
        let fromTop = isFlipped ? point.y : bounds.height - point.y
        return fromTop > iconSize + 6
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if renaming, isOnName(convert(point, from: superview)) { return nil }
        return super.hitTest(point)
    }

    /// Whether the item was already selected when the mouse went down, since a click on the
    /// name of a selected item starts renaming it.
    private var wasSelected = false

    override func mouseDown(with event: NSEvent) {
        mouseDownEvent = event
        isDragging = false
        wasSelected = item.map { coordinator?.selectedItemID == $0.id } ?? false
    }

    override func mouseDragged(with event: NSEvent) {
        guard !isDragging, let down = mouseDownEvent, let item else { return }
        let distance = hypot(event.locationInWindow.x - down.locationInWindow.x, event.locationInWindow.y - down.locationInWindow.y)
        guard distance > 4 else { return }
        isDragging = true
        coordinator?.cancelScheduledRename()
        Log.write("drag start: \"\(item.finderName)\"")

        let payload = ItemDragPayload(item: item)
        self.payload = payload
        coordinator?.draggedItemID = item.id
        let draggingItem = NSDraggingItem(pasteboardWriter: payload.makePasteboardItem())
        let point = convert(down.locationInWindow, from: nil)
        let frame = NSRect(x: point.x - iconSize / 2, y: point.y - iconSize / 2, width: iconSize, height: iconSize)
        let scale = window?.backingScaleFactor ?? 2
        draggingItem.setDraggingFrame(frame, contents: TileIcon.image(for: item, size: iconSize, scale: scale))

        let session = beginDraggingSession(with: [draggingItem], event: down, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = false
    }

    override func mouseUp(with event: NSEvent) {
        defer { mouseDownEvent = nil }
        guard !isDragging, let item else { return }
        if event.clickCount >= 2 {
            coordinator?.open(item, in: fenceID)
        } else {
            coordinator?.selectedItemID = item.id
            // A click on the name of an item that was selected already renames it, once it's
            // clear that no second click is coming to open it.
            if wasSelected, showsLabel, isOnName(convert(event.locationInWindow, from: nil)), coordinator?.canRename(item) == true {
                coordinator?.scheduleRename(of: item.id)
            }
        }
    }

    // Move and copy are for folder tiles, the only views in the app that accept this drag.
    // Outside the app, another app may copy, and Finder may do nothing.
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        payload?.operationMask(for: context) ?? (context == .withinApplication ? [.generic, .move, .copy] : [])
    }

    func draggingSession(_ session: NSDraggingSession, movedTo screenPoint: NSPoint) {
        payload?.pointerMoved(on: session.draggingPasteboard)
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        isDragging = false
        mouseDownEvent = nil
        // The payload stays until the next drag, for an app that reads the drop late.
        payload?.dragEnded()
        coordinator?.draggedItemID = nil
        guard let item, let fenceID else { return }
        let mouse = NSEvent.mouseLocation
        coordinator?.itemDragEnded(item.id, from: fenceID, at: mouse, operation: operation)
    }

    // MARK: Dropping into the folder

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        hover(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        hover(sender)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        endHover()
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        endHover()
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        endHover()
        let operation = dropOperation(sender)
        guard let item, let coordinator, operation != [], let dragged = draggedItems(sender) else { return false }
        self.dragged = nil
        coordinator.dropIntoFolder(dragged.urls, folder: item.url, copy: operation == .copy, draggedItemID: dragged.itemID)
        return true
    }

    /// Highlights the tile while it would take the drop, and opens the folder in Finder once
    /// the drag has rested on it for `springDelay`.
    private func hover(_ sender: NSDraggingInfo) -> NSDragOperation {
        let operation = dropOperation(sender)
        guard operation != [], let item else {
            endHover()
            return []
        }
        if coordinator?.folderDropTargetID != item.id {
            coordinator?.folderDropTargetID = item.id
            springTimer?.invalidate()
            let timer = Timer(timeInterval: Self.springDelay, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let item = self.item, self.coordinator?.folderDropTargetID == item.id else { return }
                    self.coordinator?.springOpen(item)
                }
            }
            // A drag that started in a fence runs the event-tracking run loop mode.
            RunLoop.main.add(timer, forMode: .common)
            springTimer = timer
        }
        return operation
    }

    private func endHover() {
        springTimer?.invalidate()
        springTimer = nil
        if let item, coordinator?.folderDropTargetID == item.id { coordinator?.folderDropTargetID = nil }
    }

    /// Move, or copy with Option held or across volumes, as Finder decides. A folder dropped
    /// on its own tile isn't taken, and neither are installed apps, which stay where they are.
    private func dropOperation(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let item, isFolder, let dragged = draggedItems(sender), !dragged.urls.isEmpty,
              dragged.itemID != item.id, !dragged.urls.contains(where: { $0.standardizedFileURL.path == item.path }),
              !dragged.urls.contains(where: FolderDrop.isInstalledApp)
        else { return [] }
        // Holding Option narrows the mask to copy; Command narrows it to generic, a move.
        let mask = sender.draggingSourceOperationMask
        if mask.contains(.move), !NSEvent.modifierFlags.contains(.option), dragged.sameVolume { return .move }
        if mask.contains(.copy) { return .copy }
        if mask.contains(.generic) || mask.contains(.move) { return .move }
        return []
    }

    private struct DraggedItems {
        let sequence: Int
        let urls: [URL]
        /// Set when a fence item is dragged from a tile.
        let itemID: UUID?
        let sameVolume: Bool
    }

    /// Read once per drag, since AppKit asks for the operation over and over during a hover.
    private var dragged: DraggedItems?

    /// Files from Finder, or a fence item dragged from a tile. Only file items can go into a
    /// folder; links, notes and Shortcuts aren't files.
    private func draggedItems(_ sender: NSDraggingInfo) -> DraggedItems? {
        if let dragged, dragged.sequence == sender.draggingSequenceNumber { return dragged }
        let pasteboard = sender.draggingPasteboard
        var urls: [URL] = []
        var itemID: UUID?
        if let id = pasteboard.string(forType: .clutterBusterItem).flatMap(UUID.init(uuidString:)) {
            guard let fenced = coordinator?.fencedItem(id), fenced.isFile else { return nil }
            urls = [fenced.url]
            itemID = id
        } else {
            urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        }
        let folder = item?.url ?? URL(fileURLWithPath: "/")
        let read = DraggedItems(
            sequence: sender.draggingSequenceNumber, urls: urls, itemID: itemID,
            sameVolume: urls.allSatisfy { FolderDrop.onSameVolume($0, folder) }
        )
        dragged = read
        return read
    }

    // MARK: Context menu

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let item else { return nil }
        // Files and folders get the Finder-style menu; the others keep their own.
        if item.kind == .file {
            let fileMenu = FileItemMenu(item: item, fenceID: fenceID, coordinator: coordinator, tile: self)
            self.fileMenu = fileMenu
            return fileMenu.makeMenu()
        }
        let menu = NSMenu()
        menu.autoenablesItems = false
        switch item.kind {
        case .file:
            break
        case .link:
            menu.addItem(withTitle: "Open in Browser", action: #selector(openItem), keyEquivalent: "").target = self
            menu.addItem(withTitle: "Edit Link…", action: #selector(editLink), keyEquivalent: "").target = self
            addRename(to: menu, item)
            menu.addItem(withTitle: "Copy Link", action: #selector(copyLink), keyEquivalent: "").target = self
        case .note:
            menu.addItem(withTitle: "Edit Note…", action: #selector(openItem), keyEquivalent: "").target = self
            menu.addItem(withTitle: "Copy Text", action: #selector(copyNote), keyEquivalent: "").target = self
        case .shortcut:
            menu.addItem(withTitle: "Run Shortcut", action: #selector(openItem), keyEquivalent: "").target = self
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Remove from Fence", action: #selector(removeItem), keyEquivalent: "").target = self
        return menu
    }

    /// Rename for files, folders and links; an installed app has it greyed out.
    private func addRename(to menu: NSMenu, _ item: FenceItem) {
        let rename = menu.addItem(withTitle: "Rename", action: #selector(renameItem), keyEquivalent: "")
        rename.target = self
        rename.isEnabled = coordinator?.canRename(item) == true
    }

    @objc private func renameItem() {
        guard let item else { return }
        // Let the menu finish closing first, so it doesn't take the focus back.
        DispatchQueue.main.async { [weak coordinator] in coordinator?.startRename(item.id) }
    }

    @objc private func openItem() {
        guard let item else { return }
        coordinator?.open(item, in: fenceID)
    }

    @objc private func editLink() {
        guard let item, let fenceID else { return }
        // Let the menu finish closing before the dialog takes over.
        DispatchQueue.main.async { [weak coordinator] in coordinator?.editLink(item.id, in: fenceID) }
    }

    @objc private func copyLink() {
        guard let item, let link = item.link else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(link, forType: .string)
    }

    @objc private func copyNote() {
        guard let item else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(item.text ?? "", forType: .string)
    }

    @objc private func removeItem() {
        guard let item, let fenceID else { return }
        coordinator?.removeItem(item.id, from: fenceID)
    }
}
