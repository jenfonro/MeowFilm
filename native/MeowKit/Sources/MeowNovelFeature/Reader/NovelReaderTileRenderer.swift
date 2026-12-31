#if os(iOS)
import UIKit

private final class NovelReaderRasterPayload: @unchecked Sendable {
    let sections: [NovelReaderRasterSection]
    let ink: CGColor
    init(sections: [NovelReaderRasterSection], ink: CGColor) {
        self.sections = sections
        self.ink = ink
    }
}

@MainActor
final class NovelReaderTileRenderer {
    private struct TileSlot {
        let view: NovelReaderTileView
        var configuredSliceIndex: Int?
    }
    private var tiles: [TileSlot] = []
    private var rasterizedTiles: [Int: CGImage] = [:]
    private var rasterSource: NovelReaderRasterPayload?
    private var renderedInk: CGColor?
    private var tileWindow: (first: Int, size: CGSize)?

    func invalidate() {
        rasterSource = nil
        renderedInk = nil
        rasterizedTiles.removeAll()
        tileWindow = nil
        for slot in tiles.indices {
            tiles[slot].configuredSliceIndex = nil
            tiles[slot].view.clear()
            tiles[slot].view.isHidden = true
        }
    }

    func update(in scroll: UIScrollView, sections: [NovelReaderScrollSection], offsetY: CGFloat, ink: UIColor) {
        let currentInk = ink.cgColor
        if let renderedInk, renderedInk != currentInk { invalidate() }
        renderedInk = currentInk
        guard !sections.isEmpty else {
            invalidate()
            return
        }
        let height = NovelReaderTileView.tileHeight
        let clampedOffset = max(0, offsetY)
        let firstVisible = max(0, Int(clampedOffset / height))
        let size = scroll.bounds.size
        guard size.width > 0, size.height > 0 else { return }
        guard tileWindow?.first != firstVisible || tileWindow?.size != size else { return }
        if let tileWindow, tileWindow.size != size { invalidate() }
        tileWindow = (firstVisible, size)
        let start = max(0, firstVisible - 2)
        let lastVisible = Int((clampedOffset + size.height) / height)
        let count = max(1, lastVisible - start + 3)
        let activeIndices = Set(start..<(start + count))
        rasterizedTiles = rasterizedTiles.filter { activeIndices.contains($0.key) }
        while tiles.count < count {
            let tile = NovelReaderTileView()
            tile.isHidden = true
            tile.isOpaque = false
            tile.backgroundColor = .clear
            tile.isUserInteractionEnabled = false
            scroll.insertSubview(tile, at: 0)
            tiles.append(TileSlot(view: tile))
        }
        for slot in count..<tiles.count {
            tiles[slot].configuredSliceIndex = nil
            tiles[slot].view.clear()
            tiles[slot].view.isHidden = true
        }
        let visible = firstVisible...lastVisible
        let rasterPayload: NovelReaderRasterPayload
        if let existing = rasterSource {
            rasterPayload = existing
        } else {
            let rasterSections = sections.map { section in
                NovelReaderRasterSection(
                    originY: section.originY,
                    height: section.height,
                    page: section.page,
                    images: section.images.compactMapValues(\.cgImage)
                )
            }
            rasterPayload = NovelReaderRasterPayload(sections: rasterSections, ink: ink.cgColor)
            rasterSource = rasterPayload
        }
        let rasterScale = UIScreen.main.scale
        let minSectionY = sections.first?.originY ?? 0
        let maxSectionY = sections.last.map { $0.originY + $0.height } ?? 0
        for index in start..<(start + count) {
            let slot = index % count
            let tile = tiles[slot].view
            let y = CGFloat(index) * height
            let tileBottom = y + height
            if tileBottom <= minSectionY || y >= maxSectionY {
                tiles[slot].configuredSliceIndex = nil
                tile.isHidden = true
                continue
            }
            let intersecting = sections.filter { ($0.originY + $0.height) > y && $0.originY < tileBottom }
            if intersecting.isEmpty {
                tiles[slot].configuredSliceIndex = nil
                tile.isHidden = true
                continue
            }
            if tiles[slot].configuredSliceIndex == index, !tile.isHidden,
               tile.bounds.width == size.width, tile.bounds.height == height { continue }
            tile.frame = CGRect(x: 0, y: y, width: size.width, height: height)
            tiles[slot].configuredSliceIndex = index
            if visible.contains(index) {
                tile.isHidden = false
                tile.configure(sections: intersecting, originY: y, ink: ink)
            } else if let raster = rasterizedTiles[index] {
                tile.layer.contents = raster
                tile.layer.contentsScale = rasterScale
                tile.isHidden = false
            } else {
                tile.layer.contents = nil
                tile.isHidden = false
                DispatchQueue.global(qos: .userInitiated).async { [weak self, weak tile] in
                    let raster = NovelReaderTileView.rasterize(
                        sections: rasterPayload.sections,
                        originY: y,
                        size: CGSize(width: size.width, height: height),
                        scale: rasterScale,
                        ink: rasterPayload.ink
                    )
                    DispatchQueue.main.async {
                        guard let self, let tile, self.rasterSource === rasterPayload,
                              self.tiles.indices.contains(slot), self.tiles[slot].configuredSliceIndex == index,
                              let raster else { return }
                        self.rasterizedTiles[index] = raster
                        tile.layer.contents = raster
                        tile.layer.contentsScale = rasterScale
                    }
                }
            }
        }
    }
}
#endif
