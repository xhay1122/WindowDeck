import AppKit
import WindowDeckCore

/// 覆盖层配色：每个颜色都是随外观变化的动态颜色（深色 / 浅色两套）。
/// 文本颜色在绘制时自动解析；CALayer 属性需要用 `NSView.resolvedCGColor(_:)` 在视图的外观下解析，
/// 并在 `viewDidChangeEffectiveAppearance()` 中重新设置。
enum OverlayColors {
    static func dynamic(dark: NSColor, light: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.isDark ? dark : light
        }
    }

    // MARK: 文本

    /// 主要文本，`alpha` 为不透明度。
    static func text(alpha: CGFloat = 1) -> NSColor {
        dynamic(dark: NSColor.white.withAlphaComponent(alpha), light: NSColor(white: 0.08, alpha: alpha))
    }

    /// 文字阴影 / 光晕：深色下为黑色阴影，浅色下为白色光晕，保证压在缩略图上时可读。
    static var textShadow: NSColor {
        dynamic(dark: NSColor.black.withAlphaComponent(0.6), light: NSColor.white.withAlphaComponent(0.7))
    }

    // MARK: 背景

    /// 背景遮罩（`dimOpacity` 作用在这层上）。
    /// 浅色下用中灰而不是白色：窗口缩略图大多是白底，背景再被提亮会和卡片糊在一起。
    static var dim: NSColor { dynamic(dark: .black, light: NSColor(white: 0.35, alpha: 1)) }

    /// 预模糊壁纸底衬之上的磨砂着色层：对齐 `.fullScreenUI` 在深/浅色下的对比度，避免极亮/极暗壁纸导致文字难辨。
    static var wallpaperFrostTint: NSColor {
        dynamic(dark: NSColor(white: 0.06, alpha: 0.24), light: NSColor(white: 0.94, alpha: 0.56))
    }

    /// 窗口卡片底色（Deck 与 Exposé 共用）。
    static var cardBackground: NSColor { dynamic(dark: NSColor(white: 0.17, alpha: 1), light: NSColor(white: 0.97, alpha: 1)) }

    /// 窗口卡片"整条"标题背景。
    static var cardBar: NSColor { dynamic(dark: NSColor(white: 0.26, alpha: 1), light: NSColor(white: 0.88, alpha: 1)) }

    /// 缩略图缺失时的底色。
    static var thumbnailPlaceholder: NSColor { dynamic(dark: NSColor(white: 0.22, alpha: 1), light: NSColor(white: 0.86, alpha: 1)) }

    /// 窗口卡片上的标题胶囊。
    static var cardPill: NSColor { dynamic(dark: NSColor.white.withAlphaComponent(0.08), light: NSColor.black.withAlphaComponent(0.06)) }

    /// 卡片边框：选中用强调色，悬停 / 常态用这里的颜色。
    static var hoverBorder: NSColor { dynamic(dark: NSColor.white.withAlphaComponent(0.55), light: NSColor.black.withAlphaComponent(0.35)) }
    static var idleBorder: NSColor { dynamic(dark: NSColor.white.withAlphaComponent(0.14), light: NSColor.black.withAlphaComponent(0.2)) }

    /// 仅标题模式一行的选中 / 悬停底色。
    static var rowSelected: NSColor { dynamic(dark: NSColor.white.withAlphaComponent(0.16), light: NSColor.black.withAlphaComponent(0.1)) }
    static var rowHovered: NSColor { dynamic(dark: NSColor.white.withAlphaComponent(0.08), light: NSColor.black.withAlphaComponent(0.05)) }

    /// 角标（已收起 / 其他桌面 / +N 等）。
    static var badgeBackground: NSColor { dynamic(dark: NSColor.black.withAlphaComponent(0.62), light: NSColor.white.withAlphaComponent(0.85)) }

    /// 面板（仅标题模式的应用分组、展开牌堆的背板），`alpha` 为不透明度。
    static func panel(alpha: CGFloat) -> NSColor {
        dynamic(dark: NSColor(white: 0.08, alpha: alpha), light: NSColor(white: 0.98, alpha: alpha))
    }

    static var panelBorder: NSColor { dynamic(dark: NSColor.white.withAlphaComponent(0.12), light: NSColor.black.withAlphaComponent(0.1)) }

    /// 没有窗口的应用图标牌。
    static var tileBackground: NSColor { dynamic(dark: NSColor(white: 0.12, alpha: 0.7), light: NSColor(white: 0.96, alpha: 0.7)) }
    static var tileBorder: NSColor { dynamic(dark: NSColor.white.withAlphaComponent(0.15), light: NSColor.black.withAlphaComponent(0.1)) }

    /// 浮层（完整标题、提示）背景。
    static var popupBackground: NSColor { dynamic(dark: NSColor.black.withAlphaComponent(0.7), light: NSColor.white.withAlphaComponent(0.9)) }

    /// 小图标按钮的底色，`alpha` 为不透明度。
    static func iconButton(alpha: CGFloat) -> NSColor {
        dynamic(dark: NSColor.white.withAlphaComponent(alpha), light: NSColor.black.withAlphaComponent(alpha * 0.6))
    }

    // MARK: 悬浮球

    /// 悬浮球外圈描边（闲置 / 活跃）。
    static var wheelOuterBorder: NSColor {
        dynamic(dark: NSColor.white.withAlphaComponent(0.20), light: NSColor.black.withAlphaComponent(0.11))
    }

    static var wheelOuterBorderActive: NSColor {
        dynamic(dark: NSColor.white.withAlphaComponent(0.34), light: NSColor.black.withAlphaComponent(0.18))
    }

    /// 悬浮球内圈高光描边（增强玻璃边缘层次）。
    static var wheelInnerRim: NSColor {
        dynamic(dark: NSColor.white.withAlphaComponent(0.12), light: NSColor.white.withAlphaComponent(0.62))
    }

    /// 悬浮球玻璃底衬微调色，保证在纯白或纯黑壁纸上都具备清晰轮廓。
    static var wheelTint: NSColor {
        dynamic(dark: NSColor(white: 0.12, alpha: 0.22), light: NSColor(white: 1.0, alpha: 0.34))
    }

    /// 悬浮球顶部玻璃高光渐变（上 → 中 → 下）。
    static var wheelSpecularTop: NSColor {
        dynamic(dark: NSColor.white.withAlphaComponent(0.15), light: NSColor.white.withAlphaComponent(0.56))
    }

    static var wheelSpecularMid: NSColor {
        dynamic(dark: NSColor.white.withAlphaComponent(0.02), light: NSColor.white.withAlphaComponent(0.10))
    }

    static var wheelSpecularBottom: NSColor {
        dynamic(dark: NSColor.black.withAlphaComponent(0.10), light: NSColor.black.withAlphaComponent(0.04))
    }

    /// 悬浮球图标槽位悬停 / 按下圆形高亮。
    static var wheelSlotHoverFill: NSColor {
        dynamic(dark: NSColor.white.withAlphaComponent(0.20), light: NSColor.black.withAlphaComponent(0.09))
    }

    static var wheelSlotPressedFill: NSColor {
        dynamic(dark: NSColor.white.withAlphaComponent(0.28), light: NSColor.black.withAlphaComponent(0.15))
    }

    static var wheelSlotHoverBorder: NSColor {
        dynamic(dark: NSColor.white.withAlphaComponent(0.42), light: NSColor.black.withAlphaComponent(0.18))
    }

    /// 多窗口计数角标外圈分割描边，使角标在彩色应用图标上依然清晰可辨。
    static var wheelBadgeCutoutBorder: NSColor {
        dynamic(dark: NSColor(white: 0.10, alpha: 0.84), light: NSColor.white.withAlphaComponent(0.94))
    }

    /// 页码胶囊底色与描边。
    static var wheelPagePillFill: NSColor {
        dynamic(dark: NSColor(white: 0.14, alpha: 0.82), light: NSColor(white: 0.98, alpha: 0.88))
    }

    static var wheelPagePillHoverFill: NSColor {
        dynamic(dark: NSColor(white: 0.22, alpha: 0.92), light: NSColor(white: 0.92, alpha: 0.96))
    }

    /// 悬浮球子菜单与名称气泡边框及分割线。
    static var wheelPopoverBorder: NSColor {
        dynamic(dark: NSColor.white.withAlphaComponent(0.18), light: NSColor.black.withAlphaComponent(0.11))
    }

    static var wheelSeparator: NSColor {
        dynamic(dark: NSColor.white.withAlphaComponent(0.10), light: NSColor.black.withAlphaComponent(0.08))
    }

    /// 悬浮球多窗口列表行尾关闭按钮底色（行悬停 / 按钮悬停 / 按下）。
    static var wheelRowCloseFill: NSColor {
        dynamic(dark: NSColor.white.withAlphaComponent(0.10), light: NSColor.black.withAlphaComponent(0.06))
    }

    static var wheelRowCloseHoverFill: NSColor {
        dynamic(
            dark: NSColor(srgbRed: 1.0, green: 0.34, blue: 0.31, alpha: 0.88),
            light: NSColor(srgbRed: 0.94, green: 0.26, blue: 0.23, alpha: 0.92)
        )
    }

    static var wheelRowClosePressedFill: NSColor {
        dynamic(
            dark: NSColor(srgbRed: 0.84, green: 0.22, blue: 0.20, alpha: 0.96),
            light: NSColor(srgbRed: 0.78, green: 0.18, blue: 0.16, alpha: 0.98)
        )
    }

    // MARK: 顶部多桌面条（仿系统调度中心）

    /// 多桌面条顶部磨砂底衬，区分于下方牌堆区域。
    static var spacesBarBackdrop: NSColor {
        dynamic(dark: NSColor(white: 0.08, alpha: 0.44), light: NSColor(white: 0.94, alpha: 0.52))
    }

    /// 多桌面条底部 1px 分隔线。
    static var spacesBarSeparator: NSColor {
        dynamic(dark: NSColor.white.withAlphaComponent(0.12), light: NSColor.black.withAlphaComponent(0.12))
    }

    /// 桌面缩略图在无壁纸时的默认背景底色与渐变起止色。
    static var spaceFallbackTop: NSColor {
        dynamic(dark: NSColor(srgbRed: 0.16, green: 0.24, blue: 0.36, alpha: 1), light: NSColor(srgbRed: 0.68, green: 0.80, blue: 0.94, alpha: 1))
    }

    static var spaceFallbackBottom: NSColor {
        dynamic(dark: NSColor(srgbRed: 0.10, green: 0.15, blue: 0.24, alpha: 1), light: NSColor(srgbRed: 0.48, green: 0.64, blue: 0.84, alpha: 1))
    }

    /// 桌面缩略图内微缩窗口占位色（仅标题模式或未截图时）。
    static var spaceMiniWindowBody: NSColor {
        dynamic(dark: NSColor(white: 0.20, alpha: 0.94), light: NSColor(white: 0.97, alpha: 0.96))
    }

    static var spaceMiniWindowTitleBar: NSColor {
        dynamic(dark: NSColor(white: 0.30, alpha: 0.96), light: NSColor(white: 0.87, alpha: 0.98))
    }

    static var spaceMiniWindowBorder: NSColor {
        dynamic(dark: NSColor.white.withAlphaComponent(0.18), light: NSColor.black.withAlphaComponent(0.22))
    }

    /// 桌面缩略图常态 / 悬停边框。
    static var spaceIdleBorder: NSColor {
        dynamic(dark: NSColor.white.withAlphaComponent(0.20), light: NSColor.black.withAlphaComponent(0.18))
    }

    static var spaceHoverBorder: NSColor {
        dynamic(dark: NSColor.white.withAlphaComponent(0.75), light: NSColor.black.withAlphaComponent(0.45))
    }

    /// 桌面缩略图上的筛选复位胶囊与辅助按钮底色。
    static var spaceChipBackground: NSColor {
        dynamic(dark: NSColor(white: 0.14, alpha: 0.78), light: NSColor.white.withAlphaComponent(0.84))
    }

    static var spaceChipHoverBackground: NSColor {
        dynamic(dark: NSColor(white: 0.22, alpha: 0.88), light: NSColor.white.withAlphaComponent(0.95))
    }

    static var spaceChipBorder: NSColor {
        dynamic(dark: NSColor.white.withAlphaComponent(0.18), light: NSColor.black.withAlphaComponent(0.14))
    }

    /// 顶部多桌面条末尾"+ 新建桌面"入口按钮的常态 / 悬停底色与边框。
    static var spaceAddBackground: NSColor {
        dynamic(dark: NSColor.white.withAlphaComponent(0.08), light: NSColor.black.withAlphaComponent(0.06))
    }

    static var spaceAddHoverBackground: NSColor {
        dynamic(dark: NSColor.white.withAlphaComponent(0.16), light: NSColor.black.withAlphaComponent(0.12))
    }

    static var spaceAddBorder: NSColor {
        dynamic(dark: NSColor.white.withAlphaComponent(0.22), light: NSColor.black.withAlphaComponent(0.18))
    }

    /// 覆盖层文字阴影。阴影在图层上是静态 CGColor，外观变化后需要重新生成。
    @MainActor
    static func shadow(for view: NSView) -> NSShadow {
        let s = NSShadow()
        s.shadowColor = NSColor(cgColor: view.resolvedCGColor(textShadow))
        s.shadowBlurRadius = 3
        s.shadowOffset = .zero
        return s
    }
}

extension NSAppearance {
    /// 高对比度、vibrant 等变体也会被 bestMatch 归到深色 / 浅色之一。
    var isDark: Bool {
        bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }
}

extension AppTheme {
    /// nil 表示跟随系统。
    var appearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

extension OverlayTheme {
    /// nil 表示继承 NSApp.appearance（即应用主题）。
    var appearance: NSAppearance? {
        switch self {
        case .followApp: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

extension NSView {
    /// 按视图当前的有效外观把动态颜色解析成 CGColor（CALayer 属性不会自动跟随外观变化）。
    func resolvedCGColor(_ color: NSColor) -> CGColor {
        var result = color.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            result = color.cgColor
        }
        return result
    }
}
