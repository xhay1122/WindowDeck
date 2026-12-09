import AppKit
import WindowDeckCore

/// 悬浮球 / 转盘面板：无边框、透明、浮于普通窗口之上且不抢占当前应用焦点。
final class FloatingWheelPanel: NSPanel {
    init(contentRect: CGRect, level: NSWindow.Level = .floating, theme: OverlayTheme, hasShadow: Bool = false) {
        super.init(contentRect: contentRect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        self.level = level
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        self.hasShadow = hasShadow
        isMovable = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        acceptsMouseMovedEvents = true
        animationBehavior = .none
        appearance = theme.appearance
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
