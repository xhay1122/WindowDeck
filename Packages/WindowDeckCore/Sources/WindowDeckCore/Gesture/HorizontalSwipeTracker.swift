import CoreGraphics
import Foundation

/// 水平多指滑动手势的实时状态（仅用于被动感知系统桌面切换手势，不拦截系统事件）。
public enum HorizontalSwipeEvent: Sendable, Equatable {
    case began(deltaX: Double)
    case changed(deltaX: Double)
    case ended(deltaX: Double, velocityX: Double)
}

public struct HorizontalSwipeTrackerConfig: Sendable, Equatable {
    /// 允许触发系统切换桌面的手指数集合（默认 3 指或 4 指）。
    public var allowedFingerCounts: Set<Int> = [3, 4]
    /// 进入水平滑动锁定所需的最小水平位移（归一化触控板宽度，约 2mm 即响应，零死区感）。
    public var activationThreshold: Double = 0.014
    /// 水平 / 纵向位移比：确保三指上下滑打开牌堆不会误判为水平切换桌面。
    public var directionRatio: Double = 1.5
    /// 纵向位移超过此值且占主导时锁定忽略，直到全部手指抬起。
    public var verticalCancelThreshold: Double = 0.028

    public init(
        allowedFingerCounts: Set<Int> = [3, 4],
        activationThreshold: Double = 0.014,
        directionRatio: Double = 1.5,
        verticalCancelThreshold: Double = 0.028
    ) {
        self.allowedFingerCounts = allowedFingerCounts
        self.activationThreshold = activationThreshold
        self.directionRatio = directionRatio
        self.verticalCancelThreshold = verticalCancelThreshold
    }
}

/// 被动识别 3/4 指水平切换桌面手势（值类型、无锁，由调用方保证串行调用）。
public struct HorizontalSwipeTracker: Sendable {
    private enum State: Sendable, Equatable {
        case idle
        case candidate(fingers: Int, startX: Double, startY: Double, lastX: Double, lastTime: Double, velocityX: Double)
        case active(fingers: Int, startX: Double, lastX: Double, lastTime: Double, velocityX: Double)
        /// 手指数变化或已判定为纵向手势：等待全部手指抬起再复位。
        case cooldown
    }

    public var config: HorizontalSwipeTrackerConfig
    private var state: State = .idle

    public var isActive: Bool {
        if case .active = state { return true }
        return false
    }

    public init(config: HorizontalSwipeTrackerConfig = HorizontalSwipeTrackerConfig()) {
        self.config = config
    }

    public mutating func reset() {
        state = .idle
    }

    /// 处理一帧触控数据；仅在水平滑动开始、持续更新或结束时返回事件。
    public mutating func process(_ frame: TouchFrame) -> HorizontalSwipeEvent? {
        let count = frame.touches.count

        switch state {
        case .cooldown:
            if count == 0 { state = .idle }
            return nil

        case .idle:
            guard !config.allowedFingerCounts.isEmpty else { return nil }
            if config.allowedFingerCounts.contains(count) {
                let c = centroid(frame.touches)
                state = .candidate(
                    fingers: count,
                    startX: c.x,
                    startY: c.y,
                    lastX: c.x,
                    lastTime: frame.timestamp,
                    velocityX: 0
                )
            } else if let maxAllowed = config.allowedFingerCounts.max(), count > maxAllowed {
                state = .cooldown
            }
            return nil

        case let .candidate(fingers, startX, startY, lastX, lastTime, velocityX):
            guard count == fingers else {
                state = count == 0 ? .idle : .cooldown
                return nil
            }
            let c = centroid(frame.touches)
            let dx = c.x - startX
            let dy = c.y - startY
            let v = blendedVelocity(currentX: c.x, lastX: lastX, dt: frame.timestamp - lastTime, previous: velocityX)

            if abs(dy) >= config.verticalCancelThreshold && abs(dy) > abs(dx) {
                state = .cooldown
                return nil
            }
            if abs(dx) >= config.activationThreshold && abs(dx) >= config.directionRatio * abs(dy) {
                state = .active(fingers: fingers, startX: startX, lastX: c.x, lastTime: frame.timestamp, velocityX: v)
                return .began(deltaX: dx)
            }
            state = .candidate(
                fingers: fingers,
                startX: startX,
                startY: startY,
                lastX: c.x,
                lastTime: frame.timestamp,
                velocityX: v
            )
            return nil

        case let .active(fingers, startX, lastX, lastTime, velocityX):
            guard count == fingers else {
                let finalDX = lastX - startX
                state = count == 0 ? .idle : .cooldown
                return .ended(deltaX: finalDX, velocityX: velocityX)
            }
            let c = centroid(frame.touches)
            let dx = c.x - startX
            let v = blendedVelocity(currentX: c.x, lastX: lastX, dt: frame.timestamp - lastTime, previous: velocityX)
            state = .active(fingers: fingers, startX: startX, lastX: c.x, lastTime: frame.timestamp, velocityX: v)
            return .changed(deltaX: dx)
        }
    }

    private func blendedVelocity(currentX: Double, lastX: Double, dt: Double, previous: Double) -> Double {
        guard dt > 0 else { return previous }
        let instant = (currentX - lastX) / dt
        return previous == 0 ? instant : previous * 0.45 + instant * 0.55
    }

    private func centroid(_ touches: [TouchPoint]) -> (x: Double, y: Double) {
        guard !touches.isEmpty else { return (0, 0) }
        let n = Double(touches.count)
        let x = touches.reduce(0.0) { $0 + Double($1.x) } / n
        let y = touches.reduce(0.0) { $0 + Double($1.y) } / n
        return (x, y)
    }
}

/// 牌堆覆盖层 1:1 轮播切换桌面的物理映射、橡皮筋边界、惯性提交与方向计算（纯数学，便于单元测试）。
public enum HorizontalSwipePhysics {
    /// 相邻两个桌面页之间的视觉间隙（pt），贴近原生调度中心/桌面切换黑缝。
    public static let pageGap: CGFloat = 48
    /// 触控板归一化位移到屏幕宽度的 1:1 增益（滑过约 55% 触控板即走完一整屏）。
    public static let trackpadGain: CGFloat = 1.75

    /// 单页步进距离（屏宽 + 页间距）。
    public static func pageStride(for containerWidth: CGFloat) -> CGFloat {
        max(containerWidth, 1) + pageGap
    }

    /// 1:1 轮播跟手位移（pt）：
    /// - 存在相邻桌面时 1:1 线性跟手直至走满一页，超出单页后柔和阻尼；
    /// - 处于首/末桌面边界时提供经典渐近橡皮筋回弹。
    public static func carouselOffset(
        deltaX: Double,
        baseOffset: CGFloat = 0,
        containerWidth: CGFloat,
        hasPreviousSpace: Bool,
        hasNextSpace: Bool
    ) -> CGFloat {
        guard containerWidth > 0, deltaX.isFinite else { return baseOffset }
        let stride = pageStride(for: containerWidth)
        let raw = baseOffset + CGFloat(deltaX) * containerWidth * trackpadGain
        let minOffset: CGFloat = hasNextSpace ? -stride : 0
        let maxOffset: CGFloat = hasPreviousSpace ? stride : 0

        if raw < minOffset {
            let excess = raw - minOffset
            let limit = containerWidth * 0.16
            return minOffset + rubberBand(excess, limit: limit)
        }
        if raw > maxOffset {
            let excess = raw - maxOffset
            let limit = containerWidth * 0.16
            return maxOffset + rubberBand(excess, limit: limit)
        }
        return raw
    }

    /// 抬指时根据当前偏移与离手速度预测是否提交切换到左/右相邻桌面：
    /// 返回 `+1`（切向右侧桌面，画布落到 `-stride`）、`-1`（切向左侧桌面，画布落到 `+stride`）、`0`（回弹原桌面 `0`）。
    public static func commitDirection(
        currentOffset: CGFloat,
        velocityX: Double,
        containerWidth: CGFloat,
        hasPreviousSpace: Bool,
        hasNextSpace: Bool
    ) -> Int {
        guard containerWidth > 0 else { return 0 }
        let stride = pageStride(for: containerWidth)
        let velocityPts = CGFloat(velocityX.isFinite ? velocityX : 0) * containerWidth * trackpadGain
        // 结合当前位置与约 180ms 惯性外推，既支持慢拖过半也支持短距轻扫。
        let projected = currentOffset + velocityPts * 0.18

        // 向左拖（负偏移）→ 切向右侧桌面（+1）；若正在快速向右回拉则尊重回拉惯性。
        if hasNextSpace, currentOffset < -stride * 0.03 {
            let reversingRight = velocityPts >= containerWidth * 0.35
            if reversingRight {
                if projected <= -stride * 0.55 { return 1 }
            } else if currentOffset <= -stride * 0.30 || (projected <= -stride * 0.42 && velocityPts <= -containerWidth * 0.35) {
                return 1
            }
        }
        // 向右拖（正偏移）→ 切向左侧桌面（-1）；若正在快速向左回拉则尊重回拉惯性。
        if hasPreviousSpace, currentOffset > stride * 0.03 {
            let reversingLeft = velocityPts <= -containerWidth * 0.35
            if reversingLeft {
                if projected >= stride * 0.55 { return -1 }
            } else if currentOffset >= stride * 0.30 || (projected >= stride * 0.42 && velocityPts >= containerWidth * 0.35) {
                return -1
            }
        }
        return 0
    }

    /// 将离手速度（归一化/秒）换算为 `CASpringAnimation.initialVelocity`（相对剩余位移的归一化速率）。
    public static func springInitialVelocity(
        velocityX: Double,
        fromOffset: CGFloat,
        toOffset: CGFloat,
        containerWidth: CGFloat
    ) -> CGFloat {
        let distance = toOffset - fromOffset
        guard abs(distance) > 1, containerWidth > 0, velocityX.isFinite else { return 0 }
        let velocityPts = CGFloat(velocityX) * containerWidth * trackpadGain
        let normalized = velocityPts / distance
        return min(max(normalized, -6), 10)
    }

    private static func rubberBand(_ excess: CGFloat, limit: CGFloat) -> CGFloat {
        guard limit > 0 else { return 0 }
        let scaled = excess * 0.45
        return scaled / (1 + abs(scaled) / limit)
    }

    /// 计算桌面切换方向：`+1` 表示切向右侧桌面（新内容从右滑入），`-1` 表示切向左侧桌面（新内容从左滑入），`0` 表示无方向。
    public static func slideDirection(
        fromSpaceID: UInt64?,
        toSpaceID: UInt64?,
        in spaces: [SpaceInfo]
    ) -> Int {
        guard let fromSpaceID, let toSpaceID, fromSpaceID != toSpaceID,
              let oldIndex = spaces.firstIndex(where: { $0.id == fromSpaceID }),
              let newIndex = spaces.firstIndex(where: { $0.id == toSpaceID }) else {
            return 0
        }
        return newIndex > oldIndex ? 1 : -1
    }
}
