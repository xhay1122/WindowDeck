import Foundation

public enum ThumbnailQuality: String, Codable, Sendable, CaseIterable {
    case low, balanced, high

    /// 缩略图最长边像素上限（实际取 min(窗口原始像素, 上限)）。
    /// Retina 下 Deck 卡片最宽约 1120px，Exposé 卡片可接近窗口原尺寸，上限过低会被放大显示而发糊。
    public var maxPixelDimension: Double {
        switch self {
        case .low: 960
        case .balanced: 1600
        case .high: 2560
        }
    }
}

public enum TrafficLightVisibility: String, Codable, Sendable, CaseIterable {
    case onHover, always, never
}

public enum GreenAction: String, Codable, Sendable, CaseIterable {
    case fullscreen, zoom
}

public enum CloseConfirmation: String, Codable, Sendable, CaseIterable {
    /// 直接关闭（与系统一致）。
    case none
    /// 按住 Option 才执行。
    case optionKey
    /// 再点一次确认。
    case clickTwice
}

public enum ReduceMotionMode: String, Codable, Sendable, CaseIterable {
    case system, on, off
}

/// 界面主题：设置窗口与覆盖层共用。
public enum AppTheme: String, Codable, Sendable, CaseIterable {
    /// 跟随系统的浅色 / 深色外观。
    case system, light, dark
}

/// 覆盖层（牌堆 / 当前应用）主题，可独立于应用主题。
public enum OverlayTheme: String, Codable, Sendable, CaseIterable {
    /// 与应用主题一致。
    case followApp, light, dark
}

public enum MultiDisplayMode: String, Codable, Sendable, CaseIterable {
    /// 每块屏幕显示本屏的窗口（与系统一致）。
    case perScreen
    /// 全部集中到鼠标所在的屏幕。
    case allOnMouseScreen
}

/// 桌面悬浮球的多屏策略。
public enum FloatingWheelMultiDisplayMode: String, Codable, Sendable, CaseIterable {
    /// 单个可跨屏拖动的悬浮球，显示当前所在屏幕的应用。
    case singleDraggable
    /// 每块屏幕各显示一个独立悬浮球，各自显示本屏应用。
    case perScreen
}

/// 悬浮球在所属屏幕 visibleFrame 内的归一化中心位置（0…1）。
public struct FloatingWheelPosition: Codable, Sendable, Equatable {
    public var normalizedX: Double
    public var normalizedY: Double

    public init(normalizedX: Double = 0.96, normalizedY: Double = 0.5) {
        self.normalizedX = min(max(normalizedX, 0), 1)
        self.normalizedY = min(max(normalizedY, 0), 1)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = FloatingWheelPosition()
        normalizedX = min(max(c.value(.normalizedX, default: d.normalizedX), 0), 1)
        normalizedY = min(max(c.value(.normalizedY, default: d.normalizedY), 0), 1)
    }
}

public struct FloatingWheelSettings: Codable, Sendable, Equatable {
    public static let idleOpacityRange: ClosedRange<Double> = 0.15...1.0
    public static let maxItemsRange: ClosedRange<Int> = 4...12

    public var enabled: Bool = true
    public var multiDisplay: FloatingWheelMultiDisplayMode = .singleDraggable
    /// 闲置状态的不透明度。
    public var idleOpacity: Double = 0.42
    /// 对有多个窗口的应用，悬停图标时展开窗口列表以选择具体窗口；关闭时点击直接聚焦最近窗口。
    public var expandMultiWindowApps: Bool = true
    /// 转盘单页最多展示的应用数量，超出可通过滚轮翻页。
    public var maxItems: Int = 8
    /// 单球模式下最近所在的显示器 ID（CGDirectDisplayID）。
    public var singleDisplayID: UInt32?
    /// 单球模式的位置。
    public var singlePosition: FloatingWheelPosition?
    /// 每屏独立模式下，按显示器 ID 字符串保存的位置。
    public var positionsByDisplayID: [String: FloatingWheelPosition] = [:]

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = FloatingWheelSettings()
        enabled = c.value(.enabled, default: d.enabled)
        multiDisplay = c.value(.multiDisplay, default: d.multiDisplay)
        idleOpacity = min(max(c.value(.idleOpacity, default: d.idleOpacity), Self.idleOpacityRange.lowerBound), Self.idleOpacityRange.upperBound)
        expandMultiWindowApps = c.value(.expandMultiWindowApps, default: d.expandMultiWindowApps)
        maxItems = min(max(c.value(.maxItems, default: d.maxItems), Self.maxItemsRange.lowerBound), Self.maxItemsRange.upperBound)
        singleDisplayID = c.value(.singleDisplayID, default: d.singleDisplayID)
        singlePosition = c.value(.singlePosition, default: d.singlePosition)
        positionsByDisplayID = c.value(.positionsByDisplayID, default: d.positionsByDisplayID)
    }
}

/// 快捷键：Carbon 虚拟键码 + Carbon 修饰键掩码。
public struct KeyCombo: Codable, Sendable, Hashable {
    public var keyCode: UInt32
    public var carbonModifiers: UInt32

    public init(keyCode: UInt32, carbonModifiers: UInt32) {
        self.keyCode = keyCode
        self.carbonModifiers = carbonModifiers
    }
}

public struct GestureSettings: Codable, Sendable, Equatable {
    public var enabled: Bool = true
    /// 3 或 4。
    public var fingers: Int = 3
    /// 0…1，越大越灵敏。
    public var sensitivity: Double = 0.5

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = GestureSettings()
        enabled = c.value(.enabled, default: d.enabled)
        fingers = c.value(.fingers, default: d.fingers) == 4 ? 4 : 3
        sensitivity = min(max(c.value(.sensitivity, default: d.sensitivity), 0), 1)
    }

    /// 灵敏度映射到位移阈值：0 → 0.18，1 → 0.06。
    public var distanceThreshold: Double { 0.18 - 0.12 * sensitivity }
}

public struct HotkeySettings: Codable, Sendable, Equatable {
    /// 默认不配置。
    public var deck: KeyCombo?
    public var expose: KeyCombo?

    public init(deck: KeyCombo? = nil, expose: KeyCombo? = nil) {
        self.deck = deck
        self.expose = expose
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deck = c.value(.deck, default: nil)
        expose = c.value(.expose, default: nil)
    }
}

/// 牌堆中竖屏 / 异形窗口的缩略图与卡片比例适配方式。
public enum DeckAspectMode: String, Codable, Sendable, CaseIterable {
    /// 保持卡片外框统一，比例悬殊的窗口在卡片内居中完整显示（不裁切）。
    case smartFit
    /// 按窗口真实比例调整卡片宽高（竖屏 / 窄窗向上借用单元格富余空间，行底线对齐）。
    case adaptiveCard
    /// 保持卡片外框统一，所有窗口始终从顶部裁切填满卡片。
    case fillTop
}

/// 点击顶部多桌面缩略图时的行为。
public enum SpaceClickAction: String, Codable, Sendable, CaseIterable {
    /// 直接切换到目标桌面并收起覆盖层（悬停可点筛选按钮或按 ⌥+点击 / ⌥+1-9 筛选）。
    case switchSpace
    /// 首次点击在下方筛选展示该桌面的窗口，再次点击切换到目标桌面。
    case filterThenSwitch
}

public struct DeckSettings: Codable, Sendable, Equatable {
    public static let contentPeekRange: ClosedRange<Double> = 0...120
    public static let maxStackDepthRange: ClosedRange<Int> = 1...8

    /// 后层卡片露出的窗口内容高度（不含标题区）。
    public var contentPeek: Double = 36
    public var maxStackDepth: Int = 5
    public var showAppsWithoutWindows: Bool = false
    /// 悬停牌堆后展开。
    public var expandOnHover: Bool = true
    /// 竖屏与异形窗口的展示方式。
    public var aspectMode: DeckAspectMode = .smartFit
    /// 在牌堆顶部常驻显示类似系统调度中心的多桌面条（含新建桌面入口）。
    public var showSpacesBar: Bool = true
    /// 打开牌堆视图时默认展示的桌面范围（默认仅当前桌面，贴近系统调度中心）。
    public var defaultSpaceScope: DeckSpaceScope = .currentSpace
    /// 点击顶部桌面缩略图时的行为。
    public var spaceClickAction: SpaceClickAction = .switchSpace

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = DeckSettings()
        contentPeek = min(max(c.value(.contentPeek, default: d.contentPeek), Self.contentPeekRange.lowerBound), Self.contentPeekRange.upperBound)
        maxStackDepth = min(max(c.value(.maxStackDepth, default: d.maxStackDepth), Self.maxStackDepthRange.lowerBound), Self.maxStackDepthRange.upperBound)
        showAppsWithoutWindows = c.value(.showAppsWithoutWindows, default: d.showAppsWithoutWindows)
        expandOnHover = c.value(.expandOnHover, default: d.expandOnHover)
        aspectMode = c.value(.aspectMode, default: d.aspectMode)
        showSpacesBar = c.value(.showSpacesBar, default: d.showSpacesBar)
        defaultSpaceScope = c.value(.defaultSpaceScope, default: d.defaultSpaceScope)
        spaceClickAction = c.value(.spaceClickAction, default: d.spaceClickAction)
    }
}

/// 浏览器标签页视图的分组方式。
public enum BrowserTabGrouping: String, Codable, Sendable, CaseIterable {
    case domain, window
}

public struct ExposeSettings: Codable, Sendable, Equatable {
    public var showMinimizedStrip: Bool = true
    public var groupOtherSpaces: Bool = false
    /// 当前应用是受支持的浏览器（Chrome）时，默认显示标签页而不是窗口（通过 Apple Events 读取，需要"自动化"权限）。
    public var showBrowserTabs: Bool = true
    /// 标签页视图中包含无痕窗口。
    public var includeIncognitoTabs: Bool = false
    public var tabGrouping: BrowserTabGrouping = .domain

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ExposeSettings()
        showMinimizedStrip = c.value(.showMinimizedStrip, default: d.showMinimizedStrip)
        groupOtherSpaces = c.value(.groupOtherSpaces, default: d.groupOtherSpaces)
        showBrowserTabs = c.value(.showBrowserTabs, default: d.showBrowserTabs)
        includeIncognitoTabs = c.value(.includeIncognitoTabs, default: d.includeIncognitoTabs)
        tabGrouping = c.value(.tabGrouping, default: d.tabGrouping)
    }
}

public struct TrafficLightSettings: Codable, Sendable, Equatable {
    public var visibility: TrafficLightVisibility = .onHover
    public var showClose = true
    public var showMinimize = true
    public var showGreen = true
    public var greenAction: GreenAction = .fullscreen
    public var closeConfirmation: CloseConfirmation = .none

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = TrafficLightSettings()
        visibility = c.value(.visibility, default: d.visibility)
        showClose = c.value(.showClose, default: d.showClose)
        showMinimize = c.value(.showMinimize, default: d.showMinimize)
        showGreen = c.value(.showGreen, default: d.showGreen)
        greenAction = c.value(.greenAction, default: d.greenAction)
        closeConfirmation = c.value(.closeConfirmation, default: d.closeConfirmation)
    }
}

public struct AppearanceSettings: Codable, Sendable, Equatable {
    /// 遮罩透明度 0…0.9（深色外观下为暗色遮罩，浅色外观下为亮色遮罩）。
    public var dimOpacity: Double = 0.35
    public var reduceMotion: ReduceMotionMode = .system
    public var theme: AppTheme = .system
    public var overlayTheme: OverlayTheme = .followApp

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppearanceSettings()
        dimOpacity = min(max(c.value(.dimOpacity, default: d.dimOpacity), 0), 0.9)
        reduceMotion = c.value(.reduceMotion, default: d.reduceMotion)
        theme = c.value(.theme, default: d.theme)
        overlayTheme = c.value(.overlayTheme, default: d.overlayTheme)
    }
}

/// 原生调度中心伴随清单的窗口排序方式。
public enum MissionControlSortOrder: String, Codable, Sendable, CaseIterable {
    /// 按提取后的主标题（如编辑器项目名）稳定排序。
    case title
    /// 按最近使用顺序（MRU）排序。
    case recent
    /// 按调度中心中窗口从上到下、从左到右的位置排序。
    case spatial

    public var next: MissionControlSortOrder {
        switch self {
        case .title: .recent
        case .recent: .spatial
        case .spatial: .title
        }
    }
}

/// 原生调度中心伴随清单的触发方式。
public enum MissionControlTriggerMode: String, Codable, Sendable, CaseIterable {
    /// 悬停在多窗口应用堆叠上时，在堆叠旁浮出排序清单。
    case onHoverStack
    /// 打开系统调度中心后，自动在屏幕侧边显示多窗口应用的排序清单。
    case alwaysSidebar
}

/// 伴随清单偏好的停靠侧。
public enum CompanionPreferredSide: String, Codable, Sendable, CaseIterable {
    /// 自动选择空间更充裕的一侧。
    case auto
    case right
    case left
}

public struct MissionControlCompanionSettings: Codable, Sendable, Equatable {
    public static let minWindowCountRange: ClosedRange<Int> = 2...6

    public var enabled: Bool = true
    public var triggerMode: MissionControlTriggerMode = .onHoverStack
    public var sortOrder: MissionControlSortOrder = .title
    public var minWindowCount: Int = 2
    public var showCloseButton: Bool = true
    public var preferredSide: CompanionPreferredSide = .auto

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = MissionControlCompanionSettings()
        enabled = c.value(.enabled, default: d.enabled)
        triggerMode = c.value(.triggerMode, default: d.triggerMode)
        sortOrder = c.value(.sortOrder, default: d.sortOrder)
        minWindowCount = min(max(c.value(.minWindowCount, default: d.minWindowCount), Self.minWindowCountRange.lowerBound), Self.minWindowCountRange.upperBound)
        showCloseButton = c.value(.showCloseButton, default: d.showCloseButton)
        preferredSide = c.value(.preferredSide, default: d.preferredSide)
    }
}

public struct AppSettings: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1

    public var schemaVersion = AppSettings.currentSchemaVersion

    // 触发
    public var gesture = GestureSettings()
    public var hotkeys = HotkeySettings()
    public var floatingWheel = FloatingWheelSettings()
    public var missionControlCompanion = MissionControlCompanionSettings()

    // 展示
    /// false = 仅标题模式（F5）。
    public var showThumbnails = true
    public var thumbnailQuality: ThumbnailQuality = .balanced
    public var titleStyle = TitleStyle()
    public var titleCleanup = TitleCleanup()
    public var deck = DeckSettings()
    public var expose = ExposeSettings()
    public var trafficLights = TrafficLightSettings()
    public var appearance = AppearanceSettings()

    // 过滤
    public var excludedBundleIDs: [String] = []
    public var showMinimized = true
    public var showHiddenApps = true
    public var showWindowsFromOtherSpaces = true
    /// `.accessory` 应用（例如菜单栏工具）有标准窗口时也纳入。
    public var includeAccessoryApps = true
    public var multiDisplay: MultiDisplayMode = .perScreen

    // 行为
    public var dismissAfterAction = false
    public var launchAtLogin = false
    /// 实验性：用私有 API 精确聚焦窗口。
    public var preciseFocus = true
    public var hasCompletedOnboarding = false

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings()
        schemaVersion = c.value(.schemaVersion, default: d.schemaVersion)
        gesture = c.value(.gesture, default: d.gesture)
        hotkeys = c.value(.hotkeys, default: d.hotkeys)
        floatingWheel = c.value(.floatingWheel, default: d.floatingWheel)
        missionControlCompanion = c.value(.missionControlCompanion, default: d.missionControlCompanion)
        showThumbnails = c.value(.showThumbnails, default: d.showThumbnails)
        thumbnailQuality = c.value(.thumbnailQuality, default: d.thumbnailQuality)
        titleStyle = c.value(.titleStyle, default: d.titleStyle)
        titleCleanup = c.value(.titleCleanup, default: d.titleCleanup)
        deck = c.value(.deck, default: d.deck)
        expose = c.value(.expose, default: d.expose)
        trafficLights = c.value(.trafficLights, default: d.trafficLights)
        appearance = c.value(.appearance, default: d.appearance)
        excludedBundleIDs = c.value(.excludedBundleIDs, default: d.excludedBundleIDs)
        showMinimized = c.value(.showMinimized, default: d.showMinimized)
        showHiddenApps = c.value(.showHiddenApps, default: d.showHiddenApps)
        showWindowsFromOtherSpaces = c.value(.showWindowsFromOtherSpaces, default: d.showWindowsFromOtherSpaces)
        includeAccessoryApps = c.value(.includeAccessoryApps, default: d.includeAccessoryApps)
        multiDisplay = c.value(.multiDisplay, default: d.multiDisplay)
        dismissAfterAction = c.value(.dismissAfterAction, default: d.dismissAfterAction)
        launchAtLogin = c.value(.launchAtLogin, default: d.launchAtLogin)
        preciseFocus = c.value(.preciseFocus, default: d.preciseFocus)
        hasCompletedOnboarding = c.value(.hasCompletedOnboarding, default: d.hasCompletedOnboarding)
    }
}

/// 配置的编解码与迁移。
public enum SettingsCodec {
    public static func encode(_ settings: AppSettings) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(settings)
    }

    /// 解码并迁移到当前版本。数据完全无法解析时抛错，由调用方决定是否回退默认值。
    public static func decode(_ data: Data) throws -> AppSettings {
        var settings = try JSONDecoder().decode(AppSettings.self, from: data)
        settings = migrate(settings)
        return settings
    }

    static func migrate(_ settings: AppSettings) -> AppSettings {
        var s = settings
        // v1 是首个版本，暂无迁移步骤；新版本在此按 schemaVersion 逐级迁移。
        s.schemaVersion = AppSettings.currentSchemaVersion
        return s
    }
}
