import CoreGraphics
import Foundation

/// 卡片内缩略图的绘制模式。
public enum ThumbnailFitMode: Equatable, Sendable {
    /// 顶部对齐裁剪铺满容器。
    case fillTop
    /// 按真实比例完整居中显示（不裁切）。
    case fitCenter
}

/// 缩略图比例适配与透明留白裁切逻辑（纯 CoreGraphics，便于单元测试）。
public enum ThumbnailLayout {
    /// 图像高宽比低于容器宽高的此比例时（例如竖屏窗口放进横卡，顶部裁切会丢掉近 40% 以上高度），切换为完整居中显示。
    public static let portraitFitThreshold: CGFloat = 0.62
    /// 图像高宽比高于容器宽高的此倍数时（例如极扁长条窗口），前层卡片切换为完整居中显示。
    public static let ultraWideFitThreshold: CGFloat = 1.85

    /// 决定某张缩略图在给定容器内应采用顶部裁切还是居中完整显示。
    /// 后层堆叠卡只会露出顶部 `contentPeek` 一小条（底部被前卡遮住），始终顶部铺满更整洁；展开或成为前卡后自动切换完整显示。
    public static func fitMode(
        imageSize: CGSize,
        containerSize: CGSize,
        aspectMode: DeckAspectMode,
        isBackCard: Bool
    ) -> ThumbnailFitMode {
        guard aspectMode != .fillTop, !isBackCard else { return .fillTop }
        guard imageSize.width > 0, imageSize.height > 0,
              containerSize.width > 1, containerSize.height > 1 else {
            return .fillTop
        }
        let imageAspect = imageSize.width / imageSize.height
        let boxAspect = containerSize.width / containerSize.height
        if imageAspect < boxAspect * portraitFitThreshold || imageAspect > boxAspect * ultraWideFitThreshold {
            return .fitCenter
        }
        return .fillTop
    }

    /// 居中完整显示时的绘制区域（带适当内边距，避免贴边）。
    public static func fitRect(
        imageSize: CGSize,
        in bounds: CGRect,
        inset: CGSize = CGSize(width: 8, height: 6)
    ) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0,
              bounds.width > 1, bounds.height > 1 else {
            return bounds
        }
        let dx = min(inset.width, bounds.width * 0.08)
        let dy = min(inset.height, bounds.height * 0.08)
        let inner = bounds.insetBy(dx: dx, dy: dy)
        guard inner.width > 1, inner.height > 1 else { return bounds }

        let imageAspect = imageSize.width / imageSize.height
        let innerAspect = inner.width / inner.height
        let size: CGSize
        if imageAspect > innerAspect {
            let w = inner.width
            size = CGSize(width: w, height: w / imageAspect)
        } else {
            let h = inner.height
            size = CGSize(width: h * imageAspect, height: h)
        }
        return CGRect(
            x: (inner.midX - size.width / 2).rounded(),
            y: (inner.midY - size.height / 2).rounded(),
            width: max(size.width.rounded(), 1),
            height: max(size.height.rounded(), 1)
        )
    }

    /// 裁除截图四边完全透明的留白区域（例如 iPhone 镜像顶部为悬停标题栏预留的透明区）。
    /// 普通不透明窗口会在首行扫描时 O(1) 级退出；未检测到有效透明边或裁后过小时返回原图。
    public static func trimTransparentEdges(_ image: CGImage, alphaThreshold: UInt8 = 4) -> CGImage {
        let width = image.width
        let height = image.height
        guard width >= 32, height >= 32,
              image.bitsPerComponent == 8,
              image.bitsPerPixel == 32,
              let alphaOffset = alphaByteOffset(for: image),
              let data = image.dataProvider?.data,
              let base = CFDataGetBytePtr(data) else {
            return image
        }
        let bytesPerRow = image.bytesPerRow
        let totalBytes = CFDataGetLength(data)
        guard bytesPerRow >= width * 4, totalBytes >= bytesPerRow * height else {
            return image
        }

        func rowHasOpaque(_ y: Int) -> Bool {
            let row = base.advanced(by: y * bytesPerRow)
            for x in 0..<width {
                if row[x * 4 + alphaOffset] > alphaThreshold { return true }
            }
            return false
        }

        func colHasOpaque(_ x: Int, minY: Int, maxY: Int) -> Bool {
            let offset = x * 4 + alphaOffset
            for y in minY...maxY {
                if base[y * bytesPerRow + offset] > alphaThreshold { return true }
            }
            return false
        }

        var top = 0
        while top < height && !rowHasOpaque(top) { top += 1 }
        guard top < height else { return image }

        var bottom = height - 1
        while bottom > top && !rowHasOpaque(bottom) { bottom -= 1 }

        var left = 0
        while left < width && !colHasOpaque(left, minY: top, maxY: bottom) { left += 1 }
        guard left < width else { return image }

        var right = width - 1
        while right > left && !colHasOpaque(right, minY: top, maxY: bottom) { right -= 1 }

        let trimmedW = right - left + 1
        let trimmedH = bottom - top + 1
        // 仅在真正裁掉明显空白且剩余内容有效时才裁剪，避免无意义拷贝。
        guard (width - trimmedW >= 4 || height - trimmedH >= 4),
              trimmedW >= 16, trimmedH >= 16 else {
            return image
        }
        let rect = CGRect(x: left, y: top, width: trimmedW, height: trimmedH)
        return image.cropping(to: rect) ?? image
    }

    static func alphaByteOffset(for image: CGImage) -> Int? {
        let info = image.alphaInfo
        let isFirst: Bool
        switch info {
        case .premultipliedFirst, .first:
            isFirst = true
        case .premultipliedLast, .last:
            isFirst = false
        case .none, .noneSkipFirst, .noneSkipLast, .alphaOnly:
            return nil
        @unknown default:
            return nil
        }
        let byteOrder = image.bitmapInfo.rawValue & CGBitmapInfo.byteOrderMask.rawValue
        let isLittle32 = byteOrder == CGBitmapInfo.byteOrder32Little.rawValue
        return (isFirst != isLittle32) ? 0 : 3
    }
}
