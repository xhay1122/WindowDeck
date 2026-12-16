import AppKit
import WindowDeckCore

/// 浮层与悬浮球动态配色（深色 / 浅色两套）。
/// 文本颜色在绘制时自动解析；CALayer 属性需用 `NSView.resolvedCGColor(_:)` 在当前外观下解析，
/// 并在 `viewDidChangeEffectiveAppearance()` 中刷新。
enum SurfaceColors {
    static func dynamic(dark: NSColor, light: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.isDark ? dark : light
        }
    }

    // MARK: 通用文本与表面

    static func text(alpha: CGFloat = 1) -> NSColor {
        dynamic(dark: NSColor.white.withAlphaComponent(alpha), light: NSColor(white: 0.08, alpha: alpha))
    }

    static var cardPill: NSColor {
        dynamic(dark: NSColor.white.withAlphaComponent(0.08), light: NSColor.black.withAlphaComponent(0.06))
    }

    static var hoverBorder: NSColor {
        dynamic(dark: NSColor.white.withAlphaComponent(0.55), light: NSColor.black.withAlphaComponent(0.35))
    }

    static var idleBorder: NSColor {
        dynamic(dark: NSColor.white.withAlphaComponent(0.14), light: NSColor.black.withAlphaComponent(0.2))
    }

    static var rowSelected: NSColor {
        dynamic(dark: NSColor.white.withAlphaComponent(0.16), light: NSColor.black.withAlphaComponent(0.1))
    }

    static var rowHovered: NSColor {
        dynamic(dark: NSColor.white.withAlphaComponent(0.08), light: NSColor.black.withAlphaComponent(0.05))
    }

    static func panel(alpha: CGFloat) -> NSColor {
        dynamic(dark: NSColor(white: 0.08, alpha: alpha), light: NSColor(white: 0.98, alpha: alpha))
    }

    // MARK: 悬浮球与浮层边框

    static var wheelOuterBorder: NSColor {
        dynamic(dark: NSColor.white.withAlphaComponent(0.20), light: NSColor.black.withAlphaComponent(0.11))
    }

    static var wheelOuterBorderActive: NSColor {
        dynamic(dark: NSColor.white.withAlphaComponent(0.34), light: NSColor.black.withAlphaComponent(0.18))
    }

    static var wheelInnerRim: NSColor {
        dynamic(dark: NSColor.white.withAlphaComponent(0.12), light: NSColor.white.withAlphaComponent(0.62))
    }

    static var wheelTint: NSColor {
        dynamic(dark: NSColor(white: 0.12, alpha: 0.22), light: NSColor(white: 1.0, alpha: 0.34))
    }

    static var wheelSpecularTop: NSColor {
        dynamic(dark: NSColor.white.withAlphaComponent(0.15), light: NSColor.white.withAlphaComponent(0.56))
    }

    static var wheelSpecularMid: NSColor {
        dynamic(dark: NSColor.white.withAlphaComponent(0.02), light: NSColor.white.withAlphaComponent(0.10))
    }

    static var wheelSpecularBottom: NSColor {
        dynamic(dark: NSColor.black.withAlphaComponent(0.10), light: NSColor.black.withAlphaComponent(0.04))
    }

    static var wheelSlotHoverFill: NSColor {
        dynamic(dark: NSColor.white.withAlphaComponent(0.20), light: NSColor.black.withAlphaComponent(0.09))
    }

    static var wheelSlotPressedFill: NSColor {
        dynamic(dark: NSColor.white.withAlphaComponent(0.28), light: NSColor.black.withAlphaComponent(0.15))
    }

    static var wheelSlotHoverBorder: NSColor {
        dynamic(dark: NSColor.white.withAlphaComponent(0.42), light: NSColor.black.withAlphaComponent(0.18))
    }

    static var wheelBadgeCutoutBorder: NSColor {
        dynamic(dark: NSColor(white: 0.10, alpha: 0.84), light: NSColor.white.withAlphaComponent(0.94))
    }

    static var wheelPagePillFill: NSColor {
        dynamic(dark: NSColor(white: 0.14, alpha: 0.82), light: NSColor(white: 0.98, alpha: 0.88))
    }

    static var wheelPagePillHoverFill: NSColor {
        dynamic(dark: NSColor(white: 0.22, alpha: 0.92), light: NSColor(white: 0.92, alpha: 0.96))
    }

    static var wheelPopoverBorder: NSColor {
        dynamic(dark: NSColor.white.withAlphaComponent(0.18), light: NSColor.black.withAlphaComponent(0.11))
    }

    static var wheelSeparator: NSColor {
        dynamic(dark: NSColor.white.withAlphaComponent(0.10), light: NSColor.black.withAlphaComponent(0.08))
    }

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

extension PanelTheme {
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
