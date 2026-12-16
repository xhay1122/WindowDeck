import Foundation

public enum ReduceMotionMode: String, Codable, Sendable, CaseIterable {
    case system, on, off
}

/// 界面主题：作用于设置窗口与引导窗口。
public enum AppTheme: String, Codable, Sendable, CaseIterable {
    /// 跟随系统的浅色 / 深色外观。
    case system, light, dark
}

/// 浮层主题（调度中心增强与桌面悬浮球），可独立于应用主题。
public enum PanelTheme: String, Codable, Sendable, CaseIterable {
    /// 与应用主题一致。
    case followApp, light, dark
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
    /// 多窗口列表的默认排序方式。
    public var sortOrder: WindowSortOrder = .title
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
        sortOrder = c.value(.sortOrder, default: d.sortOrder)
        maxItems = min(max(c.value(.maxItems, default: d.maxItems), Self.maxItemsRange.lowerBound), Self.maxItemsRange.upperBound)
        singleDisplayID = c.value(.singleDisplayID, default: d.singleDisplayID)
        singlePosition = c.value(.singlePosition, default: d.singlePosition)
        positionsByDisplayID = c.value(.positionsByDisplayID, default: d.positionsByDisplayID)
    }
}

public struct AppearanceSettings: Codable, Sendable, Equatable {
    public var reduceMotion: ReduceMotionMode = .system
    public var theme: AppTheme = .system
    public var panelTheme: PanelTheme = .followApp

    private enum CodingKeys: String, CodingKey {
        case reduceMotion
        case theme
        case panelTheme
        case overlayTheme
    }

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppearanceSettings()
        reduceMotion = c.value(.reduceMotion, default: d.reduceMotion)
        theme = c.value(.theme, default: d.theme)
        // 兼容旧配置中的 overlayTheme 字段。
        if let explicit = try? c.decodeIfPresent(PanelTheme.self, forKey: .panelTheme) {
            panelTheme = explicit
        } else if let legacy = try? c.decodeIfPresent(PanelTheme.self, forKey: .overlayTheme) {
            panelTheme = legacy
        } else {
            panelTheme = d.panelTheme
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(reduceMotion, forKey: .reduceMotion)
        try c.encode(theme, forKey: .theme)
        try c.encode(panelTheme, forKey: .panelTheme)
    }
}

/// 多窗口列表的窗口排序方式（调度中心增强与桌面悬浮球共用）。
public enum WindowSortOrder: String, Codable, Sendable, CaseIterable {
    /// 按提取后的主标题（如编辑器项目名）稳定排序。
    case title
    /// 按最近使用顺序（MRU）排序。
    case recent
    /// 按窗口在屏幕中从上到下、从左到右的位置排序。
    case spatial

    public var next: WindowSortOrder {
        switch self {
        case .title: .recent
        case .recent: .spatial
        case .spatial: .title
        }
    }
}

public typealias MissionControlSortOrder = WindowSortOrder

/// 原生调度中心伴随清单的触发方式。
public enum MissionControlTriggerMode: String, Codable, Sendable, CaseIterable {
    /// 悬停在多窗口应用堆叠上时，在堆叠旁浮出窗口列表。
    case onHoverStack
    /// 打开系统调度中心后，自动在屏幕侧边显示多窗口应用的窗口列表。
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

    // 核心能力
    public var missionControlCompanion = MissionControlCompanionSettings()
    public var floatingWheel = FloatingWheelSettings()

    // 展示与标题清洗
    public var titleCleanup = TitleCleanup()
    public var appearance = AppearanceSettings()

    // 过滤
    public var excludedBundleIDs: [String] = []
    public var showMinimized = true
    public var showHiddenApps = true
    /// `.accessory` 应用（例如菜单栏工具）有标准窗口时也纳入。
    public var includeAccessoryApps = true

    // 行为
    public var launchAtLogin = false
    /// 用私有 SkyLight API 精确聚焦窗口。
    public var preciseFocus = true
    public var hasCompletedOnboarding = false

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings()
        schemaVersion = c.value(.schemaVersion, default: d.schemaVersion)
        missionControlCompanion = c.value(.missionControlCompanion, default: d.missionControlCompanion)
        floatingWheel = c.value(.floatingWheel, default: d.floatingWheel)
        titleCleanup = c.value(.titleCleanup, default: d.titleCleanup)
        appearance = c.value(.appearance, default: d.appearance)
        excludedBundleIDs = c.value(.excludedBundleIDs, default: d.excludedBundleIDs)
        showMinimized = c.value(.showMinimized, default: d.showMinimized)
        showHiddenApps = c.value(.showHiddenApps, default: d.showHiddenApps)
        includeAccessoryApps = c.value(.includeAccessoryApps, default: d.includeAccessoryApps)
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
        s.schemaVersion = AppSettings.currentSchemaVersion
        return s
    }
}
