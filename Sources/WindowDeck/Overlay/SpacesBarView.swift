import AppKit
import QuartzCore
import WindowDeckCore

/// 单个桌面缩略图卡片（仿系统调度中心顶部桌面预览：壁纸 + 按真实位置叠放的实时微缩窗口 + 蓝框高亮 + 下方名称）。
final class SpaceThumbnailItemView: NSView {
    private(set) var space: SpaceInfo
    private(set) var displayIndex: Int

    var onSelect: ((_ optionPressed: Bool) -> Void)?
    var onToggleFilter: (() -> Void)?

    private let thumbContainer = FlippedBoxView()
    private let clipLayer = CALayer()
    private let fallbackGradient = CAGradientLayer()
    private let wallpaperLayer = CALayer()
    private let windowsLayer = CALayer()
    private var miniWindowLayers: [CGWindowID: CALayer] = [:]
    private var splitDividerLayer: CALayer?

    private let shortcutBadge = FlippedBoxView()
    private let shortcutLabel = NSTextField(labelWithString: "")
    private let filterButton = FlippedBoxView()
    private let filterIcon = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")

    private var trackingArea: NSTrackingArea?
    private var isHovered = false { didSet { if isHovered != oldValue { updateAppearanceState() } } }
    private var isFilterHovered = false { didSet { if isFilterHovered != oldValue { updateAppearanceState() } } }
    private var isExplicitlyFiltered = false
    private var isShowingThisSpace = false
    private var previewCurrentOverride: Bool?
    private var canToggleFilter = true

    private var visuallyCurrent: Bool {
        previewCurrentOverride ?? space.isCurrent
    }
    private var currentTitleText = ""
    private var layoutSpec = SpaceItemFrame(index: 0, itemFrame: .zero, thumbnailFrame: .zero, labelFrame: .zero)
    private var screenAXFrame: CGRect = .zero
    private var showThumbnails = true
    private struct MiniWindowSignature: Equatable {
        let id: CGWindowID
        let pid: pid_t
        let frame: CGRect
    }

    private struct MiniWindowsKey: Equatable {
        let width: Int
        let height: Int
        let screenAXFrame: CGRect
        let kind: SpaceKind
        let showThumbnails: Bool
        let fullscreenWindowIDs: [CGWindowID]
        let fullscreenPIDs: [pid_t]
        let windows: [MiniWindowSignature]
    }

    private var renderedWindows: [WindowInfo] = []
    private var hiddenPIDs = Set<pid_t>()
    private var lastMiniWindowsKey: MiniWindowsKey?

    init(space: SpaceInfo, displayIndex: Int) {
        self.space = space
        self.displayIndex = displayIndex
        super.init(frame: .zero)
        wantsLayer = true

        thumbContainer.wantsLayer = true
        thumbContainer.layer?.cornerRadius = 6
        thumbContainer.layer?.masksToBounds = false

        clipLayer.cornerRadius = 5
        clipLayer.masksToBounds = true
        thumbContainer.layer?.addSublayer(clipLayer)

        fallbackGradient.startPoint = CGPoint(x: 0.5, y: 0)
        fallbackGradient.endPoint = CGPoint(x: 0.5, y: 1)
        clipLayer.addSublayer(fallbackGradient)

        wallpaperLayer.contentsGravity = .resizeAspectFill
        wallpaperLayer.minificationFilter = .trilinear
        clipLayer.addSublayer(wallpaperLayer)

        windowsLayer.masksToBounds = true
        clipLayer.addSublayer(windowsLayer)

        // 悬停时左上角显示数字快捷键提示（1…9）。
        shortcutBadge.wantsLayer = true
        shortcutBadge.layer?.cornerRadius = 4
        shortcutBadge.isHidden = true
        shortcutLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
        shortcutLabel.alignment = .center
        shortcutLabel.textColor = OverlayColors.text(alpha: 0.92)
        shortcutLabel.stringValue = displayIndex < 9 ? "\(displayIndex + 1)" : ""
        shortcutBadge.addSubview(shortcutLabel)
        thumbContainer.addSubview(shortcutBadge)

        // 悬停或筛选激活时右上角显示筛选按钮（漏斗图标）。
        filterButton.wantsLayer = true
        filterButton.layer?.cornerRadius = 10
        filterButton.isHidden = true
        filterIcon.imageScaling = .scaleProportionallyDown
        filterIcon.symbolConfiguration = .init(pointSize: 10, weight: .semibold)
        filterButton.addSubview(filterIcon)
        thumbContainer.addSubview(filterButton)

        // 桌面名称（桌面 1 / 桌面 2 / 全屏应用名）。
        titleLabel.alignment = .center
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.wantsLayer = true
        titleLabel.textColor = OverlayColors.text(alpha: 0.92)

        addSubview(thumbContainer)
        addSubview(titleLabel)
        updateAppearanceState()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearanceState()
        updateMiniWindowAppearances()
    }

    func configure(
        space: SpaceInfo,
        displayIndex: Int,
        spec: SpaceItemFrame,
        title: String,
        isExplicitlyFiltered: Bool,
        isShowingThisSpace: Bool,
        canToggleFilter: Bool,
        screenAXFrame: CGRect,
        wallpaper: CGImage?,
        windows: [WindowInfo],
        hiddenPIDs: Set<pid_t>,
        showThumbnails: Bool,
        thumbnailProvider: (CGWindowID) -> CGImage?
    ) {
        self.space = space
        self.displayIndex = displayIndex
        self.layoutSpec = spec
        self.currentTitleText = title
        self.isExplicitlyFiltered = isExplicitlyFiltered
        self.isShowingThisSpace = isShowingThisSpace
        self.previewCurrentOverride = nil
        self.canToggleFilter = canToggleFilter
        self.screenAXFrame = screenAXFrame
        self.renderedWindows = windows
        self.hiddenPIDs = hiddenPIDs
        self.showThumbnails = showThumbnails
        shortcutLabel.stringValue = displayIndex < 9 ? "\(displayIndex + 1)" : ""

        // 使用 itemFrame + label 宽度作为视图外框，让超宽一点的标签完整可见且不裁剪。
        let minX = min(spec.itemFrame.minX, spec.labelFrame.minX)
        let maxX = max(spec.itemFrame.maxX, spec.labelFrame.maxX)
        let outerFrame = CGRect(x: minX, y: spec.itemFrame.minY, width: maxX - minX, height: spec.itemFrame.height)
        frame = outerFrame

        let thumbLocal = CGRect(
            x: spec.thumbnailFrame.minX - minX,
            y: spec.thumbnailFrame.minY - outerFrame.minY,
            width: spec.thumbnailFrame.width,
            height: spec.thumbnailFrame.height
        )
        let labelLocal = CGRect(
            x: spec.labelFrame.minX - minX,
            y: spec.labelFrame.minY - outerFrame.minY,
            width: spec.labelFrame.width,
            height: spec.labelFrame.height
        )

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        thumbContainer.frame = thumbLocal
        thumbContainer.layer?.shadowPath = CGPath(roundedRect: thumbContainer.bounds, cornerWidth: 6, cornerHeight: 6, transform: nil)
        let clipInset: CGFloat = visuallyCurrent ? 2 : 0.5
        clipLayer.frame = thumbContainer.bounds.insetBy(dx: clipInset, dy: clipInset)
        clipLayer.cornerRadius = max(3, 6 - clipInset)
        fallbackGradient.frame = clipLayer.bounds
        wallpaperLayer.frame = clipLayer.bounds
        windowsLayer.frame = clipLayer.bounds

        // 全屏桌面以全屏应用画面为主；普通桌面以壁纸为底。
        if space.kind == .desktop {
            wallpaperLayer.contents = wallpaper
            wallpaperLayer.isHidden = wallpaper == nil
        } else {
            wallpaperLayer.contents = nil
            wallpaperLayer.isHidden = true
        }

        let visibleWindows = renderedWindows.filter { !$0.isMinimized && !hiddenPIDs.contains($0.pid) }
        let miniKey = MiniWindowsKey(
            width: Int(windowsLayer.bounds.width.rounded()),
            height: Int(windowsLayer.bounds.height.rounded()),
            screenAXFrame: screenAXFrame,
            kind: space.kind,
            showThumbnails: showThumbnails,
            fullscreenWindowIDs: space.fullscreenWindowIDs,
            fullscreenPIDs: space.fullscreenPIDs,
            windows: visibleWindows.map { MiniWindowSignature(id: $0.id, pid: $0.pid, frame: $0.frame) }
        )
        if miniKey != lastMiniWindowsKey {
            lastMiniWindowsKey = miniKey
            rebuildMiniWindows(visibleWindows: visibleWindows, thumbnailProvider: thumbnailProvider)
        } else if showThumbnails {
            // 仅补填此前为占位符、现已有缓存图的微缩层，避免整棵子层树重建。
            for (wid, layer) in miniWindowLayers where layer.contents == nil {
                if let image = thumbnailProvider(wid) {
                    layer.contents = image
                    layer.contentsGravity = space.kind == .fullscreen ? .resizeAspectFill : .resize
                    layer.sublayers?.forEach { $0.isHidden = true }
                }
            }
        }
        CATransaction.commit()

        shortcutBadge.frame = CGRect(x: 6, y: 6, width: 18, height: 16)
        shortcutLabel.frame = CGRect(x: 0, y: 1, width: 18, height: 14)

        filterButton.frame = CGRect(x: thumbLocal.width - 26, y: 6, width: 20, height: 20)
        filterIcon.frame = CGRect(x: 3, y: 3, width: 14, height: 14)

        titleLabel.frame = labelLocal
        titleLabel.stringValue = title
        titleLabel.font = .systemFont(ofSize: 13, weight: (visuallyCurrent || isExplicitlyFiltered) ? .semibold : .medium)
        toolTip = displayIndex < 9 ? "\(title)  (\(displayIndex + 1))" : title

        updateAppearanceState()
    }

    /// 水平轮播滑动预览期间临时切换顶部蓝框高亮，仅触碰边框、裁切缩进与字重（零重建）。
    func setPreviewCurrentOverride(_ overrideValue: Bool?) {
        guard previewCurrentOverride != overrideValue else { return }
        previewCurrentOverride = overrideValue
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let clipInset: CGFloat = visuallyCurrent ? 2 : 0.5
        clipLayer.frame = thumbContainer.bounds.insetBy(dx: clipInset, dy: clipInset)
        clipLayer.cornerRadius = max(3, 6 - clipInset)
        fallbackGradient.frame = clipLayer.bounds
        wallpaperLayer.frame = clipLayer.bounds
        windowsLayer.frame = clipLayer.bounds
        CATransaction.commit()
        titleLabel.font = .systemFont(ofSize: 13, weight: (visuallyCurrent || isExplicitlyFiltered) ? .semibold : .medium)
        updateAppearanceState()
    }

    func updateWallpaper(_ image: CGImage?) {
        guard space.kind == .desktop else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        wallpaperLayer.contents = image
        wallpaperLayer.isHidden = image == nil
        CATransaction.commit()
    }

    func updateWindowThumbnail(_ windowID: CGWindowID, image: CGImage) {
        guard showThumbnails, let layer = miniWindowLayers[windowID] else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contents = image
        layer.contentsGravity = space.kind == .fullscreen ? .resizeAspectFill : .resize
        layer.sublayers?.forEach { $0.isHidden = true }
        CATransaction.commit()
    }

    // MARK: 微缩窗口合成

    private func rebuildMiniWindows(visibleWindows: [WindowInfo], thumbnailProvider: (CGWindowID) -> CGImage?) {
        windowsLayer.sublayers?.forEach { $0.removeFromSuperlayer() }
        miniWindowLayers.removeAll()
        splitDividerLayer = nil

        let size = windowsLayer.bounds.size
        guard size.width > 1, size.height > 1 else { return }

        if space.kind == .fullscreen {
            buildFullscreenPreview(size: size, thumbnailProvider: thumbnailProvider)
            return
        }

        // 按 z-order 从后往前绘制，让最前的窗口压在上方，与系统调度中心效果一致。
        for window in visibleWindows.reversed() {
            guard let rect = SpacesBarLayout.miniWindowRect(
                windowAXFrame: window.frame,
                screenAXFrame: screenAXFrame,
                thumbnailSize: size
            ) else { continue }

            let winLayer = CALayer()
            winLayer.frame = rect
            winLayer.cornerRadius = 2.5
            winLayer.masksToBounds = false
            winLayer.shadowColor = NSColor.black.cgColor
            winLayer.shadowOpacity = 0.32
            winLayer.shadowRadius = 2.5
            winLayer.shadowOffset = CGSize(width: 0, height: 1)
            winLayer.shadowPath = CGPath(roundedRect: winLayer.bounds, cornerWidth: 2.5, cornerHeight: 2.5, transform: nil)

            let contentLayer = CALayer()
            contentLayer.frame = winLayer.bounds
            contentLayer.cornerRadius = 2.5
            contentLayer.masksToBounds = true
            contentLayer.minificationFilter = .trilinear
            contentLayer.borderWidth = 0.5
            contentLayer.borderColor = resolvedCGColor(OverlayColors.spaceMiniWindowBorder)

            if showThumbnails, let image = thumbnailProvider(window.id) {
                contentLayer.contents = image
                contentLayer.contentsGravity = .resize
            } else {
                populateMiniWindowPlaceholder(contentLayer, pid: window.pid)
            }

            winLayer.addSublayer(contentLayer)
            windowsLayer.addSublayer(winLayer)
            miniWindowLayers[window.id] = contentLayer
        }
    }

    private func buildFullscreenPreview(size: CGSize, thumbnailProvider: (CGWindowID) -> CGImage?) {
        let tileIDs: [CGWindowID]
        if !space.fullscreenWindowIDs.isEmpty {
            tileIDs = Array(space.fullscreenWindowIDs.prefix(2))
        } else if let first = renderedWindows.first {
            tileIDs = [first.id]
        } else {
            tileIDs = []
        }

        if tileIDs.isEmpty {
            let placeholder = CALayer()
            placeholder.frame = CGRect(origin: .zero, size: size)
            populateFullscreenPlaceholder(placeholder, pid: space.fullscreenPIDs.first)
            windowsLayer.addSublayer(placeholder)
            return
        }

        let isSplit = tileIDs.count >= 2
        let dividerWidth: CGFloat = isSplit ? 2 : 0
        let tileWidth = (size.width - dividerWidth) / CGFloat(tileIDs.count)

        for (idx, wid) in tileIDs.enumerated() {
            let x = CGFloat(idx) * (tileWidth + dividerWidth)
            let tileLayer = CALayer()
            tileLayer.frame = CGRect(x: x, y: 0, width: tileWidth, height: size.height)
            tileLayer.masksToBounds = true
            tileLayer.minificationFilter = .trilinear

            if showThumbnails, let image = thumbnailProvider(wid) {
                tileLayer.contents = image
                tileLayer.contentsGravity = .resizeAspectFill
            } else {
                let pid = (idx < space.fullscreenPIDs.count ? space.fullscreenPIDs[idx] : nil)
                    ?? renderedWindows.first(where: { $0.id == wid })?.pid
                populateFullscreenPlaceholder(tileLayer, pid: pid)
            }
            windowsLayer.addSublayer(tileLayer)
            miniWindowLayers[wid] = tileLayer
        }

        if isSplit {
            let divider = CALayer()
            divider.frame = CGRect(x: tileWidth, y: 0, width: dividerWidth, height: size.height)
            divider.backgroundColor = NSColor.black.cgColor
            windowsLayer.addSublayer(divider)
            splitDividerLayer = divider
        }
    }

    private func populateMiniWindowPlaceholder(_ layer: CALayer, pid: pid_t) {
        layer.backgroundColor = resolvedCGColor(OverlayColors.spaceMiniWindowBody)
        let titleBar = CALayer()
        let barH = min(max(layer.bounds.height * 0.14, 3), 6)
        titleBar.frame = CGRect(x: 0, y: 0, width: layer.bounds.width, height: barH)
        titleBar.backgroundColor = resolvedCGColor(OverlayColors.spaceMiniWindowTitleBar)
        layer.addSublayer(titleBar)

        let iconSide = min(min(layer.bounds.width, layer.bounds.height - barH) * 0.55, 22)
        if iconSide >= 8, let icon = AppIconCache.shared.icon(for: pid) {
            let iconLayer = CALayer()
            iconLayer.contents = icon
            iconLayer.contentsGravity = .resizeAspect
            iconLayer.frame = CGRect(
                x: (layer.bounds.width - iconSide) / 2,
                y: barH + (layer.bounds.height - barH - iconSide) / 2,
                width: iconSide,
                height: iconSide
            )
            layer.addSublayer(iconLayer)
        }
    }

    private func populateFullscreenPlaceholder(_ layer: CALayer, pid: pid_t?) {
        layer.backgroundColor = resolvedCGColor(OverlayColors.thumbnailPlaceholder)
        let iconSide = min(min(layer.bounds.width, layer.bounds.height) * 0.45, 36)
        let appIcon = pid.flatMap { AppIconCache.shared.icon(for: $0) }
        let iconImage: NSImage? = appIcon
            ?? NSImage(systemSymbolName: "macwindow", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 22, weight: .regular))
        if let iconImage {
            let iconLayer = CALayer()
            iconLayer.contents = iconImage
            iconLayer.contentsGravity = .resizeAspect
            iconLayer.opacity = appIcon != nil ? 1.0 : 0.45
            iconLayer.frame = CGRect(
                x: (layer.bounds.width - iconSide) / 2,
                y: (layer.bounds.height - iconSide) / 2,
                width: iconSide,
                height: iconSide
            )
            layer.addSublayer(iconLayer)
        }
    }

    private func updateMiniWindowAppearances() {
        for layer in miniWindowLayers.values where layer.contents == nil {
            layer.borderColor = resolvedCGColor(OverlayColors.spaceMiniWindowBorder)
            layer.backgroundColor = resolvedCGColor(
                space.kind == .fullscreen ? OverlayColors.thumbnailPlaceholder : OverlayColors.spaceMiniWindowBody
            )
        }
    }

    // MARK: 状态与外观

    private func updateAppearanceState() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        fallbackGradient.colors = [
            resolvedCGColor(OverlayColors.spaceFallbackTop),
            resolvedCGColor(OverlayColors.spaceFallbackBottom),
        ]

        // 蓝色高亮边框标示当前系统活跃桌面；显式筛选其他桌面时显示协调的强调边框与右上角筛选徽章。
        if visuallyCurrent {
            thumbContainer.layer?.borderWidth = 3
            thumbContainer.layer?.borderColor = resolvedCGColor(.controlAccentColor)
        } else if isExplicitlyFiltered {
            thumbContainer.layer?.borderWidth = 2
            thumbContainer.layer?.borderColor = resolvedCGColor(NSColor.controlAccentColor.withAlphaComponent(0.75))
        } else if isHovered {
            thumbContainer.layer?.borderWidth = 1.5
            thumbContainer.layer?.borderColor = resolvedCGColor(OverlayColors.spaceHoverBorder)
        } else {
            thumbContainer.layer?.borderWidth = 0.5
            thumbContainer.layer?.borderColor = resolvedCGColor(OverlayColors.spaceIdleBorder)
        }

        thumbContainer.layer?.shadowColor = NSColor.black.cgColor
        thumbContainer.layer?.shadowOpacity = effectiveAppearance.isDark ? (isHovered ? 0.55 : 0.38) : (isHovered ? 0.30 : 0.20)
        thumbContainer.layer?.shadowRadius = isHovered ? 10 : 6
        thumbContainer.layer?.shadowOffset = CGSize(width: 0, height: 2)

        shortcutBadge.isHidden = !isHovered || displayIndex >= 9
        shortcutBadge.layer?.backgroundColor = resolvedCGColor(OverlayColors.spaceChipBackground)
        shortcutBadge.layer?.borderWidth = 0.5
        shortcutBadge.layer?.borderColor = resolvedCGColor(OverlayColors.spaceChipBorder)

        filterButton.isHidden = !canToggleFilter || (!isHovered && !isExplicitlyFiltered)
        let filterSymbol: String
        let filterLabel: String
        if isExplicitlyFiltered {
            filterSymbol = "line.3.horizontal.decrease.circle.fill"
            filterLabel = String(localized: "取消筛选")
        } else if space.isCurrent && isShowingThisSpace {
            filterSymbol = "square.grid.2x2"
            filterLabel = String(localized: "显示全部桌面")
        } else {
            filterSymbol = "line.3.horizontal.decrease"
            filterLabel = String(localized: "仅显示此桌面的窗口")
        }
        filterIcon.image = NSImage(systemSymbolName: filterSymbol, accessibilityDescription: filterLabel)
        filterButton.toolTip = filterLabel
        if isExplicitlyFiltered {
            filterButton.layer?.backgroundColor = resolvedCGColor(.controlAccentColor)
            filterIcon.contentTintColor = .white
            filterButton.layer?.borderWidth = 0
        } else {
            filterButton.layer?.backgroundColor = resolvedCGColor(isFilterHovered ? OverlayColors.spaceChipHoverBackground : OverlayColors.spaceChipBackground)
            filterIcon.contentTintColor = OverlayColors.text(alpha: 0.92)
            filterButton.layer?.borderWidth = 0.5
            filterButton.layer?.borderColor = resolvedCGColor(OverlayColors.spaceChipBorder)
        }

        // 深色下文字加轻阴影保证在壁纸上可读，浅色下直接用深色文字（贴近截图清爽效果）。
        titleLabel.shadow = effectiveAppearance.isDark ? OverlayColors.shadow(for: self) : nil

        CATransaction.commit()
    }

    // MARK: 鼠标交互

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateFilterHover(event)
    }

    override func mouseMoved(with event: NSEvent) {
        isHovered = true
        updateFilterHover(event)
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isFilterHovered = false
    }

    private func updateFilterHover(_ event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let inThumb = thumbContainer.convert(point, from: self)
        isFilterHovered = !filterButton.isHidden && filterButton.frame.insetBy(dx: -3, dy: -3).contains(inThumb)
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point) else { return }
        let inThumb = thumbContainer.convert(point, from: self)
        if !filterButton.isHidden, filterButton.frame.insetBy(dx: -3, dy: -3).contains(inThumb) {
            onToggleFilter?()
            return
        }
        onSelect?(event.modifierFlags.contains(.option))
    }

    override func rightMouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point) else { return }
        onToggleFilter?()
    }
}

/// 顶部多桌面条下方的桌面范围切换 / 筛选复位胶囊（如"显示全部桌面 (0)"、"全部桌面 · 仅当前桌面 (0)"、"仅显示「桌面 1」 · 全部桌面 (0)"）。
private final class SpaceScopePill: NSView {
    enum Mode {
        /// 当前仅显示本桌面，点击查看全部桌面。
        case showAll
        /// 正在显示全部桌面，点击切回仅当前桌面。
        case showCurrent(isOverride: Bool)
        /// 正在筛选特定其他桌面，点击切回全部桌面或当前桌面。
        case filteredSpace(title: String, resetToAll: Bool)
    }

    var onTap: (() -> Void)?

    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private var tracking: NSTrackingArea?
    private var isHovered = false { didSet { if isHovered != oldValue { updateColors() } } }
    private var isAccentIcon = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.borderWidth = 0.5

        iconView.symbolConfiguration = .init(pointSize: 11.5, weight: .semibold)
        iconView.imageScaling = .scaleProportionallyDown

        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = OverlayColors.text(alpha: 0.90)
        label.alignment = .center
        label.lineBreakMode = .byTruncatingMiddle

        addSubview(iconView)
        addSubview(label)
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    func configure(mode: Mode) -> CGFloat {
        switch mode {
        case .showAll:
            isAccentIcon = false
            iconView.image = NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: nil)
            label.stringValue = String(localized: "显示全部桌面 (0)")
        case let .showCurrent(isOverride):
            isAccentIcon = isOverride
            iconView.image = NSImage(
                systemSymbolName: isOverride ? "square.grid.2x2.fill" : "line.3.horizontal.decrease.circle",
                accessibilityDescription: nil
            )
            label.stringValue = isOverride
                ? String(localized: "全部桌面 · 仅当前桌面 (0)")
                : String(localized: "仅显示当前桌面 (0)")
        case let .filteredSpace(title, resetToAll):
            isAccentIcon = true
            iconView.image = NSImage(systemSymbolName: "line.3.horizontal.decrease.circle.fill", accessibilityDescription: nil)
            label.stringValue = resetToAll
                ? String(localized: "仅显示「\(title)」 · 全部桌面 (0)")
                : String(localized: "仅显示「\(title)」 · 返回当前桌面 (0)")
        }
        updateColors()
        let textW = ceil(label.intrinsicContentSize.width)
        return textW + 28 + 14
    }

    override func layout() {
        super.layout()
        let iconSide: CGFloat = 14
        iconView.frame = CGRect(x: 10, y: (bounds.height - iconSide) / 2, width: iconSide, height: iconSide)
        let textH = label.intrinsicContentSize.height
        label.frame = CGRect(x: 28, y: (bounds.height - textH) / 2, width: max(bounds.width - 38, 20), height: textH)
    }

    private func updateColors() {
        layer?.backgroundColor = resolvedCGColor(isHovered ? OverlayColors.spaceChipHoverBackground : OverlayColors.spaceChipBackground)
        layer?.borderColor = resolvedCGColor(OverlayColors.spaceChipBorder)
        iconView.contentTintColor = isAccentIcon ? .controlAccentColor : OverlayColors.text(alpha: isHovered ? 0.92 : 0.76)
        label.textColor = OverlayColors.text(alpha: (isHovered || isAccentIcon) ? 0.94 : 0.84)
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) {
            onTap?()
        }
    }
}

/// 固定在顶部多桌面条最右侧的轻量圆形 `+` 新建桌面按钮（贴近系统调度中心右上角新建入口）。
private final class SpaceAddButtonView: NSView {
    var onCreate: (() -> Void)?

    private let plusIcon = NSImageView()
    private var tracking: NSTrackingArea?
    private var isHovered = false { didSet { if isHovered != oldValue { updateState() } } }
    private var isPressed = false { didSet { if isPressed != oldValue { updateState() } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.borderWidth = 1

        plusIcon.image = NSImage(systemSymbolName: "plus", accessibilityDescription: String(localized: "新建桌面"))
        plusIcon.symbolConfiguration = .init(pointSize: 16, weight: .medium)
        plusIcon.imageScaling = .scaleProportionallyDown

        toolTip = String(localized: "新建桌面 (⌘N)")
        addSubview(plusIcon)
        updateState()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateState()
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = min(bounds.width, bounds.height) / 2
        let iconSide: CGFloat = 18
        plusIcon.frame = CGRect(
            x: ((bounds.width - iconSide) / 2).rounded(),
            y: ((bounds.height - iconSide) / 2).rounded(),
            width: iconSide,
            height: iconSide
        )
    }

    private func updateState() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let bg = (isHovered || isPressed) ? OverlayColors.spaceAddHoverBackground : OverlayColors.spaceAddBackground
        let border = isHovered ? OverlayColors.spaceHoverBorder : OverlayColors.spaceAddBorder
        layer?.backgroundColor = resolvedCGColor(bg)
        layer?.borderColor = resolvedCGColor(border)
        layer?.borderWidth = isHovered ? 1.5 : 1
        plusIcon.contentTintColor = OverlayColors.text(alpha: isHovered ? 0.98 : 0.78)
        CATransaction.commit()
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false; isPressed = false }
    override func mouseDown(with event: NSEvent) { isPressed = true }
    override func mouseUp(with event: NSEvent) {
        isPressed = false
        if bounds.contains(convert(event.locationInWindow, from: nil)) {
            onCreate?()
        }
    }
}

/// 牌堆覆盖层顶部的多桌面条：完整还原 macOS 调度中心顶栏视觉并支持点击切换、按桌面筛选与新建桌面。
final class SpacesBarView: NSView {
    var onSelectSpace: ((SpaceInfo, _ optionPressed: Bool) -> Void)?
    var onSetFilter: ((DeckSpaceFilter) -> Void)?
    var onCreateSpace: (() -> Void)?
    var onBackgroundClick: (() -> Void)?

    private let backdropView = FlippedClickCanvas()
    private let separatorView = NSView()
    private let scrollView = NSScrollView()
    private let contentCanvas = FlippedClickCanvas()
    private let addButton = SpaceAddButtonView()
    private let scopePill = SpaceScopePill()

    private var itemViews: [UInt64: SpaceThumbnailItemView] = [:]
    private var orderedIDs: [UInt64] = []
    private var previewHighlightedSpaceID: UInt64?
    private(set) var barHeight: CGFloat = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true

        backdropView.wantsLayer = true
        separatorView.wantsLayer = true

        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.contentView.drawsBackground = false
        scrollView.documentView = contentCanvas

        backdropView.onBackgroundClick = { [weak self] in self?.onBackgroundClick?() }
        contentCanvas.onBackgroundClick = { [weak self] in self?.onBackgroundClick?() }
        addButton.onCreate = { [weak self] in self?.onCreateSpace?() }
        scopePill.isHidden = true

        addSubview(backdropView)
        addSubview(scrollView)
        addSubview(addButton)
        addSubview(scopePill)
        addSubview(separatorView)
        applyColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    private func applyColors() {
        backdropView.layer?.backgroundColor = resolvedCGColor(OverlayColors.spacesBarBackdrop)
        separatorView.layer?.backgroundColor = resolvedCGColor(OverlayColors.spacesBarSeparator)
    }

    /// 按当前屏幕桌面列表与窗口快照更新顶部多桌面条布局与缩略图，并返回占用的高度。
    @discardableResult
    func apply(
        spaces: [SpaceInfo],
        activeFilter: DeckSpaceFilter,
        defaultFilter: DeckSpaceFilter,
        canShowAllSpaces: Bool,
        screen: NSScreen,
        snapshot: CatalogSnapshot,
        showThumbnails: Bool,
        containerWidth: CGFloat,
        topSafeInset: CGFloat,
        wallpaperProvider: (UInt64) -> CGImage?,
        thumbnailProvider: (CGWindowID) -> CGImage?
    ) -> CGFloat {
        let aspect = screen.frame.height > 0 ? screen.frame.width / screen.frame.height : 16.0 / 10.0
        let pillConfig: (mode: SpaceScopePill.Mode, targetFilter: DeckSpaceFilter)? = {
            guard spaces.count > 1 else { return nil }
            switch activeFilter {
            case .currentSpace:
                guard canShowAllSpaces else { return nil }
                return (.showAll, .allSpaces)
            case .allSpaces:
                return (.showCurrent(isOverride: defaultFilter == .currentSpace), .currentSpace)
            case let .space(id):
                guard let filteredSpace = spaces.first(where: { $0.id == id }) else { return nil }
                let title = Self.localizedTitle(for: filteredSpace)
                return (.filteredSpace(title: title, resetToAll: canShowAllSpaces), canShowAllSpaces ? .allSpaces : .currentSpace)
            }
        }()

        let layout = SpacesBarLayout.compute(SpacesBarLayoutInput(
            spaceCount: spaces.count,
            containerWidth: containerWidth,
            screenAspect: aspect,
            topSafeInset: topSafeInset,
            showsFilterReset: pillConfig != nil,
            showsAddButton: true
        ))

        barHeight = layout.barHeight
        frame = CGRect(x: 0, y: 0, width: containerWidth, height: barHeight)
        backdropView.frame = bounds
        separatorView.frame = CGRect(x: 0, y: max(0, barHeight - 1), width: containerWidth, height: 1)

        let scrollHeight = pillConfig != nil
            ? max(0, (layout.resetPillFrame?.minY ?? barHeight) - 2)
            : max(0, barHeight - 1)
        scrollView.frame = CGRect(x: 0, y: 0, width: layout.scrollViewportWidth, height: scrollHeight)
        scrollView.hasHorizontalScroller = layout.needsHorizontalScroll
        contentCanvas.frame = CGRect(x: 0, y: 0, width: layout.contentWidth, height: scrollHeight)

        let screenAXFrame = CoordinateConverter.axRect(fromCocoa: screen.frame)
        let hiddenPIDs = Set(snapshot.apps.filter(\.isHidden).map(\.pid))

        // 复用已有的桌面项视图，避免后台目录更新时打断悬停状态。
        previewHighlightedSpaceID = nil
        var nextViews: [UInt64: SpaceThumbnailItemView] = [:]
        orderedIDs = spaces.map(\.id)
        for (idx, space) in spaces.enumerated() {
            guard idx < layout.items.count else { continue }
            let spec = layout.items[idx]
            let itemView = itemViews[space.id] ?? SpaceThumbnailItemView(space: space, displayIndex: idx)
            let spaceTitle = Self.localizedTitle(for: space)
            let spaceWindows = space.windowIDs.compactMap { snapshot.windows[$0] }
            let isExplicitlyFiltered = activeFilter == .space(space.id) && !space.isCurrent
            let isShowingThisSpace = SpaceShortcutResolver.isSpaceShown(space, activeFilter: activeFilter)
            let toggled = SpaceShortcutResolver.toggledFilter(
                for: space,
                activeFilter: activeFilter,
                defaultFilter: defaultFilter,
                canShowAllSpaces: canShowAllSpaces
            )
            itemView.configure(
                space: space,
                displayIndex: idx,
                spec: spec,
                title: spaceTitle,
                isExplicitlyFiltered: isExplicitlyFiltered,
                isShowingThisSpace: isShowingThisSpace,
                canToggleFilter: spaces.count > 1 && toggled != nil,
                screenAXFrame: screenAXFrame,
                wallpaper: wallpaperProvider(space.id),
                windows: spaceWindows,
                hiddenPIDs: hiddenPIDs,
                showThumbnails: showThumbnails,
                thumbnailProvider: thumbnailProvider
            )
            itemView.onSelect = { [weak self] optionPressed in
                self?.onSelectSpace?(space, optionPressed)
            }
            itemView.onToggleFilter = { [weak self] in
                guard let toggled else { return }
                self?.onSetFilter?(toggled)
            }
            nextViews[space.id] = itemView
        }

        for (id, oldView) in itemViews where nextViews[id] == nil {
            oldView.removeFromSuperview()
        }
        let orderedViews: [NSView] = orderedIDs.compactMap { nextViews[$0] }
        if contentCanvas.subviews.count != orderedViews.count
            || !zip(contentCanvas.subviews, orderedViews).allSatisfy({ $0 === $1 }) {
            contentCanvas.subviews = orderedViews
        }
        itemViews = nextViews

        if let addRect = layout.addButtonFrame {
            addButton.frame = addRect
            addButton.layoutSubtreeIfNeeded()
            addButton.isHidden = false
        } else {
            addButton.isHidden = true
        }

        if let pillConfig, let pillRect = layout.resetPillFrame {
            let fittingW = min(max(scopePill.configure(mode: pillConfig.mode), 130), containerWidth - 48)
            scopePill.frame = CGRect(
                x: ((containerWidth - fittingW) / 2).rounded(),
                y: pillRect.minY,
                width: fittingW.rounded(),
                height: pillRect.height
            )
            scopePill.onTap = { [weak self] in
                self?.onSetFilter?(pillConfig.targetFilter)
            }
            scopePill.isHidden = false
        } else {
            scopePill.onTap = nil
            scopePill.isHidden = true
        }

        // 若启用了横向滚动，自动滚到当前桌面可见。
        if layout.needsHorizontalScroll,
           let current = spaces.first(where: \.isCurrent),
           let view = itemViews[current.id] {
            scrollView.contentView.scrollToVisible(view.frame.insetBy(dx: -32, dy: 0))
        }

        return barHeight
    }

    /// 水平滑动轮播预览目标桌面时，即时切换顶部蓝框高亮；传 nil 恢复系统当前桌面高亮。
    func setPreviewHighlightedSpaceID(_ spaceID: UInt64?) {
        guard previewHighlightedSpaceID != spaceID else { return }
        previewHighlightedSpaceID = spaceID
        for (id, view) in itemViews {
            if let spaceID {
                view.setPreviewCurrentOverride(id == spaceID)
            } else {
                view.setPreviewCurrentOverride(nil)
            }
        }
        if let spaceID, let view = itemViews[spaceID], scrollView.hasHorizontalScroller {
            scrollView.contentView.scrollToVisible(view.frame.insetBy(dx: -32, dy: 0))
        }
    }

    func updateThumbnail(_ windowID: CGWindowID, image: CGImage) {
        for view in itemViews.values {
            view.updateWindowThumbnail(windowID, image: image)
        }
    }

    func updateWallpapers(_ provider: (UInt64) -> CGImage?) {
        for (id, view) in itemViews {
            view.updateWallpaper(provider(id))
        }
    }

    static func localizedTitle(for space: SpaceInfo) -> String {
        if !space.title.isEmpty {
            return space.title
        }
        if let num = space.desktopNumber {
            return String(localized: "桌面 \(num)")
        }
        if space.kind == .fullscreen {
            return String(localized: "全屏")
        }
        return String(localized: "桌面 \(space.index + 1)")
    }
}

/// 使用左上角原点的轻量容器视图，确保子视图与子图层均与 AX / 覆盖层坐标系一致。
private final class FlippedBoxView: NSView {
    override var isFlipped: Bool { true }
}

/// 空白处点击收起覆盖层的透明翻转画布。
private final class FlippedClickCanvas: NSView {
    var onBackgroundClick: (() -> Void)?

    override var isFlipped: Bool { true }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        onBackgroundClick?()
    }
}
