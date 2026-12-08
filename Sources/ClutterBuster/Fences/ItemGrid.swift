import SwiftUI

/// Icon sizes for a fence. The number of icons per row is fixed, so icons grow and shrink
/// with the fence: as large as the width allows, then smaller when the fence is too short to
/// show every row. Below a floor the grid scrolls instead of shrinking further.
struct GridMetrics {
    static let padding: CGFloat = 10
    static let topPadding: CGFloat = 8
    static let bottomPadding: CGFloat = 8
    static let rowSpacing: CGFloat = 4

    let columns: Int
    let cell: CGFloat
    let icon: CGFloat
    let label: CGFloat
    let showLabels: Bool
    /// The fence's text size; labels and the rows they sit in grow with it.
    let textScale: CGFloat

    init(width: CGFloat, columns: Int, height: CGFloat? = nil, itemCount: Int = 0, textScale: CGFloat = 1) {
        self.columns = max(1, columns)
        self.textScale = textScale
        cell = max(1, (width - Self.padding * 2) / CGFloat(self.columns))
        let widest = min(max(cell * 0.72, 20), 128, cell)
        var icon = widest
        if let height, itemCount > 0 {
            let rows = CGFloat((itemCount + self.columns - 1) / self.columns)
            let available = height - Self.topPadding - Self.bottomPadding - (rows - 1) * Self.rowSpacing
            let floor = min(widest, max(32, cell * 0.45))
            while icon > floor, rows * Self.tileHeight(icon: icon, textScale: textScale) > available { icon -= 1 }
        }
        self.icon = icon
        label = Self.labelSize(icon: icon, textScale: textScale)
        showLabels = icon >= 30
    }

    /// Every tile is this tall (room for a two-line label) so rows line up predictably.
    var tileHeight: CGFloat { Self.tileHeight(icon: icon, textScale: textScale) }

    /// Height of a grid showing one whole row of tiles with their labels, with icons at the
    /// smallest size they shrink to before the grid scrolls.
    static func oneRowHeight(width: CGFloat, columns: Int, textScale: CGFloat) -> CGFloat {
        let cell = max(1, (width - padding * 2) / CGFloat(max(1, columns)))
        let widest = min(max(cell * 0.72, 20), 128, cell)
        let floor = min(widest, max(32, cell * 0.45))
        return topPadding + tileHeight(icon: floor, textScale: textScale) + bottomPadding
    }

    private static func labelSize(icon: CGFloat, textScale: CGFloat) -> CGFloat {
        min(max(icon * 0.19, 9), 15) * textScale
    }

    private static func tileHeight(icon: CGFloat, textScale: CGFloat) -> CGFloat {
        let label = labelSize(icon: icon, textScale: textScale)
        return icon + 8 + (icon >= 30 ? 3 + (label * 1.25).rounded(.up) * 2 : 0)
    }
}

struct ItemGrid: View {
    let fence: Fence
    let style: ThemeStyle
    /// The selected tab's items, in display order.
    let items: [FenceItem]
    /// Height of the band along the bottom kept clear for the corner art. The grid stops
    /// above it, so tiles never scroll underneath.
    let reservedBottom: CGFloat

    @EnvironmentObject private var coordinator: FenceCoordinator

    var body: some View {
        GeometryReader { geo in
            let height = max(geo.size.height - reservedBottom, 0)
            let scale = CGFloat(fence.textScale)
            let metrics = GridMetrics(width: geo.size.width, columns: fence.iconsPerRow, height: height, itemCount: items.count, textScale: scale)
            Group {
                if items.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "tray.and.arrow.down")
                            .font(.system(size: 22 * scale))
                        Text("Drag files or links here")
                            .font(.system(size: 12 * scale, weight: .medium))
                    }
                    .foregroundStyle(style.bodySecondary)
                    .shadow(color: style.textShadow, radius: 2, y: 1)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        LazyVGrid(
                            columns: Array(repeating: GridItem(.fixed(metrics.cell), spacing: 0), count: metrics.columns),
                            spacing: GridMetrics.rowSpacing
                        ) {
                            ForEach(items) { item in
                                ItemTile(item: item, fenceID: fence.id, metrics: metrics, style: style)
                                    .background(GeometryReader { tile in
                                        Color.clear.preference(key: TileFramesKey.self, value: [item.id: tile.frame(in: .global)])
                                    })
                            }
                        }
                        .padding(.horizontal, GridMetrics.padding)
                        .padding(.top, GridMetrics.topPadding)
                        .padding(.bottom, GridMetrics.bottomPadding)
                    }
                    .scrollIndicators(.automatic)
                    // Above corner art, a row cut off by the band fades out rather than ending
                    // in a hard line right over the art. Rows that fit only lose padding.
                    .mask {
                        VStack(spacing: 0) {
                            Color.black
                            LinearGradient(colors: [.black, .black.opacity(reservedBottom > 0 ? 0 : 1)], startPoint: .top, endPoint: .bottom)
                                .frame(height: GridMetrics.bottomPadding)
                        }
                    }
                    // A tile partly out of view comes into view for its name to be typed.
                    .onChange(of: coordinator.renamingItemID) { _, id in
                        if let id, items.contains(where: { $0.id == id }) { proxy.scrollTo(id) }
                    }
                    }
                    .onPreferenceChange(TileFramesKey.self) { coordinator.tileFrames[fence.id] = $0 }
                }
            }
            .frame(width: geo.size.width, height: height)
            .clipped()
        }
    }
}

struct ItemTile: View {
    let item: FenceItem
    let fenceID: UUID
    let metrics: GridMetrics
    let style: ThemeStyle

    @EnvironmentObject private var coordinator: FenceCoordinator

    var body: some View {
        let exists = !item.isFile || FileManager.default.fileExists(atPath: item.path)
        // A folder under a drag looks selected, like a Finder drop target.
        let selected = coordinator.selectedItemID == item.id || coordinator.folderDropTargetID == item.id
        VStack(spacing: 3) {
            TileIcon(item: item, size: metrics.icon)
                .padding(3)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(selected ? 0.22 : 0)))
                .padding(-3)
            if renaming {
                renameField
            } else if metrics.showLabels {
                Text(item.displayName)
                    .font(.system(size: metrics.label))
                    .foregroundStyle(selected ? .white : style.bodyText)
                    .lineLimit(2)
                    .allowsTightening(true)
                    .truncationMode(.middle)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 4)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.accentColor.opacity(selected ? 1 : 0)))
                    .shadow(color: selected ? .clear : (style.isLight ? .white.opacity(0.6) : .black.opacity(0.4)), radius: 1, y: 1)
            }
        }
        .frame(width: metrics.cell, height: metrics.tileHeight - 8, alignment: .top)
        .padding(.vertical, 4)
        .opacity(exists ? 1 : 0.35)
        .overlay {
            ItemDragSource(
                item: item,
                fenceID: fenceID,
                iconSize: metrics.icon,
                showsLabel: metrics.showLabels || renaming,
                renaming: renaming,
                toolTip: toolTip(exists: exists),
                coordinator: coordinator
            )
        }
    }

    private var renaming: Bool { coordinator.renamingItemID == item.id }

    /// The label as a text field: the name Finder would show for editing, selected up to its
    /// extension. Two lines tall, like the label, so the grid doesn't shift.
    private var renameField: some View {
        let name = coordinator.renameDraft ?? (item.isFile ? item.url.lastPathComponent : item.displayName)
        let selection = ItemRename.selectionRange(in: name, isFolder: item.isFile && FolderDrop.isFolder(item.path))
        return RenameField(
            itemID: item.id, text: name, selection: selection, fontSize: metrics.label, style: style, coordinator: coordinator
        )
        .frame(width: max(metrics.cell - 8, 20), height: (metrics.label * 1.25).rounded(.up) * 2 + 4)
    }

    private func toolTip(exists: Bool) -> String {
        switch item.kind {
        case .file: exists ? item.displayName : "\(item.displayName) can't be found"
        case .link: "\(item.displayName)\n\(item.link ?? "")"
        case .note: String((item.text ?? "").prefix(300))
        case .shortcut: "Shortcut \u{201C}\(item.displayName)\u{201D}. Double-click to run it."
        }
    }
}
