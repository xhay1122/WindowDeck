import AppKit
import WindowDeckCore

private final class FlippedContainerView: NSView {
    override var isFlipped: Bool { true }
}

/// 预览画布内的截图视图：使用视图自身 backing layer 承载 CGImage，确保在 flipped 坐标下方向正确、无倒置。
private final class StageImageView: NSView {
    private var image: CGImage?
    private var croppedAspect: CGFloat = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.contentsGravity = .resizeAspectFill
        layer?.minificationFilter = .trilinear
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    func setImage(_ newImage: CGImage?, animated: Bool) {
        if animated, layer?.contents != nil, newImage !== image {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.16
            layer?.add(fade, forKey: "contents")
        }
        image = newImage
        croppedAspect = 0
        if newImage == nil {
            layer?.contents = nil
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard let image, bounds.width > 1, bounds.height > 1 else { return }
        let aspect = bounds.width / bounds.height
        guard abs(aspect - croppedAspect) > 0.01 else { return }
        croppedAspect = aspect
        layer?.contents = ThumbnailView.crop(image, toAspect: aspect)
    }
}

/// 浏览器标签页视图的右侧固定预览面板：展示当前选中/悬停标签的网站图标、完整标题、页面缩略图（或未访问占位卡）及完整 URL。
final class BrowserTabPreviewPane: NSView {
    struct DisplayItem {
        var tab: BrowserTab
        var window: BrowserWindowTabs
        var windowNumber: Int?
        var icon: NSImage?
        var isActive: Bool
        var badges: [String]
        var preview: BrowserTabPreview?
        var hasScreenRecordingPermission: Bool
        var isMinimized: Bool
    }

    var onActivate: ((BrowserTab, BrowserWindowTabs) -> Void)?
    var onScrollWheel: ((NSEvent) -> Void)?

    private var item: DisplayItem?
    private var tracking: NSTrackingArea?
    private var isHovered = false { didSet { if isHovered != oldValue { updateColors() } } }
    private var hasCustomIcon = false

    // 头部
    private let iconBacking = FlippedContainerView()
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let metaLabel = NSTextField(labelWithString: "")

    // 预览画布（16:10）
    private let stageView = FlippedContainerView()
    private let stageImageView = StageImageView()
    private let placeholderView = FlippedContainerView()
    private let placeholderIconBacking = FlippedContainerView()
    private let placeholderIconView = NSImageView()
    private let placeholderHostLabel = NSTextField(labelWithString: "")
    private let placeholderHintLabel = NSTextField(labelWithString: "")
    private let statusPill = FlippedContainerView()
    private let statusDot = FlippedContainerView()
    private let statusLabel = NSTextField(labelWithString: "")

    // 底部
    private let urlLabel = NSTextField(labelWithString: "")
    private let divider = FlippedContainerView()
    private let hintLabel = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 16
        layer?.borderWidth = 0.5

        iconBacking.wantsLayer = true
        iconBacking.layer?.cornerRadius = 7
        iconView.wantsLayer = true
        iconView.symbolConfiguration = .init(pointSize: 15, weight: .medium)
        iconBacking.addSubview(iconView)

        titleLabel.maximumNumberOfLines = 2
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.cell?.wraps = true
        titleLabel.cell?.truncatesLastVisibleLine = true

        metaLabel.maximumNumberOfLines = 1
        metaLabel.lineBreakMode = .byTruncatingTail

        stageView.wantsLayer = true
        stageView.layer?.cornerRadius = 10
        stageView.layer?.masksToBounds = true
        stageView.layer?.borderWidth = 0.5
        stageView.addSubview(stageImageView)

        placeholderIconBacking.wantsLayer = true
        placeholderIconBacking.layer?.cornerRadius = 14
        placeholderIconView.wantsLayer = true
        placeholderIconView.symbolConfiguration = .init(pointSize: 24, weight: .regular)
        placeholderIconBacking.addSubview(placeholderIconView)

        placeholderHostLabel.alignment = .center
        placeholderHostLabel.maximumNumberOfLines = 1
        placeholderHostLabel.lineBreakMode = .byTruncatingTail

        placeholderHintLabel.alignment = .center
        placeholderHintLabel.maximumNumberOfLines = 2
        placeholderHintLabel.lineBreakMode = .byWordWrapping
        placeholderHintLabel.cell?.wraps = true

        [placeholderIconBacking, placeholderHostLabel, placeholderHintLabel].forEach(placeholderView.addSubview)
        stageView.addSubview(placeholderView)

        statusPill.wantsLayer = true
        statusPill.layer?.cornerRadius = 10
        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 3
        statusLabel.maximumNumberOfLines = 1
        statusLabel.lineBreakMode = .byClipping
        [statusDot, statusLabel].forEach(statusPill.addSubview)
        stageView.addSubview(statusPill)

        urlLabel.maximumNumberOfLines = 2
        urlLabel.lineBreakMode = .byTruncatingMiddle
        urlLabel.cell?.wraps = true
        urlLabel.cell?.truncatesLastVisibleLine = true

        divider.wantsLayer = true

        hintLabel.maximumNumberOfLines = 1
        hintLabel.lineBreakMode = .byTruncatingTail

        [iconBacking, titleLabel, metaLabel, stageView, urlLabel, divider, hintLabel].forEach(addSubview)
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    override func scrollWheel(with event: NSEvent) {
        onScrollWheel?(event)
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        guard let item, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onActivate?(item.tab, item.window)
    }

    func update(_ item: DisplayItem?) {
        let sameTab = self.item?.tab.id == item?.tab.id && self.item?.window.id == item?.window.id
        self.item = item
        guard let item else {
            isHidden = true
            return
        }
        isHidden = false

        // 图标
        if let icon = item.icon {
            hasCustomIcon = true
            icon.isTemplate = false
            iconView.image = icon
            iconView.imageScaling = .scaleProportionallyUpOrDown
            iconView.layer?.cornerRadius = 5
            iconView.layer?.masksToBounds = true

            placeholderIconView.image = icon
            placeholderIconView.imageScaling = .scaleProportionallyUpOrDown
            placeholderIconView.layer?.cornerRadius = 10
            placeholderIconView.layer?.masksToBounds = true
        } else {
            hasCustomIcon = false
            let globe = NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
            iconView.image = globe
            iconView.imageScaling = .scaleProportionallyDown
            iconView.layer?.cornerRadius = 0
            iconView.layer?.masksToBounds = false

            placeholderIconView.image = globe
            placeholderIconView.imageScaling = .scaleProportionallyDown
            placeholderIconView.layer?.cornerRadius = 0
            placeholderIconView.layer?.masksToBounds = false
        }

        // 标题与元信息
        let title = item.tab.title.isEmpty ? item.tab.url : item.tab.title
        titleLabel.attributedStringValue = NSAttributedString(
            string: title,
            attributes: [.font: NSFont.systemFont(ofSize: 15, weight: .semibold), .foregroundColor: OverlayColors.text()]
        )

        let meta = NSMutableAttributedString()
        let baseAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: OverlayColors.text(alpha: 0.65)]
        meta.append(NSAttributedString(string: item.tab.displayHost, attributes: baseAttrs))
        if let n = item.windowNumber {
            meta.append(NSAttributedString(string: "  ·  " + String(localized: "窗口 \(n)"), attributes: baseAttrs))
        }
        if item.isActive {
            meta.append(NSAttributedString(string: "  ·  " + String(localized: "当前标签"), attributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
                .foregroundColor: NSColor.controlAccentColor,
            ]))
        }
        for badge in item.badges {
            meta.append(NSAttributedString(string: "  ·  " + badge, attributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
                .foregroundColor: OverlayColors.text(alpha: 0.55),
            ]))
        }
        metaLabel.attributedStringValue = meta

        // 预览画面或占位态
        if let preview = item.preview {
            stageImageView.isHidden = false
            stageImageView.setImage(preview.image, animated: sameTab)
            placeholderView.isHidden = true
            statusPill.isHidden = false

            statusDot.isHidden = !preview.isLive
            let statusText = preview.isLive ? String(localized: "实时画面") : Self.relativeAgeText(from: preview.capturedAt)
            statusLabel.attributedStringValue = NSAttributedString(
                string: statusText,
                attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: OverlayColors.text(alpha: 0.92)]
            )
        } else {
            stageImageView.setImage(nil, animated: false)
            stageImageView.isHidden = true
            placeholderView.isHidden = false
            statusPill.isHidden = true

            let centered = NSMutableParagraphStyle()
            centered.alignment = .center
            centered.lineBreakMode = .byTruncatingTail
            placeholderHostLabel.attributedStringValue = NSAttributedString(
                string: item.tab.displayHost,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 14, weight: .semibold),
                    .foregroundColor: OverlayColors.text(alpha: 0.85),
                    .paragraphStyle: centered,
                ]
            )
            let reason: String
            if !item.hasScreenRecordingPermission {
                reason = String(localized: "授予「屏幕录制」权限后可预览页面画面")
            } else if item.isMinimized {
                reason = String(localized: "窗口已最小化，暂无法截取实时画面")
            } else if item.isActive {
                reason = String(localized: "正在获取当前页面画面…")
            } else {
                reason = String(localized: "未访问过的后台标签\n切换查看后将自动缓存预览")
            }
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            paragraph.lineSpacing = 3
            placeholderHintLabel.attributedStringValue = NSAttributedString(
                string: reason,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 12),
                    .foregroundColor: OverlayColors.text(alpha: 0.55),
                    .paragraphStyle: paragraph,
                ]
            )
        }

        // URL 与快捷键提示
        urlLabel.attributedStringValue = NSAttributedString(
            string: item.tab.url,
            attributes: [.font: NSFont.systemFont(ofSize: 11.5), .foregroundColor: OverlayColors.text(alpha: 0.56)]
        )
        hintLabel.attributedStringValue = NSAttributedString(
            string: String(localized: "点击预览或按 ↵ 切换  ·  ⌘W 关闭标签"),
            attributes: [.font: NSFont.systemFont(ofSize: 11.5, weight: .medium), .foregroundColor: OverlayColors.text(alpha: 0.5)]
        )

        updateColors()
        needsLayout = true
    }

    private func updateColors() {
        layer?.backgroundColor = resolvedCGColor(OverlayColors.panel(alpha: 0.62))
        layer?.borderColor = resolvedCGColor(isHovered ? OverlayColors.hoverBorder : OverlayColors.panelBorder)

        iconBacking.layer?.backgroundColor = resolvedCGColor(OverlayColors.iconButton(alpha: hasCustomIcon ? 0.08 : 0.14))
        iconView.contentTintColor = hasCustomIcon ? nil : (item?.isActive == true ? .controlAccentColor : OverlayColors.text(alpha: 0.7))

        stageView.layer?.backgroundColor = resolvedCGColor(OverlayColors.thumbnailPlaceholder)
        stageView.layer?.borderColor = resolvedCGColor(isHovered ? OverlayColors.hoverBorder : OverlayColors.idleBorder)

        placeholderIconBacking.layer?.backgroundColor = resolvedCGColor(OverlayColors.iconButton(alpha: 0.14))
        placeholderIconView.contentTintColor = hasCustomIcon ? nil : OverlayColors.text(alpha: 0.65)

        statusPill.layer?.backgroundColor = resolvedCGColor(OverlayColors.badgeBackground)
        statusDot.layer?.backgroundColor = resolvedCGColor(.systemGreen)
        divider.layer?.backgroundColor = resolvedCGColor(OverlayColors.panelBorder)
    }

    override func layout() {
        super.layout()
        let pad: CGFloat = 16
        let innerW = max(0, bounds.width - pad * 2)

        // 1. 头部：图标 + 标题（最多 2 行）+ 元信息
        let iconBox: CGFloat = 30
        let iconSide: CGFloat = hasCustomIcon ? 22 : 18
        iconBacking.frame = NSRect(x: pad, y: pad + 2, width: iconBox, height: iconBox)
        iconView.frame = NSRect(x: (iconBox - iconSide) / 2, y: (iconBox - iconSide) / 2, width: iconSide, height: iconSide)

        let textX = pad + iconBox + 10
        let textW = max(0, bounds.width - pad - textX)
        titleLabel.preferredMaxLayoutWidth = textW
        let titleSize = titleLabel.sizeThatFits(NSSize(width: textW, height: 42))
        let titleH = min(ceil(titleSize.height), 40)
        titleLabel.frame = NSRect(x: textX, y: pad, width: textW, height: titleH)

        let metaH = ceil(metaLabel.intrinsicContentSize.height)
        metaLabel.frame = NSRect(x: textX, y: titleLabel.frame.maxY + 4, width: textW, height: metaH)
        let headerBottom = max(iconBacking.frame.maxY, metaLabel.frame.maxY)

        // 2. 底部固定区域（自下而上计算，保证预览图吃到剩余空间）
        let hintH = ceil(hintLabel.intrinsicContentSize.height)
        hintLabel.frame = NSRect(x: pad, y: bounds.height - pad - hintH, width: innerW, height: hintH)
        divider.frame = NSRect(x: pad, y: hintLabel.frame.minY - 10, width: innerW, height: 0.5)

        urlLabel.preferredMaxLayoutWidth = innerW
        let urlSize = urlLabel.sizeThatFits(NSSize(width: innerW, height: 34))
        let urlH = min(ceil(urlSize.height), 32)
        urlLabel.frame = NSRect(x: pad, y: divider.frame.minY - 10 - urlH, width: innerW, height: urlH)

        // 3. 中间预览画布
        let stageTop = headerBottom + 14
        let stageBottom = urlLabel.frame.minY - 12
        let stageH = max(80, stageBottom - stageTop)
        stageView.frame = NSRect(x: pad, y: stageTop, width: innerW, height: stageH)
        stageImageView.frame = stageView.bounds

        // 4. 占位视图（居中：大图标 → 域名 → 说明）
        placeholderView.frame = stageView.bounds
        let pBox: CGFloat = 56
        let pIconSide: CGFloat = hasCustomIcon ? 36 : 28
        let pHostH = ceil(placeholderHostLabel.intrinsicContentSize.height)
        let pHintMaxW = max(0, stageView.bounds.width - 36)
        placeholderHintLabel.preferredMaxLayoutWidth = pHintMaxW
        let pHintH = min(ceil(placeholderHintLabel.sizeThatFits(NSSize(width: pHintMaxW, height: 40)).height), 36)
        let stackH = pBox + 12 + pHostH + 6 + pHintH
        let stackTop = max(12, (stageView.bounds.height - stackH) / 2)
        placeholderIconBacking.frame = NSRect(x: (stageView.bounds.width - pBox) / 2, y: stackTop, width: pBox, height: pBox)
        placeholderIconView.frame = NSRect(x: (pBox - pIconSide) / 2, y: (pBox - pIconSide) / 2, width: pIconSide, height: pIconSide)
        placeholderHostLabel.frame = NSRect(x: 16, y: placeholderIconBacking.frame.maxY + 12, width: max(0, stageView.bounds.width - 32), height: pHostH)
        placeholderHintLabel.frame = NSRect(x: 18, y: placeholderHostLabel.frame.maxY + 6, width: pHintMaxW, height: pHintH)

        // 5. 状态胶囊（右下角）
        if !statusPill.isHidden {
            let textSize = statusLabel.attributedStringValue.size()
            let textW = ceil(textSize.width) + 4
            let textH = ceil(textSize.height)
            let dotSpace: CGFloat = statusDot.isHidden ? 0 : 12
            let pillW = textW + dotSpace + 16
            let pillH: CGFloat = 21
            statusPill.frame = NSRect(x: stageView.bounds.width - pillW - 8, y: stageView.bounds.height - pillH - 8, width: pillW, height: pillH)
            if !statusDot.isHidden {
                statusDot.frame = NSRect(x: 8, y: (pillH - 6) / 2, width: 6, height: 6)
                statusLabel.frame = NSRect(x: 18, y: (pillH - textH) / 2, width: textW, height: textH)
            } else {
                statusLabel.frame = NSRect(x: 8, y: (pillH - textH) / 2, width: textW, height: textH)
            }
        }
    }

    private static func relativeAgeText(from date: Date, now: Date = Date()) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 45 { return String(localized: "刚刚缓存") }
        let minutes = seconds / 60
        if minutes < 60 { return String(localized: "\(minutes) 分钟前缓存") }
        let hours = minutes / 60
        if hours < 24 { return String(localized: "\(hours) 小时前缓存") }
        return String(localized: "\(hours / 24) 天前缓存")
    }
}
