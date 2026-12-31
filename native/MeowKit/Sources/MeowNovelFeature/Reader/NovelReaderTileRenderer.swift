#if os(iOS)
import UIKit

private final class NovelReaderRasterPayload: @unchecked Sendable {
    let page: NovelReaderPage
    let images: [Int: CGImage]
    let ink: CGColor
    init(page: NovelReaderPage, images: [Int: CGImage], ink: CGColor) { self.page = page; self.images = images; self.ink = ink }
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
    private var tileWindow: (first: Int, size: CGSize)?

    func invalidate() {
        rasterSource = nil
        rasterizedTiles.removeAll()
        tileWindow = nil
        for slot in tiles.indices {
            tiles[slot].configuredSliceIndex = nil
            tiles[slot].view.clear()
            tiles[slot].view.isHidden = true
        }
    }

    func update(in scroll: UIScrollView, page: NovelReaderPage, offsetY: CGFloat, images pageImages: [Int: UIImage], ink: UIColor) {
        let height = NovelReaderTileView.tileHeight
        let firstVisible = max(0, Int(offsetY / height))
        let size = scroll.bounds.size
        guard tileWindow?.first != firstVisible || tileWindow?.size != size else { return }
        if let tileWindow, tileWindow.size != size { invalidate() }
        tileWindow = (firstVisible, size)
        let start = max(0, firstVisible - 2)
        let lastVisible = Int((offsetY + size.height) / height)
        let count = max(1, lastVisible - start + 3)
        let activeIndices = Set(start..<(start + count))
        rasterizedTiles = rasterizedTiles.filter { activeIndices.contains($0.key) }
        while tiles.count < count {
            let tile = NovelReaderTileView()
            tile.isHidden = true
            tile.isOpaque = false; tile.backgroundColor = .clear; tile.isUserInteractionEnabled = false
            scroll.addSubview(tile); tiles.append(TileSlot(view: tile))
        }
        for slot in count..<tiles.count {
            tiles[slot].configuredSliceIndex = nil
            tiles[slot].view.clear()
            tiles[slot].view.isHidden = true
        }
        let visible = firstVisible...lastVisible
        let pageImageRefs = pageImages.compactMapValues(\.cgImage)
        let pageInk = ink.cgColor
        let rasterPayload = rasterSource ?? NovelReaderRasterPayload(page: page, images: pageImageRefs, ink: pageInk)
        rasterSource = rasterPayload
        let rasterScale = UIScreen.main.scale
        for index in start..<(start + count) {
            let slot = index % count
            let tile = tiles[slot].view, y = CGFloat(index) * height
            if y >= page.height {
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
                tile.configure(page: page, originY: y, images: pageImages, ink: ink)
            } else if let raster = rasterizedTiles[index] {
                tile.layer.contents = raster
                tile.layer.contentsScale = rasterScale
                tile.isHidden = false
            } else {
                tile.layer.contents = nil
                tile.isHidden = false
                DispatchQueue.global(qos: .userInitiated).async { [weak self, weak tile] in
                    let raster = NovelReaderTileView.rasterize(page: rasterPayload.page, originY: y, size: CGSize(width: size.width, height: height), scale: rasterScale, images: rasterPayload.images, ink: rasterPayload.ink)
                    DispatchQueue.main.async {
                        guard let self, let tile, self.rasterSource === rasterPayload,
                              self.tiles.indices.contains(slot), self.tiles[slot].configuredSliceIndex == index,
                              let raster else { return }
                        self.rasterizedTiles[index] = raster
                        tile.layer.contents = raster; tile.layer.contentsScale = rasterScale
                    }
                }
            }
        }
    }
}
#endif
