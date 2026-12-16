import AppKit
import CoreGraphics
import Foundation
@preconcurrency import ScreenCaptureKit
import WindowDeckCore

/// 窗口截图、确定性 LRU 缓存、按需刷新与滑动期避让。
@MainActor
final class ThumbnailService {
    private struct CacheEntry {
        let image: CGImage
        let capturedAt: Date
        let cost: Int
        var accessSeq: UInt64
    }

    /// 截图完成（窗口 ID, 新图）。
    var onUpdate: ((CGWindowID, CGImage) -> Void)?

    var isEnabled = false {
        didSet {
            if !isEnabled { clear() }
        }
    }

    var quality: ThumbnailQuality = .balanced {
        didSet {
            if quality != oldValue {
                evictIfNeeded(targetBytes: maxCacheBytes)
            }
        }
    }

    /// 超过该时间的缓存才在打开时刷新。
    var staleInterval: TimeInterval = 4

    /// 水平滑动或切桌面动画期间暂停新的 GPU 截图，避免与 WindowServer 抢合成资源。
    var isCaptureDeferred: Bool {
        isSwipePaused || Date() < pausedUntil
    }

    private var cache: [CGWindowID: CacheEntry] = [:]
    private var totalCacheBytes = 0
    private var accessSeq: UInt64 = 0
    private var failedAt: [CGWindowID: Date] = [:]
    private var scWindows: [CGWindowID: SCWindow] = [:]
    private var contentFetchedAt: Date?
    private var contentTask: Task<Void, Never>?
    private var inflight: Set<CGWindowID> = []
    private var isSwipePaused = false
    private var pausedUntil: Date = .distantPast
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private let maxConcurrent = 3
    private let failureCooldown: TimeInterval = 20

    /// 按清晰度动态分配缓存上限（避免 `high` 2560px 下 25+ 窗口反复淘汰重截），同时按物理内存封顶。
    private var maxCacheBytes: Int {
        let desiredMB: Int = switch quality {
        case .low: 180
        case .balanced: 360
        case .high: 640
        }
        let desired = desiredMB * 1024 * 1024
        let ramCap = max(200 * 1024 * 1024, Int(min(ProcessInfo.processInfo.physicalMemory / 24, UInt64(Int.max))))
        return min(desired, ramCap)
    }

    init() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let event = source.data
                if event.contains(.critical) {
                    self.clear()
                } else if event.contains(.warning) {
                    self.evictIfNeeded(targetBytes: self.maxCacheBytes / 3)
                }
            }
        }
        source.resume()
        memoryPressureSource = source
    }

    deinit {
        memoryPressureSource?.cancel()
    }

    func setSwipePaused(_ paused: Bool) {
        isSwipePaused = paused
        if !paused {
            // 手指抬起后留出短暂缓冲，等 macOS 切桌面回弹动画落地再恢复后台补截。
            deferCaptures(for: 0.35)
        }
    }

    func deferCaptures(for seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        if deadline > pausedUntil {
            pausedUntil = deadline
        }
    }

    func cached(_ id: CGWindowID) -> CGImage? {
        guard var entry = cache[id] else { return nil }
        accessSeq &+= 1
        entry.accessSeq = accessSeq
        cache[id] = entry
        return entry.image
    }

    func cachedEntry(_ id: CGWindowID) -> (image: CGImage, capturedAt: Date)? {
        guard var entry = cache[id] else { return nil }
        accessSeq &+= 1
        entry.accessSeq = accessSeq
        cache[id] = entry
        return (entry.image, entry.capturedAt)
    }

    /// 清理已关闭窗口的缓存与失败记录，防止僵尸条目挤占活跃窗口空间。
    func prune(keeping activeIDs: Set<CGWindowID>) {
        guard !activeIDs.isEmpty else { return }
        for id in Array(cache.keys) where !activeIDs.contains(id) {
            if let removed = cache.removeValue(forKey: id) {
                totalCacheBytes = max(0, totalCacheBytes - removed.cost)
            }
        }
        for id in Array(failedAt.keys) where !activeIDs.contains(id) {
            failedAt[id] = nil
        }
    }

    /// 轻量截取单窗口的小尺寸预览图（不写入主窗口缓存，供浏览器标签页预览压缩缓存使用）。
    func capturePreview(for window: WindowInfo, maxPixel: Double) async -> CGImage? {
        guard isEnabled, !isCaptureDeferred, PermissionService.isScreenRecordingGranted, !window.isMinimized else { return nil }
        await ensureContent(for: [window.id])
        guard !isCaptureDeferred else { return nil }
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let job = CaptureJob(id: window.id, frame: window.frame, scWindow: scWindows[window.id], scale: scale, maxPixel: maxPixel, trimEdges: true)
        return await Self.capture(job)
    }

    /// 按窗口 ID 直接截取小图（不写入窗口主缓存，供桌面壁纸窗口使用）。
    func captureWindowByID(_ windowID: CGWindowID, maxPixel: Double, trimEdges: Bool = false) async -> CGImage? {
        guard !isCaptureDeferred, PermissionService.isScreenRecordingGranted else { return nil }
        await ensureContent(for: [windowID])
        guard !isCaptureDeferred, let scWin = scWindows[windowID] else { return nil }
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let job = CaptureJob(id: windowID, frame: scWin.frame, scWindow: scWin, scale: scale, maxPixel: maxPixel, trimEdges: trimEdges)
        return await Self.capture(job)
    }

    /// 合并刷新可见卡片与顶部多桌面条预览窗口，统一进入单一有界并发队列，并在切桌面滑动期间自动暂停避让。
    func refresh(
        _ windows: [WindowInfo],
        extraIDs: [CGWindowID] = [],
        force: Bool = false,
        visibleMaxAge: TimeInterval? = nil,
        extraMaxAge: TimeInterval = 30,
        missingOnly: Bool = false,
        respectDeferral: Bool = true
    ) {
        guard isEnabled, PermissionService.isScreenRecordingGranted else { return }
        if respectDeferral, isCaptureDeferred { return }

        let now = Date()
        let visibleTTL = visibleMaxAge ?? staleInterval
        let visibleMaxPixel = quality.maxPixelDimension
        // 其他桌面与顶部预览条窗口封顶 1600px：切过去作牌堆卡仍为 2× Retina 锐利度，同时降低 ~65% 显存与截图耗时。
        let extraMaxPixel = min(quality.maxPixelDimension, 1600)

        var queued: [(id: CGWindowID, frame: CGRect?, maxPixel: Double)] = []
        var seen = Set<CGWindowID>()

        for w in windows where !w.isMinimized && w.id > 0 && seen.insert(w.id).inserted {
            guard !inflight.contains(w.id) else { continue }
            if !force {
                if let existing = cache[w.id] {
                    if missingOnly || now.timeIntervalSince(existing.capturedAt) <= visibleTTL {
                        continue
                    }
                } else if let failed = failedAt[w.id], now.timeIntervalSince(failed) < failureCooldown {
                    continue
                }
            }
            queued.append((w.id, w.frame, visibleMaxPixel))
        }

        for id in extraIDs where id > 0 && seen.insert(id).inserted {
            guard !inflight.contains(id) else { continue }
            if !force {
                if let existing = cache[id] {
                    if missingOnly || now.timeIntervalSince(existing.capturedAt) <= extraMaxAge {
                        continue
                    }
                } else if let failed = failedAt[id], now.timeIntervalSince(failed) < failureCooldown {
                    continue
                }
            }
            queued.append((id, nil, extraMaxPixel))
        }

        guard !queued.isEmpty else { return }
        for item in queued { inflight.insert(item.id) }

        Task { @MainActor in
            await self.ensureContent(for: queued.map(\.id))
            if respectDeferral, self.isCaptureDeferred {
                for item in queued { self.inflight.remove(item.id) }
                return
            }
            let scale = NSScreen.main?.backingScaleFactor ?? 2
            let jobs = queued.compactMap { item -> CaptureJob? in
                guard let scWin = self.scWindows[item.id] else {
                    self.inflight.remove(item.id)
                    return nil
                }
                return CaptureJob(
                    id: item.id,
                    frame: item.frame ?? scWin.frame,
                    scWindow: scWin,
                    scale: scale,
                    maxPixel: item.maxPixel,
                    trimEdges: true
                )
            }
            await withTaskGroup(of: (CGWindowID, CGImage?).self) { group in
                var next = 0
                while next < min(self.maxConcurrent, jobs.count) {
                    if respectDeferral, self.isCaptureDeferred { break }
                    let job = jobs[next]
                    group.addTask { (job.id, await Self.capture(job)) }
                    next += 1
                }
                while let (id, image) = await group.next() {
                    self.inflight.remove(id)
                    if let image {
                        self.failedAt[id] = nil
                        self.store(image, for: id)
                    } else {
                        self.failedAt[id] = Date()
                    }
                    if respectDeferral, self.isCaptureDeferred { continue }
                    if next < jobs.count {
                        let job = jobs[next]
                        group.addTask { (job.id, await Self.capture(job)) }
                        next += 1
                    }
                }
            }
            for item in queued { self.inflight.remove(item.id) }
        }
    }

    /// 为顶部多桌面条中不在常规可见卡片里的窗口 ID（如其他桌面或全屏窗口）补刷主缩略图缓存。
    func refreshWindowIDs(_ ids: [CGWindowID], force: Bool = false, maxAge: TimeInterval = 30, missingOnly: Bool = false) {
        refresh([], extraIDs: ids, force: force, extraMaxAge: maxAge, missingOnly: missingOnly)
    }

    /// 直接写入缓存（离屏预览用）。
    func inject(_ image: CGImage, for id: CGWindowID) {
        store(image, for: id, notify: false)
    }

    func clear() {
        cache.removeAll()
        totalCacheBytes = 0
        failedAt.removeAll()
        scWindows.removeAll()
        contentFetchedAt = nil
    }

    /// 窗口集合变化后调用，后台刷新 SCWindow 映射。
    func invalidateContent() {
        contentFetchedAt = nil
    }

    // MARK: 刷新

    /// 窗口失去焦点时按冷却时间预热截图（切桌面期间自动避让，且不重复强制重截刚刚截过的窗口）。
    func prewarm(_ window: WindowInfo) {
        guard !isCaptureDeferred else { return }
        refresh([window], force: false, visibleMaxAge: 8, respectDeferral: true)
    }

    private func store(_ image: CGImage, for id: CGWindowID, notify: Bool = true) {
        let cost = max(image.bytesPerRow * image.height, 1)
        if let old = cache[id] {
            totalCacheBytes = max(0, totalCacheBytes - old.cost)
        }
        accessSeq &+= 1
        cache[id] = CacheEntry(image: image, capturedAt: Date(), cost: cost, accessSeq: accessSeq)
        totalCacheBytes += cost
        evictIfNeeded(targetBytes: maxCacheBytes, protecting: id)
        if notify {
            onUpdate?(id, image)
        }
    }

    private func evictIfNeeded(targetBytes: Int, protecting protectedID: CGWindowID? = nil) {
        guard totalCacheBytes > targetBytes else { return }
        let ordered = cache
            .filter { $0.key != protectedID }
            .sorted { $0.value.accessSeq < $1.value.accessSeq }
        for (id, entry) in ordered {
            guard totalCacheBytes > targetBytes else { break }
            cache.removeValue(forKey: id)
            totalCacheBytes = max(0, totalCacheBytes - entry.cost)
        }
    }

    /// 维护 [CGWindowID: SCWindow]：缺少目标窗口或已过期时重新获取。
    private func ensureContent(for ids: [CGWindowID]) async {
        let fresh = contentFetchedAt.map { Date().timeIntervalSince($0) < 15 } ?? false
        if fresh, ids.allSatisfy({ scWindows[$0] != nil }) { return }
        if let contentTask {
            await contentTask.value
            if ids.allSatisfy({ scWindows[$0] != nil }) { return }
        }
        let task = Task { @MainActor in
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                var map: [CGWindowID: SCWindow] = [:]
                for window in content.windows { map[window.windowID] = window }
                self.scWindows = map
                self.contentFetchedAt = Date()
            } catch {
                Log.capture.error("SCShareableContent failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        contentTask = task
        await task.value
        contentTask = nil
    }

    /// SCWindow 是系统给出的不可变快照，跨任务传递是安全的。
    private struct CaptureJob: @unchecked Sendable {
        let id: CGWindowID
        let frame: CGRect
        let scWindow: SCWindow?
        let scale: CGFloat
        let maxPixel: Double
        let trimEdges: Bool
    }

    private nonisolated static func capture(_ job: CaptureJob) async -> CGImage? {
        guard let window = job.scWindow else { return nil }
        let size = window.frame.size.width > 0 ? window.frame.size : job.frame.size
        guard size.width > 0, size.height > 0 else { return nil }
        var pixelW = size.width * job.scale
        var pixelH = size.height * job.scale
        let longest = max(pixelW, pixelH)
        if longest > job.maxPixel {
            let k = job.maxPixel / longest
            pixelW *= k
            pixelH *= k
        }
        let config = SCStreamConfiguration()
        config.width = max(Int(pixelW.rounded()), 1)
        config.height = max(Int(pixelH.rounded()), 1)
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.scalesToFit = true
        // 以 Retina 原始分辨率采样后再缩到目标尺寸，避免先按 1x 采样再放大。
        config.captureResolution = .best
        let filter = SCContentFilter(desktopIndependentWindow: window)
        do {
            let raw = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            return job.trimEdges ? ThumbnailLayout.trimTransparentEdges(raw) : raw
        } catch {
            Log.capture.debug("capture \(window.windowID) failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }
}
