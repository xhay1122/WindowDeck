import Foundation

/// 启动时探测私有能力，UI 据此降级。
struct CapabilityRegistry: Sendable {
    struct Item: Identifiable, Sendable {
        var id: String { name }
        let name: String
        let available: Bool
        let fallback: String
    }

    let windowID: Bool
    let spaces: Bool
    let preciseFocus: Bool

    static func probe() -> CapabilityRegistry {
        CapabilityRegistry(
            windowID: AXPrivate.getWindowFn != nil,
            spaces: SkyLight.connection != nil && SkyLight.copyManagedDisplaySpacesFn != nil && SkyLight.copySpacesForWindowsFn != nil,
            preciseFocus: SkyLight.supportsPreciseFocus
        )
    }

    var items: [Item] {
        [
            Item(name: String(localized: "窗口 ID（_AXUIElementGetWindow）"), available: windowID, fallback: String(localized: "无法识别窗口，基本功能不可用")),
            Item(name: String(localized: "当前桌面（Space）识别（SkyLight）"), available: spaces, fallback: String(localized: "无法精确过滤其他桌面的窗口")),
            Item(name: String(localized: "精确聚焦（SkyLight）"), available: preciseFocus, fallback: String(localized: "使用 AX 置前 + 抬升窗口")),
        ]
    }
}
