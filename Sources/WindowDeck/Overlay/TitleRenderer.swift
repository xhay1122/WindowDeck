import AppKit
import WindowDeckCore

/// 标题排版：在给定宽度和行数内放下标题。
/// 放不下时先把弱化的公共前后缀收成"…"，再按配置的截断方式截断区分度最高的部分。
@MainActor
enum TitleRenderer {
    struct Result {
        let text: NSAttributedString
        let isTruncated: Bool
    }

    static let horizontalPadding: CGFloat = 8

    static func font(for style: TitleStyle) -> NSFont {
        let weight: NSFont.Weight = switch style.weight {
        case .regular: .regular
        case .medium: .medium
        case .semibold: .semibold
        case .bold: .bold
        }
        return NSFont.systemFont(ofSize: style.fontSize, weight: weight)
    }

    static func secondaryFont(for style: TitleStyle) -> NSFont {
        NSFont.systemFont(ofSize: max(style.fontSize * 0.78, 10), weight: .regular)
    }

    static func lineHeight(for style: TitleStyle) -> CGFloat {
        let layout = NSLayoutManager()
        return ceil(layout.defaultLineHeight(for: font(for: style)))
    }

    static func secondaryLineHeight(for style: TitleStyle) -> CGFloat {
        let layout = NSLayoutManager()
        return ceil(layout.defaultLineHeight(for: secondaryFont(for: style)))
    }

    /// 标题区高度 = 行高 × 行数 + 上下内边距，参与布局计算，大字号不会被裁切。
    static func bandHeight(for style: TitleStyle) -> CGFloat {
        lineHeight(for: style) * CGFloat(style.maxLines) + CGFloat(TitleStyle.verticalPadding) * 2
    }

    static func render(_ title: FormattedTitle, appPrefix: String?, style: TitleStyle, width: CGFloat, alignment: NSTextAlignment) -> Result {
        // 留出 2pt 容差，避免 NSTextField 实际排版比 boundingRect 多换一行。
        let measureWidth = max(width - 2, 20)
        if !title.secondary.isEmpty {
            return renderHierarchical(title, appPrefix: appPrefix, style: style, width: measureWidth, alignment: alignment)
        }
        return renderPlain(title, appPrefix: appPrefix, style: style, width: measureWidth, alignment: alignment)
    }

    private static func renderPlain(_ title: FormattedTitle, appPrefix: String?, style: TitleStyle, width: CGFloat, alignment: NSTextAlignment) -> Result {
        let maxHeight = lineHeight(for: style) * CGFloat(style.maxLines) + 1

        func build(prefix: String, core: String, suffix: String) -> NSAttributedString {
            buildPrimary(prefix: prefix, core: core, suffix: suffix, isPlaceholder: title.isPlaceholder, appPrefix: appPrefix, style: style, alignment: alignment)
        }

        func fits(_ s: NSAttributedString) -> Bool {
            fitsHeight(s, width: width, maxHeight: maxHeight)
        }

        let full = build(prefix: title.prefix, core: title.core, suffix: title.suffix)
        if fits(full) { return Result(text: full, isTruncated: false) }

        // 1. 公共前后缀收起。
        let prefix = title.prefix.isEmpty ? "" : "…"
        let suffix = title.suffix.isEmpty ? "" : " …"
        let collapsed = build(prefix: prefix, core: title.core, suffix: suffix)
        if fits(collapsed) { return Result(text: collapsed, isTruncated: true) }

        // 2. 二分查找能放下的最多字符数。
        let best = fitTruncated(title.core, mode: style.truncation) { core in
            build(prefix: prefix, core: core, suffix: suffix)
        } fits: { fits($0) }
        return Result(text: best, isTruncated: true)
    }

    /// 主次分层排版：多行模式下主标题占上方（高亮大字），次要信息占最后一行（小号浅色）；
    /// 单行模式下同行展示，空间不足时优先保住主标题。
    private static func renderHierarchical(_ title: FormattedTitle, appPrefix: String?, style: TitleStyle, width: CGFloat, alignment: NSTextAlignment) -> Result {
        let primaryLineH = lineHeight(for: style)
        let secondaryLineH = secondaryLineHeight(for: style)

        if style.maxLines == 1 {
            let maxHeight = primaryLineH + 1

            func buildInline(prefix: String, core: String, suffix: String, secondary: String?) -> NSAttributedString {
                let s = buildPrimary(prefix: prefix, core: core, suffix: suffix, isPlaceholder: title.isPlaceholder, appPrefix: appPrefix, style: style, alignment: alignment)
                if let secondary, !secondary.isEmpty {
                    let paragraph = makeParagraph(alignment: alignment)
                    s.append(NSAttributedString(string: "  ·  ", attributes: [
                        .font: secondaryFont(for: style),
                        .foregroundColor: OverlayColors.text(alpha: 0.4),
                        .paragraphStyle: paragraph,
                    ]))
                    s.append(NSAttributedString(string: secondary, attributes: secondaryAttributes(style: style, alignment: alignment)))
                }
                return s
            }

            let full = buildInline(prefix: title.prefix, core: title.core, suffix: title.suffix, secondary: title.secondary)
            if fitsHeight(full, width: width, maxHeight: maxHeight) {
                return Result(text: full, isTruncated: false)
            }

            let prefix = title.prefix.isEmpty ? "" : "…"
            let suffix = title.suffix.isEmpty ? "" : " …"
            let collapsed = buildInline(prefix: prefix, core: title.core, suffix: suffix, secondary: title.secondary)
            if fitsHeight(collapsed, width: width, maxHeight: maxHeight) {
                return Result(text: collapsed, isTruncated: true)
            }

            // 优先保住完整主标题，仅截断次要部分。
            let primaryOnly = buildInline(prefix: prefix, core: title.core, suffix: suffix, secondary: nil)
            if fitsHeight(primaryOnly, width: width, maxHeight: maxHeight) {
                let minSecondaryChars = 3
                let minimal = buildInline(prefix: prefix, core: title.core, suffix: suffix, secondary: TitleFormatter.truncate(title.secondary, keeping: minSecondaryChars, mode: style.truncation))
                if fitsHeight(minimal, width: width, maxHeight: maxHeight) {
                    let best = fitTruncated(title.secondary, mode: style.truncation) { sec in
                        buildInline(prefix: prefix, core: title.core, suffix: suffix, secondary: sec)
                    } fits: { fitsHeight($0, width: width, maxHeight: maxHeight) }
                    return Result(text: best, isTruncated: true)
                }
                return Result(text: primaryOnly, isTruncated: true)
            }

            // 主标题本身也超宽，退回截断主标题。
            let best = fitTruncated(title.core, mode: style.truncation) { core in
                buildInline(prefix: prefix, core: core, suffix: suffix, secondary: nil)
            } fits: { fitsHeight($0, width: width, maxHeight: maxHeight) }
            return Result(text: best, isTruncated: true)
        }

        // 多行模式：主标题最多占 maxLines - 1 行，次要信息固定占最后 1 行。
        let primaryMaxHeight = primaryLineH * CGFloat(style.maxLines - 1) + 1
        let secondaryMaxHeight = secondaryLineH + 1

        var primaryTruncated = false
        let primaryText: NSMutableAttributedString
        let fullPrimary = buildPrimary(prefix: title.prefix, core: title.core, suffix: title.suffix, isPlaceholder: title.isPlaceholder, appPrefix: appPrefix, style: style, alignment: alignment)
        if fitsHeight(fullPrimary, width: width, maxHeight: primaryMaxHeight) {
            primaryText = fullPrimary
        } else {
            primaryTruncated = true
            let prefix = title.prefix.isEmpty ? "" : "…"
            let suffix = title.suffix.isEmpty ? "" : " …"
            let collapsed = buildPrimary(prefix: prefix, core: title.core, suffix: suffix, isPlaceholder: title.isPlaceholder, appPrefix: appPrefix, style: style, alignment: alignment)
            if fitsHeight(collapsed, width: width, maxHeight: primaryMaxHeight) {
                primaryText = collapsed
            } else {
                primaryText = NSMutableAttributedString(attributedString: fitTruncated(title.core, mode: style.truncation) { core in
                    buildPrimary(prefix: prefix, core: core, suffix: suffix, isPlaceholder: title.isPlaceholder, appPrefix: appPrefix, style: style, alignment: alignment)
                } fits: { fitsHeight($0, width: width, maxHeight: primaryMaxHeight) })
            }
        }

        var secondaryTruncated = false
        let secondaryAttrs = secondaryAttributes(style: style, alignment: alignment, spacingBefore: 1)
        let fullSecondary = NSAttributedString(string: title.secondary, attributes: secondaryAttrs)
        let secondaryText: NSAttributedString
        if fitsHeight(fullSecondary, width: width, maxHeight: secondaryMaxHeight) {
            secondaryText = fullSecondary
        } else {
            secondaryTruncated = true
            secondaryText = fitTruncated(title.secondary, mode: style.truncation) { sec in
                NSAttributedString(string: sec, attributes: secondaryAttrs)
            } fits: { fitsHeight($0, width: width, maxHeight: secondaryMaxHeight) }
        }

        let combined = NSMutableAttributedString(attributedString: primaryText)
        combined.append(NSAttributedString(string: "\n", attributes: secondaryAttrs))
        combined.append(secondaryText)
        return Result(text: combined, isTruncated: primaryTruncated || secondaryTruncated)
    }

    private static func makeParagraph(alignment: NSTextAlignment, spacingBefore: CGFloat = 0) -> NSParagraphStyle {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.paragraphSpacingBefore = spacingBefore
        return paragraph
    }

    private static func secondaryAttributes(style: TitleStyle, alignment: NSTextAlignment, spacingBefore: CGFloat = 0) -> [NSAttributedString.Key: Any] {
        [
            .font: secondaryFont(for: style),
            .foregroundColor: OverlayColors.text(alpha: 0.6),
            .paragraphStyle: makeParagraph(alignment: alignment, spacingBefore: spacingBefore),
        ]
    }

    private static func buildPrimary(
        prefix: String,
        core: String,
        suffix: String,
        isPlaceholder: Bool,
        appPrefix: String?,
        style: TitleStyle,
        alignment: NSTextAlignment
    ) -> NSMutableAttributedString {
        let paragraph = makeParagraph(alignment: alignment)
        let main: [NSAttributedString.Key: Any] = [
            .font: font(for: style),
            .foregroundColor: OverlayColors.text(),
            .paragraphStyle: paragraph,
        ]
        let dim: [NSAttributedString.Key: Any] = [
            .font: secondaryFont(for: style),
            .foregroundColor: OverlayColors.text(alpha: 0.55),
            .paragraphStyle: paragraph,
        ]
        let s = NSMutableAttributedString()
        if let appPrefix, !appPrefix.isEmpty {
            s.append(NSAttributedString(string: appPrefix + " · ", attributes: dim))
        }
        if !prefix.isEmpty { s.append(NSAttributedString(string: prefix, attributes: dim)) }
        s.append(NSAttributedString(string: core, attributes: isPlaceholder ? dim.merging([.font: font(for: style)]) { $1 } : main))
        if !suffix.isEmpty { s.append(NSAttributedString(string: suffix, attributes: dim)) }
        return s
    }

    private static func fitsHeight(_ s: NSAttributedString, width: CGFloat, maxHeight: CGFloat) -> Bool {
        let rect = s.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading])
        return ceil(rect.height) <= maxHeight
    }

    private static func fitTruncated(
        _ source: String,
        mode: Truncation,
        build: (String) -> NSAttributedString,
        fits: (NSAttributedString) -> Bool
    ) -> NSAttributedString {
        var low = 0
        var high = source.count
        var best = build("…")
        while low <= high {
            let mid = (low + high) / 2
            let candidate = build(TitleFormatter.truncate(source, keeping: mid, mode: mode))
            if fits(candidate) {
                best = candidate
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return best
    }
}
