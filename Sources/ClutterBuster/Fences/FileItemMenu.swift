import AppKit

/// The right-click menu of a file or folder item, which has the commands the same file has on
/// the Desktop: Open, Open With, Show in Finder, Get Info, Rename, Duplicate, Make Alias, Move
/// to Trash, Copy, Copy Path and Share. The Open With and Share lists are built when their
/// submenus open, and the list of apps is kept for as long as this menu lives, which is one
/// right-click: `ItemDragView` makes a new `FileItemMenu` each time and holds on to it, since
/// menu items don't keep their targets alive.
@MainActor
final class FileItemMenu: NSObject, NSMenuDelegate, NSSharingServiceDelegate {
    private let item: FenceItem
    private let fenceID: UUID?
    private weak var coordinator: FenceCoordinator?
    private weak var tile: NSView?
    private let availability: FileItemCommands.Availability
    private let isFolder: Bool

    private var openWithMenu: NSMenu?
    private var shareMenu: NSMenu?
    /// The apps for Open With, found the first time the submenu opens.
    private(set) var apps: [FenceCoordinator.AppChoice]?
    /// The sharing services for the Share submenu, found the first time it opens.
    private(set) var services: [NSSharingService]?

    init(item: FenceItem, fenceID: UUID?, coordinator: FenceCoordinator?, tile: NSView?) {
        self.item = item
        self.fenceID = fenceID
        self.coordinator = coordinator
        self.tile = tile
        let url = item.url
        self.availability = FileItemCommands.availability(
            for: FileItemCommands.kind(of: url),
            parentExists: FenceCoordinator.fileExists(url.deletingLastPathComponent().path)
        )
        self.isFolder = FolderDrop.isFolder(item.path)
    }

    func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let name = item.displayName

        add(to: menu, "Open", #selector(open), enabled: availability.open)
        let openWith = add(to: menu, "Open With", nil, enabled: availability.openWith)
        if availability.openWith {
            let submenu = NSMenu(title: "Open With")
            submenu.autoenablesItems = false
            submenu.delegate = self
            // Filled when it opens, but an empty submenu wouldn't show its arrow.
            submenu.addItem(withTitle: "Loading\u{2026}", action: nil, keyEquivalent: "").isEnabled = false
            openWith.submenu = submenu
            openWithMenu = submenu
        }
        add(to: menu, "Show in Finder", #selector(reveal), enabled: availability.showInFinder)
        add(to: menu, "Get Info", #selector(getInfo), enabled: availability.getInfo)
        menu.addItem(.separator())
        add(to: menu, "Rename", #selector(rename), enabled: availability.rename)
        add(to: menu, "Duplicate", #selector(duplicate), enabled: availability.duplicate)
        add(to: menu, "Make Alias", #selector(makeAlias), enabled: availability.makeAlias)
        add(to: menu, "Move to Trash", #selector(moveToTrash), enabled: availability.moveToTrash)
        menu.addItem(.separator())
        add(to: menu, "Copy \(FenceCoordinator.quoted(name))", #selector(copyFile), enabled: availability.copy)
        add(to: menu, "Copy Path", #selector(copyPath), enabled: availability.copyPath)
        // A list of the sharing services in a submenu, as in Finder. The system's own Share item
        // here is a "Share…" that opens a picker panel instead, which isn't what Finder's menu has.
        let share = add(to: menu, "Share", nil, enabled: availability.share)
        if availability.share {
            let submenu = NSMenu(title: "Share")
            submenu.autoenablesItems = false
            submenu.delegate = self
            submenu.addItem(withTitle: "Loading\u{2026}", action: nil, keyEquivalent: "").isEnabled = false
            share.submenu = submenu
            shareMenu = submenu
        }
        menu.addItem(.separator())
        add(to: menu, "Remove from Fence", #selector(removeFromFence), enabled: availability.removeFromFence)
        return menu
    }

    @discardableResult
    private func add(to menu: NSMenu, _ title: String, _ action: Selector?, enabled: Bool) -> NSMenuItem {
        let entry = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
        entry.target = self
        entry.isEnabled = enabled
        return entry
    }

    /// The item as it is now, which may have been renamed since the menu was made.
    private var current: FenceItem { coordinator?.fencedItem(item.id) ?? item }

    // MARK: Submenus

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === openWithMenu {
            fillOpenWith(menu)
        } else if menu === shareMenu {
            fillShare(menu)
        }
    }

    private static let iconSize = NSSize(width: 16, height: 16)

    private func menuIcon(_ image: NSImage?) -> NSImage? {
        guard let copy = image?.copy() as? NSImage else { return nil }
        copy.size = Self.iconSize
        return copy
    }

    private func fillOpenWith(_ menu: NSMenu) {
        menu.removeAllItems()
        let choices = apps ?? FenceCoordinator.applications(toOpen: item.url)
        apps = choices
        let canAlways = FenceCoordinator.canChooseDefault(for: item.url)
        for choice in choices {
            let title = choice.isDefault ? "\(choice.name) (default)" : choice.name
            let entry = NSMenuItem(title: title, action: #selector(openWithApp(_:)), keyEquivalent: "")
            entry.target = self
            entry.representedObject = choice.url
            entry.image = menuIcon(NSWorkspace.shared.icon(forFile: choice.url.path))
            menu.addItem(entry)
            // Holding Option swaps it for the same app, as the default for every file of its type.
            if canAlways {
                let always = NSMenuItem(title: "Always Open With \(choice.name)", action: #selector(alwaysOpenWithApp(_:)), keyEquivalent: "")
                always.target = self
                always.representedObject = choice.url
                always.image = entry.image
                always.isAlternate = true
                always.keyEquivalentModifierMask = .option
                menu.addItem(always)
            }
        }
        if choices.isEmpty {
            menu.addItem(withTitle: "No Apps Available", action: nil, keyEquivalent: "").isEnabled = false
        }
        menu.addItem(.separator())
        let other = NSMenuItem(title: "Other\u{2026}", action: #selector(chooseOther), keyEquivalent: "")
        other.target = self
        menu.addItem(other)
    }

    /// The services for the file, which AppKit has only a deprecated call for: its replacement,
    /// `NSSharingServicePicker.standardShareMenuItem`, is one item that opens a picker panel.
    private static func sharingServices(for url: URL) -> [NSSharingService] {
        NSSharingService.sharingServices(forItems: [url])
    }

    private func fillShare(_ menu: NSMenu) {
        menu.removeAllItems()
        let found = services ?? Self.sharingServices(for: item.url)
        services = found
        for service in found {
            let entry = NSMenuItem(title: service.menuItemTitle, action: #selector(share(_:)), keyEquivalent: "")
            entry.target = self
            entry.representedObject = service
            entry.image = menuIcon(service.image)
            menu.addItem(entry)
        }
        if found.isEmpty {
            menu.addItem(withTitle: "No Sharing Options", action: nil, keyEquivalent: "").isEnabled = false
        }
    }

    // MARK: Actions

    @objc private func open() {
        coordinator?.open(current, in: fenceID)
    }

    @objc private func openWithApp(_ sender: NSMenuItem) {
        guard let app = sender.representedObject as? URL else { return }
        coordinator?.openWith(current, app: app)
    }

    @objc private func alwaysOpenWithApp(_ sender: NSMenuItem) {
        guard let app = sender.representedObject as? URL else { return }
        coordinator?.openWith(current, app: app, makeDefault: true)
    }

    @objc private func chooseOther() {
        let item = current
        // Let the menu finish closing before the panel takes over.
        DispatchQueue.main.async { [weak coordinator] in coordinator?.chooseAppAndOpen(item) }
    }

    @objc private func reveal() {
        coordinator?.revealInFinder(current)
    }

    @objc private func getInfo() {
        coordinator?.showInfo(current)
    }

    @objc private func rename() {
        let id = item.id
        // Let the menu finish closing first, so it doesn't take the focus back.
        DispatchQueue.main.async { [weak coordinator] in coordinator?.startRename(id) }
    }

    @objc private func duplicate() {
        let id = item.id
        DispatchQueue.main.async { [weak coordinator] in coordinator?.duplicate(id) }
    }

    @objc private func makeAlias() {
        let id = item.id
        DispatchQueue.main.async { [weak coordinator] in coordinator?.makeAlias(id) }
    }

    @objc private func moveToTrash() {
        let id = item.id
        DispatchQueue.main.async { [weak coordinator] in coordinator?.moveToTrash(id) }
    }

    @objc private func copyFile() {
        coordinator?.copyFile(current)
    }

    @objc private func copyPath() {
        coordinator?.copyPath(current)
    }

    @objc private func share(_ sender: NSMenuItem) {
        guard let service = sender.representedObject as? NSSharingService else { return }
        let url = current.url
        guard service.canPerform(withItems: [url]) else { return }
        service.delegate = self
        Log.write("share: \"\(url.lastPathComponent)\" with \(service.menuItemTitle)")
        // After the menu has closed, so the service's window isn't opened under it.
        DispatchQueue.main.async { service.perform(withItems: [url]) }
    }

    @objc private func removeFromFence() {
        guard let fenceID else { return }
        coordinator?.removeItem(item.id, from: fenceID)
    }

    // MARK: Sharing

    /// Services that show a popover or window point it at the item's tile.
    func sharingService(_ service: NSSharingService, sourceFrameOnScreenForShareItem item: Any) -> NSRect {
        guard let tile, let window = tile.window else { return .zero }
        return window.convertToScreen(tile.convert(tile.bounds, to: nil))
    }

    func sharingService(_ service: NSSharingService, sourceWindowForShareItems items: [Any], sharingContentScope: UnsafeMutablePointer<NSSharingService.SharingContentScope>) -> NSWindow? {
        tile?.window
    }
}
