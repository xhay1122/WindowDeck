import AppKit
import QuartzCore
import WindowDeckCore

/// 调度中心增强与桌面悬浮球多窗口列表共用的排序切换胶囊（按标题 / 按最近 / 按位置）。
@MainActor
final class WindowSortPillView: NSView {
    var onPress: (() -> Void)?

    private let handlesMouseEvents: Bool
    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private var isHovered = false
    private var isPressed = false
    private var sortOrder: WindowSortOrder = .title

    init(frame frameRect: NSRect = .zero, handlesMouseEvents: Bool = false) {
        self.handlesMouseEvents = handlesMouseEvents
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.borderWidth = 0.75

        iconView.wantsLayer = true
        iconView.imageScaling = .scaleProportionallyDown
        addSubview(iconView)

        label.font = .systemFont(ofSize: 11.5, weight: .medium)
        label.usesSingleLineMode = true
        addSubview(label)

        setAccessibilityRole(.button)
        configure(sortOrder: .title)
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { handlesMouseEvents }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard handlesMouseEvents, !isHidden else { return nil }
        return frame.contains(point) ? self : nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateColors()
    }

    func configure(sortOrder: WindowSortOrder) {
        self.sortOrder = sortOrder
        let symbolName: String
        let text: String
        switch sortOrder {
        case .title:
            symbolName = "arrow.up.arrow.down"
            text = String(localized: "按标题")
        case .recent:
            symbolName = "clock"
            text = String(localized: "按最近")
        case .spatial:
            symbolName = "square.grid.2x2"
            text = String(localized: "按位置")
        }
        let cfg = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
        iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: text)?
            .withSymbolConfiguration(cfg)
        label.stringValue = text
        label.sizeToFit()
        setAccessibilityLabel(String(localized: "切换排序方式：\(text)"))
        needsLayout = true
    }

    override var intrinsicContentSize: NSSize {
        label.sizeToFit()
        return NSSize(width: ceil(9 + 14 + 4 + label.bounds.width + 10), height: 24)
    }

    func setHovered(_ hovered: Bool, animated: Bool) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        if !hovered { isPressed = false }
        CATransaction.begin()
        CATransaction.setAnimationDuration(animated ? 0.10 : 0)
        updateColors()
        CATransaction.commit()
    }

    func setPressed(_ pressed: Bool) {
        guard isPressed != pressed else { return }
        isPressed = pressed
        updateColors()
    }

    override func mouseDown(with event: NSEvent) {
        guard handlesMouseEvents else {
            super.mouseDown(with: event)
            return
        }
        setPressed(true)
    }

    override func mouseDragged(with event: NSEvent) {
        guard handlesMouseEvents else {
            super.mouseDragged(with: event)
            return
        }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        setPressed(inside)
    }

    override func mouseUp(with event: NSEvent) {
        guard handlesMouseEvents else {
            super.mouseUp(with: event)
            return
        }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        setPressed(false)
        if inside {
            onPress?()
        }
    }

    override func layout() {
        super.layout()
        iconView.frame = CGRect(x: 9, y: ((bounds.height - 13) / 2).rounded(), width: 13, height: 13)
        label.sizeToFit()
        let h = label.bounds.height
        label.frame = CGRect(
            x: iconView.frame.maxX + 4,
            y: ((bounds.height - h) / 2).rounded(),
            width: label.bounds.width,
            height: h
        )
    }

    func updateColors() {
        let fill: NSColor = isPressed ? SurfaceColors.wheelSlotPressedFill : (isHovered ? SurfaceColors.rowSelected : SurfaceColors.cardPill)
        layer?.backgroundColor = resolvedCGColor(fill)
        layer?.borderColor = resolvedCGColor((isHovered || isPressed) ? SurfaceColors.hoverBorder : SurfaceColors.idleBorder)
        let fg = SurfaceColors.text(alpha: (isHovered || isPressed) ? 0.98 : 0.78)
        iconView.contentTintColor = fg
        label.textColor = fg
    }
}
