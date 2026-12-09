import CoreGraphics
import Foundation

/// WindowServer（`CGWindowListCopyWindowInfo`）中单个窗口的实时状态摘要。
public struct SystemWindowState: Equatable, Sendable {
    public let id: CGWindowID
    public let pid: pid_t
    public let layer: Int
    public let alpha: Double
    public let isOnscreen: Bool
    /// 窗口所在的 Space ID；为空表示未获取或不受 Space 管理。
    public let spaceIDs: Set<UInt64>

    public init(
        id: CGWindowID,
        pid: pid_t,
        layer: Int = 0,
        alpha: Double = 1,
        isOnscreen: Bool = true,
        spaceIDs: Set<UInt64> = []
    ) {
        self.id = id
        self.pid = pid
        self.layer = layer
        self.alpha = alpha
        self.isOnscreen = isOnscreen
        self.spaceIDs = spaceIDs
    }
}

/// 核对内存缓存窗口与 WindowServer 实时状态，识别已关闭或已隐藏的幽灵窗口。
public enum WindowReconciler {
    public struct Result: Equatable, Sendable {
        public let keepIDs: Set<CGWindowID>
        public let needsAXRefresh: Bool
    }

    public static func reconcile(
        windows: [WindowInfo],
        pid: pid_t,
        isHidden: Bool,
        isUnresponsive: Bool,
        systemWindows: [CGWindowID: SystemWindowState],
        currentSpaces: Set<UInt64>
    ) -> Result {
        guard pid > 0 else {
            return Result(keepIDs: [], needsAXRefresh: false)
        }
        var keep = Set<CGWindowID>()
        var needsAXRefresh = false

        for window in windows {
            guard window.pid == pid else { continue }
            guard let sys = systemWindows[window.id] else {
                if isUnresponsive || !window.capabilities.contains(.focus) {
                    continue
                }
                // 正常响应的窗口若在 WindowServer 中已消失，留给 AX 再确认一次。
                needsAXRefresh = true
                keep.insert(window.id)
                continue
            }

            guard sys.pid == pid, sys.layer == 0, sys.alpha > 0 else {
                continue
            }

            // 无响应应用（如关闭引导窗后挂起的辅助进程）如果在当前桌面已不可见且非最小化/非隐藏，视为已收起/销毁的幽灵窗口。
            if isUnresponsive, !isHidden, !window.isMinimized, !sys.isOnscreen {
                if !sys.spaceIDs.isEmpty, !currentSpaces.isEmpty {
                    if !sys.spaceIDs.isDisjoint(with: currentSpaces) {
                        continue
                    }
                } else if window.isOnCurrentSpace {
                    continue
                }
            }

            keep.insert(window.id)
        }

        return Result(keepIDs: keep, needsAXRefresh: needsAXRefresh)
    }
}
