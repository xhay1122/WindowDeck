import CoreGraphics
import Foundation
import Testing
@testable import WindowDeckCore

@Suite("BrowserTabPreviews")
struct BrowserTabPreviewsTests {
    private func key(_ tab: Int, window: Int = 1, pid: pid_t = 42) -> BrowserTabPreviewKey {
        BrowserTabPreviewKey(pid: pid, windowID: .integer(window), tabID: .integer(tab))
    }

    private func entry(bytes: Int, url: String = "https://example.com/page") -> BrowserTabPreviewEntry {
        BrowserTabPreviewEntry(
            jpegData: Data(repeating: 0xAB, count: bytes),
            pixelSize: CGSize(width: 800, height: 500),
            capturedAt: Date(),
            url: url
        )
    }

    private func makeTestImage(width: Int, height: Int) -> CGImage {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.5, blue: 0.85, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }

    @Test func storeValidatesURLIgnoringFragment() {
        var store = BrowserTabPreviewStore()
        let k = key(1)
        store.store(entry(bytes: 100, url: "https://example.com/doc#intro"), for: k)

        #expect(store.entry(for: k, expectedURL: "https://example.com/doc#details") != nil)
        #expect(store.entry(for: k, expectedURL: "https://example.com/doc") != nil)
        #expect(store.entry(for: k, expectedURL: "https://example.com/other") == nil)
    }

    @Test func storeEvictsLeastRecentlyUsedByBytesAndCount() {
        var store = BrowserTabPreviewStore(maxBytes: 250, maxCount: 10)
        store.store(entry(bytes: 100), for: key(1))
        store.store(entry(bytes: 100), for: key(2))
        // 访问 key(1) 使其比 key(2) 更新。
        _ = store.entry(for: key(1))
        store.store(entry(bytes: 100), for: key(3))

        #expect(store.count == 2)
        #expect(store.totalBytes == 200)
        #expect(store.entry(for: key(2)) == nil)
        #expect(store.entry(for: key(1)) != nil)
        #expect(store.entry(for: key(3)) != nil)

        var countLimited = BrowserTabPreviewStore(maxBytes: 10_000, maxCount: 2)
        countLimited.store(entry(bytes: 50), for: key(1))
        countLimited.store(entry(bytes: 50), for: key(2))
        countLimited.store(entry(bytes: 50), for: key(3))
        #expect(countLimited.count == 2)
        #expect(countLimited.entry(for: key(1)) == nil)
    }

    @Test func pruneRemovesOnlyClosedTabsForMatchingPID() {
        var store = BrowserTabPreviewStore()
        store.store(entry(bytes: 100), for: key(1, pid: 10))
        store.store(entry(bytes: 120), for: key(2, pid: 10))
        store.store(entry(bytes: 80), for: key(3, pid: 20))

        store.prune(pid: 10, keeping: [key(2, pid: 10)])

        #expect(store.entry(for: key(1, pid: 10)) == nil)
        #expect(store.entry(for: key(2, pid: 10)) != nil)
        #expect(store.entry(for: key(3, pid: 20)) != nil)
        #expect(store.totalBytes == 200)
    }

    @Test func codecDownsamplesEncodesAndDecodesJPEG() {
        let large = makeTestImage(width: 1600, height: 1000)
        let encoded = BrowserTabPreviewCodec.encode(large, maxPixelDimension: 800, quality: 0.75)
        #expect(encoded != nil)
        guard let encoded else { return }
        #expect(encoded.size == CGSize(width: 800, height: 500))
        // 纯色图片 JPEG 压缩后远小于未压缩 BGRA（800*500*4 = 1.6MB）。
        #expect(encoded.data.count < 50_000)

        let decoded = BrowserTabPreviewCodec.decode(encoded.data)
        #expect(decoded?.width == 800)
        #expect(decoded?.height == 500)
    }

    @Test func splitLayoutReservesRightPaneWhenRoomAllows() {
        let bounds = CGRect(x: 48, y: 84, width: 1344, height: 780)
        let split = BrowserTabPreviewSplitLayout.compute(bounds: bounds, showPreview: true)
        #expect(split.previewFrame != nil)
        guard let preview = split.previewFrame else { return }
        #expect(preview.width >= 340 && preview.width <= 480)
        #expect(split.listBounds.maxX < preview.minX)
        #expect(preview.maxX <= bounds.maxX + 1)
        #expect(preview.minY >= bounds.minY && preview.maxY <= bounds.maxY)
    }

    @Test func splitLayoutFallsBackToFullListWhenNarrowOrDisabled() {
        let narrow = CGRect(x: 0, y: 0, width: 680, height: 700)
        #expect(BrowserTabPreviewSplitLayout.compute(bounds: narrow, showPreview: true).previewFrame == nil)
        #expect(BrowserTabPreviewSplitLayout.compute(bounds: narrow, showPreview: true).listBounds == narrow)

        let wide = CGRect(x: 0, y: 0, width: 1400, height: 800)
        #expect(BrowserTabPreviewSplitLayout.compute(bounds: wide, showPreview: false).previewFrame == nil)
    }

    @Test func centeredPairEliminatesWideScreenGapBetweenListAndPreview() {
        let bounds = CGRect(x: 48, y: 84, width: 2200, height: 900)
        let split = BrowserTabPreviewSplitLayout.compute(bounds: bounds, showPreview: true)
        guard let preview = split.previewFrame else {
            Issue.record("expected preview frame")
            return
        }
        // 模拟单列内容宽度 640，原本在 listBounds 中居中。
        let listMinX: CGFloat = 560
        let listMaxX: CGFloat = 1200
        let aligned = BrowserTabPreviewSplitLayout.centeredPair(
            listContentMinX: listMinX,
            listContentMaxX: listMaxX,
            previewFrame: preview,
            within: bounds,
            gap: 24
        )
        let newListMinX = listMinX + aligned.listDeltaX
        let newListMaxX = listMaxX + aligned.listDeltaX
        #expect(abs((aligned.previewFrame.minX - newListMaxX) - 24) <= 1)
        let leftMargin = newListMinX - bounds.minX
        let rightMargin = bounds.maxX - aligned.previewFrame.maxX
        #expect(abs(leftMargin - rightMargin) <= 2)
    }
}
