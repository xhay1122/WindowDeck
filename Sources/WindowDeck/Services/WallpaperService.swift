import AppKit
import CoreGraphics
import Foundation
import ImageIO
import WindowDeckCore

/// 按显示器与桌面（Space）异步加载并缓存壁纸缩略图，供顶部多桌面条实时展示桌面背景。
///
/// 优先使用每桌面独立壁纸截图（需要屏幕录制权限，可区分不同桌面的壁纸及动态壁纸）；
/// 未授权或尚未截图时回退到 `NSWorkspace.desktopImageURL(for:)` 的低分辨率降采样缓存（不需要屏幕录制权限）。
@MainActor
final class WallpaperService {
    private struct FileEntry {
        let url: URL
        let mtime: Date?
        let image: CGImage?
        let checkedAt: Date
    }

    private struct SpaceEntry {
        let image: CGImage?
        let capturedAt: Date
    }

    /// 壁纸加载或刷新完成时通知覆盖层更新。
    var onUpdate: (() -> Void)?

    private var fileCache: [CGDirectDisplayID: FileEntry] = [:]
    private var spaceCache: [UInt64: SpaceEntry] = [:]
    private var activeSpaceFileCache: [UInt64: CGImage] = [:]
    private var inflightFiles: Set<CGDirectDisplayID> = []
    private var inflightSpaces: Set<UInt64> = []
    private var discoveringWallpapers = false
    private let loaderQueue = DispatchQueue(label: "com.windowdeck.wallpaper", qos: .utility)

    /// 桌面壁纸缓存有效期（壁纸变更频率极低）。
    private let captureTTL: TimeInterval = 60
    private let failureRetryTTL: TimeInterval = 20
    private let fileCheckTTL: TimeInterval = 30
    private let maxThumbnailPixel = 480

    /// 同步读取缓存壁纸：优先每桌面专属缓存 → 当前桌面文件记录 → 同显示器当前壁纸文件缓存。
    func cachedWallpaper(for spaceID: UInt64, screen: NSScreen) -> CGImage? {
        if let image = spaceCache[spaceID]?.image {
            return image
        }
        if let remembered = activeSpaceFileCache[spaceID] {
            return remembered
        }
        if let did = screen.displayID, let image = fileCache[did]?.image {
            return image
        }
        return nil
    }

    /// 直接注入指定桌面的壁纸图像（离屏预览使用）。
    func inject(_ image: CGImage, forSpace spaceID: UInt64) {
        spaceCache[spaceID] = SpaceEntry(image: image, capturedAt: .distantFuture)
    }

    /// 刷新当前所有显示器的壁纸文件缓存，并按需在后台截取各桌面壁纸窗口。
    func refresh(spaces: [SpaceInfo], screens: [NSScreen], thumbnails: ThumbnailService, capturePerSpace: Bool) {
        for screen in screens {
            refreshDesktopFile(for: screen, spaces: spaces)
        }
        guard capturePerSpace, PermissionService.isScreenRecordingGranted else { return }
        refreshWallpaperWindows(for: spaces, thumbnails: thumbnails)
    }

    func invalidate() {
        spaceCache.removeAll()
        fileCache.removeAll()
        activeSpaceFileCache.removeAll()
    }

    // MARK: 文件壁纸（无需屏幕录制权限）

    private func refreshDesktopFile(for screen: NSScreen, spaces: [SpaceInfo]) {
        guard let did = screen.displayID else { return }
        let now = Date()
        let activeSpaceID = activeSpaceID(for: screen, in: spaces)

        // 节流主线程 desktopImageURL XPC 查询，并缓存无权限/不可读壁纸文件的结果，避免反复重试。
        if let existing = fileCache[did], now.timeIntervalSince(existing.checkedAt) < fileCheckTTL {
            if let image = existing.image, let activeSpaceID {
                activeSpaceFileCache[activeSpaceID] = image
            }
            return
        }
        guard !inflightFiles.contains(did) else { return }
        guard let url = NSWorkspace.shared.desktopImageURL(for: screen) else { return }
        let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate

        if let existing = fileCache[did], existing.url == url, existing.mtime == mtime {
            fileCache[did] = FileEntry(url: url, mtime: mtime, image: existing.image, checkedAt: now)
            if let image = existing.image, let activeSpaceID {
                activeSpaceFileCache[activeSpaceID] = image
            }
            return
        }
        inflightFiles.insert(did)

        let maxPixel = maxThumbnailPixel
        loaderQueue.async { [weak self] in
            let loaded = Self.loadDownsampledImage(at: url, maxPixel: maxPixel)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.inflightFiles.remove(did)
                    self.fileCache[did] = FileEntry(url: url, mtime: mtime, image: loaded, checkedAt: Date())
                    guard let loaded else { return }
                    if let activeSpaceID {
                        self.activeSpaceFileCache[activeSpaceID] = loaded
                    }
                    self.onUpdate?()
                }
            }
        }
    }

    private func activeSpaceID(for screen: NSScreen, in spaces: [SpaceInfo]) -> UInt64? {
        if let uuid = screen.displayUUID,
           let matched = spaces.first(where: { $0.isCurrent && $0.displayUUID.caseInsensitiveCompare(uuid) == .orderedSame }) {
            return matched.id
        }
        return spaces.first(where: { $0.isCurrent && $0.displayUUID == "Main" })?.id
    }

    private nonisolated static func loadDownsampledImage(at url: URL, maxPixel: Int) -> CGImage? {
        // 仅尝试直接解码静态图片（JPEG / PNG / HEIC 等），目录或视频壁纸交由窗口截图路径处理。
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            return nil
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    // MARK: 每桌面壁纸窗口截图（区分不同桌面壁纸 / 动态壁纸）

    private func refreshWallpaperWindows(for spaces: [SpaceInfo], thumbnails: ThumbnailService) {
        guard !discoveringWallpapers else { return }
        let now = Date()
        let staleDesktopSpaceIDs = spaces.compactMap { space -> UInt64? in
            guard space.kind == .desktop, !inflightSpaces.contains(space.id) else { return nil }
            if let entry = spaceCache[space.id] {
                let ttl = entry.image != nil ? captureTTL : failureRetryTTL
                if now.timeIntervalSince(entry.capturedAt) < ttl { return nil }
            }
            return space.id
        }
        guard !staleDesktopSpaceIDs.isEmpty else { return }

        discoveringWallpapers = true
        let maxPixel = Double(maxThumbnailPixel)
        loaderQueue.async { [weak self] in
            let wallpaperWindowBySpace = Self.discoverWallpaperWindowIDs(for: staleDesktopSpaceIDs)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.discoveringWallpapers = false
                    let checkedAt = Date()
                    for spaceID in staleDesktopSpaceIDs where wallpaperWindowBySpace[spaceID] == nil {
                        if self.spaceCache[spaceID]?.image == nil {
                            self.spaceCache[spaceID] = SpaceEntry(image: nil, capturedAt: checkedAt)
                        }
                    }
                    for (spaceID, windowID) in wallpaperWindowBySpace {
                        guard !self.inflightSpaces.contains(spaceID) else { continue }
                        self.inflightSpaces.insert(spaceID)
                        Task { @MainActor [weak self] in
                            let image = await thumbnails.captureWindowByID(windowID, maxPixel: maxPixel)
                            guard let self else { return }
                            self.inflightSpaces.remove(spaceID)
                            if let image {
                                self.spaceCache[spaceID] = SpaceEntry(image: image, capturedAt: Date())
                                self.onUpdate?()
                            } else if self.spaceCache[spaceID]?.image == nil {
                                self.spaceCache[spaceID] = SpaceEntry(image: nil, capturedAt: Date())
                            }
                        }
                    }
                }
            }
        }
    }

    /// 找出每个普通桌面对应的 WindowManager / Dock 壁纸窗口 ID（后台线程执行，避免主线程 CGWindowList / SkyLight IPC）。
    private nonisolated static func discoverWallpaperWindowIDs(for spaceIDs: [UInt64]) -> [UInt64: CGWindowID] {
        guard let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else {
            return [:]
        }
        var wallpaperCandidates = Set<CGWindowID>()
        for info in list {
            guard let id = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value else { continue }
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            // macOS 壁纸窗口位于极低层级（约 -2147483624），归属 WindowManager 或 Dock。
            guard layer < -1_000_000 else { continue }
            let owner = (info[kCGWindowOwnerName as String] as? String) ?? ""
            let name = (info[kCGWindowName as String] as? String) ?? ""
            if owner == "WindowManager" || owner == "Dock" || name.localizedCaseInsensitiveContains("Wallpaper") || name.localizedCaseInsensitiveContains("Desktop Picture") {
                wallpaperCandidates.insert(id)
            }
        }
        guard !wallpaperCandidates.isEmpty else { return [:] }

        var result: [UInt64: CGWindowID] = [:]
        for spaceID in spaceIDs {
            let ids = SkyLight.windowIDs(inSpace: spaceID)
            if let match = ids.first(where: { wallpaperCandidates.contains($0) }) {
                result[spaceID] = match
            }
        }
        return result
    }
}
