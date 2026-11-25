import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 浏览器标签页预览缓存键（进程 + 浏览器窗口 id + 标签 id）。
public struct BrowserTabPreviewKey: Hashable, Sendable {
    public var pid: pid_t
    public var windowID: ScriptObjectID
    public var tabID: ScriptObjectID

    public init(pid: pid_t, windowID: ScriptObjectID, tabID: ScriptObjectID) {
        self.pid = pid
        self.windowID = windowID
        self.tabID = tabID
    }
}

/// 一条压缩后的标签页预览记录（纯内存 JPEG 字节，单张通常 30–60 KB）。
public struct BrowserTabPreviewEntry: Sendable, Equatable {
    public var jpegData: Data
    public var pixelSize: CGSize
    public var capturedAt: Date
    public var normalizedURL: String

    public init(jpegData: Data, pixelSize: CGSize, capturedAt: Date, url: String) {
        self.jpegData = jpegData
        self.pixelSize = pixelSize
        self.capturedAt = capturedAt
        self.normalizedURL = Self.normalizeURL(url)
    }

    /// 去掉 `#fragment` 后的 URL：同页锚点跳转视为同一页面，跨页跳转则判定缓存失效。
    public static func normalizeURL(_ url: String) -> String {
        guard let hash = url.firstIndex(of: "#") else { return url }
        return String(url[..<hash])
    }
}

/// 纯内存、带字节数与数量硬上限的 LRU 标签页预览缓存。
public struct BrowserTabPreviewStore: Sendable {
    private struct Node: Sendable {
        var entry: BrowserTabPreviewEntry
        var lastAccess: UInt64
    }

    public let maxBytes: Int
    public let maxCount: Int

    private var entries: [BrowserTabPreviewKey: Node] = [:]
    private var clock: UInt64 = 0
    public private(set) var totalBytes: Int = 0

    public init(maxBytes: Int = 16 * 1024 * 1024, maxCount: Int = 150) {
        self.maxBytes = max(maxBytes, 0)
        self.maxCount = max(maxCount, 0)
    }

    public var count: Int { entries.count }

    public mutating func store(_ entry: BrowserTabPreviewEntry, for key: BrowserTabPreviewKey) {
        guard maxBytes > 0, maxCount > 0, entry.jpegData.count <= maxBytes else { return }
        if let existing = entries[key] {
            totalBytes -= existing.entry.jpegData.count
        }
        clock &+= 1
        entries[key] = Node(entry: entry, lastAccess: clock)
        totalBytes += entry.jpegData.count
        evictIfNeeded()
    }

    /// 读取缓存；传入 `expectedURL` 时校验 URL（忽略 `#fragment`），避免同一标签导航到其他网页后仍显示旧图。
    public mutating func entry(for key: BrowserTabPreviewKey, expectedURL: String? = nil) -> BrowserTabPreviewEntry? {
        guard var node = entries[key] else { return nil }
        if let expectedURL, !expectedURL.isEmpty,
           node.entry.normalizedURL != BrowserTabPreviewEntry.normalizeURL(expectedURL) {
            return nil
        }
        clock &+= 1
        node.lastAccess = clock
        entries[key] = node
        return node.entry
    }

    /// 清理已关闭的标签页，避免缓存残留。
    public mutating func prune(pid: pid_t, keeping validKeys: Set<BrowserTabPreviewKey>) {
        let stale = entries.keys.filter { $0.pid == pid && !validKeys.contains($0) }
        for key in stale {
            if let removed = entries.removeValue(forKey: key) {
                totalBytes -= removed.entry.jpegData.count
            }
        }
    }

    public mutating func removeAll(for pid: pid_t) {
        let keys = entries.keys.filter { $0.pid == pid }
        for key in keys {
            if let removed = entries.removeValue(forKey: key) {
                totalBytes -= removed.entry.jpegData.count
            }
        }
    }

    public mutating func removeAll() {
        entries.removeAll()
        totalBytes = 0
    }

    private mutating func evictIfNeeded() {
        while entries.count > maxCount || totalBytes > maxBytes {
            guard let oldest = entries.min(by: { $0.value.lastAccess < $1.value.lastAccess })?.key,
                  let removed = entries.removeValue(forKey: oldest) else { break }
            totalBytes -= removed.entry.jpegData.count
        }
    }
}

/// 预览图压缩与解码：降采样到适合右侧预览区的尺寸并编码为 JPEG，极大降低内存占用。
public enum BrowserTabPreviewCodec {
    public static let defaultMaxPixelDimension: CGFloat = 800
    public static let defaultJPEGQuality: CGFloat = 0.78

    /// 把 `CGImage` 降采样（如超过 `maxPixelDimension`）并压缩成 JPEG 字节。
    public static func encode(
        _ image: CGImage,
        maxPixelDimension: CGFloat = defaultMaxPixelDimension,
        quality: CGFloat = defaultJPEGQuality
    ) -> (data: Data, size: CGSize)? {
        let prepared = downsampleIfNeeded(image, maxPixelDimension: maxPixelDimension) ?? image
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: min(max(quality, 0.1), 1.0),
        ]
        CGImageDestinationAddImage(destination, prepared, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return (data as Data, CGSize(width: prepared.width, height: prepared.height))
    }

    /// 把缓存的 JPEG 字节解码回 `CGImage`。
    public static func decode(_ data: Data) -> CGImage? {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    static func downsampleIfNeeded(_ image: CGImage, maxPixelDimension: CGFloat) -> CGImage? {
        let srcW = CGFloat(image.width)
        let srcH = CGFloat(image.height)
        guard srcW > 0, srcH > 0 else { return nil }
        let longest = max(srcW, srcH)
        guard longest > maxPixelDimension, maxPixelDimension >= 1 else { return image }
        let scale = maxPixelDimension / longest
        let dstW = max(Int((srcW * scale).rounded()), 1)
        let dstH = max(Int((srcH * scale).rounded()), 1)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: dstW,
                  height: dstH,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: dstW, height: dstH))
        return ctx.makeImage()
    }
}

/// 浏览器标签页视图的分栏布局：左侧标签瀑布流列表 + 右侧固定预览区。
public struct BrowserTabPreviewSplitLayout: Equatable, Sendable {
    public var listBounds: CGRect
    /// 右侧固定预览卡在视口坐标系中的位置；屏幕过窄或关闭缩略图时为 nil。
    public var previewFrame: CGRect?

    public init(listBounds: CGRect, previewFrame: CGRect?) {
        self.listBounds = listBounds
        self.previewFrame = previewFrame
    }

    public static func compute(
        bounds: CGRect,
        showPreview: Bool,
        gap: CGFloat = 24,
        minListWidth: CGFloat = 380,
        minPreviewWidth: CGFloat = 340,
        maxPreviewWidth: CGFloat = 480
    ) -> BrowserTabPreviewSplitLayout {
        guard showPreview, bounds.width >= minListWidth + gap + minPreviewWidth, bounds.height >= 260 else {
            return BrowserTabPreviewSplitLayout(listBounds: bounds, previewFrame: nil)
        }
        let rawPreviewWidth = (bounds.width * 0.31).rounded()
        let previewWidth = min(max(rawPreviewWidth, minPreviewWidth), min(maxPreviewWidth, bounds.width - minListWidth - gap))
        let listWidth = bounds.width - previewWidth - gap
        let listBounds = CGRect(x: bounds.minX, y: bounds.minY, width: listWidth, height: bounds.height)

        // 预览卡高度按 16:10 预览图 + 头部与底部元信息区自适应，垂直居中固定在右侧。
        let imageWidth = max(previewWidth - 32, 120)
        let imageHeight = (imageWidth * 0.625).rounded()
        let idealHeight = imageHeight + 216
        let cardHeight = min(bounds.height, idealHeight)
        let cardY = (bounds.minY + (bounds.height - cardHeight) / 2).rounded()
        let previewFrame = CGRect(x: (listBounds.maxX + gap).rounded(), y: cardY, width: previewWidth.rounded(), height: cardHeight.rounded())
        return BrowserTabPreviewSplitLayout(listBounds: listBounds, previewFrame: previewFrame)
    }

    /// 宽屏下左侧列表列数较少时，把「左侧内容 + 间距 + 右侧预览卡」整体水平居中，避免中间出现过大空白。
    public static func centeredPair(
        listContentMinX: CGFloat,
        listContentMaxX: CGFloat,
        previewFrame: CGRect,
        within bounds: CGRect,
        gap: CGFloat = 24
    ) -> (listDeltaX: CGFloat, previewFrame: CGRect) {
        let listWidth = max(0, listContentMaxX - listContentMinX)
        guard listWidth > 0 else { return (0, previewFrame) }
        let totalWidth = listWidth + gap + previewFrame.width
        let targetListMinX: CGFloat
        if totalWidth < bounds.width {
            targetListMinX = (bounds.minX + (bounds.width - totalWidth) / 2).rounded()
        } else {
            targetListMinX = bounds.minX.rounded()
        }
        let deltaX = targetListMinX - listContentMinX
        var adjustedPreview = previewFrame
        adjustedPreview.origin.x = (targetListMinX + listWidth + gap).rounded()
        return (deltaX, adjustedPreview)
    }
}
