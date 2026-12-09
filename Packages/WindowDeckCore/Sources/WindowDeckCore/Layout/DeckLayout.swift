import CoreGraphics
import Foundation

public struct DeckItem: Hashable, Sendable {
    public var appID: pid_t
    /// 按 MRU 排序，第一个是最前面（最近使用）的卡片。
    public var windowIDs: [CGWindowID]
    /// 最前窗口的原始尺寸（pt），用于自适应卡片比例模式。
    public var frontWindowSize: CGSize?

    public init(appID: pid_t, windowIDs: [CGWindowID], frontWindowSize: CGSize? = nil) {
        self.appID = appID
        self.windowIDs = windowIDs
        self.frontWindowSize = frontWindowSize
    }
}

public struct DeckLayoutInput: Sendable {
    public var decks: [DeckItem]
    public var bounds: CGRect
    public var titleBandHeight: CGFloat
    /// 后层卡片在标题区之外露出的内容高度。
    public var contentPeek: CGFloat
    public var maxStackDepth: Int
    /// 牌堆下方"图标 + 应用名"一行的高度。
    public var headerHeight: CGFloat
    /// 卡片高宽比（高 / 宽），默认 10:16。
    public var cardAspect: CGFloat
    public var spacing: CGFloat
    /// 每深一层，左右各收窄的宽度。
    public var layerInset: CGFloat
    /// 小于该宽度时改为纵向滚动。
    public var minCardWidth: CGFloat
    /// 应用很少时避免卡片过大。
    public var maxCardWidth: CGFloat
    /// 按窗口真实比例调整竖屏 / 异形窗口的卡片尺寸（向上借用单元格富余空间，行底线对齐）。
    public var adaptiveCardAspect: Bool

    public init(
        decks: [DeckItem],
        bounds: CGRect,
        titleBandHeight: CGFloat,
        contentPeek: CGFloat,
        maxStackDepth: Int,
        headerHeight: CGFloat = 28,
        cardAspect: CGFloat = 10.0 / 16.0,
        spacing: CGFloat = 32,
        layerInset: CGFloat = 8,
        minCardWidth: CGFloat = 180,
        maxCardWidth: CGFloat = 560,
        adaptiveCardAspect: Bool = false
    ) {
        self.decks = decks
        self.bounds = bounds
        self.titleBandHeight = titleBandHeight
        self.contentPeek = contentPeek
        self.maxStackDepth = maxStackDepth
        self.headerHeight = headerHeight
        self.cardAspect = cardAspect
        self.spacing = spacing
        self.layerInset = layerInset
        self.minCardWidth = minCardWidth
        self.maxCardWidth = maxCardWidth
        self.adaptiveCardAspect = adaptiveCardAspect
    }

    var peek: CGFloat { titleBandHeight + contentPeek }
}

public struct DeckCardFrame: Hashable, Sendable {
    public var windowID: CGWindowID
    /// 卡片完整尺寸（后层卡片大部分被前层遮住）。
    public var frame: CGRect
    /// 0 = 最前。
    public var depth: Int
    /// 卡片未被遮挡、可见可点的部分。
    public var visibleFrame: CGRect
}

public struct DeckFrame: Hashable, Sendable {
    public var appID: pid_t
    /// 牌堆单元格。
    public var cellFrame: CGRect
    /// 牌堆实际占用区域（卡片 + 应用标题行）。
    public var stackFrame: CGRect
    public var headerFrame: CGRect
    /// 只包含可见层，顺序为 depth 0…n。
    public var cards: [DeckCardFrame]
    /// 超出 maxStackDepth 而未显示的窗口数。
    public var overflowCount: Int
}

public struct DeckLayoutResult: Sendable {
    public var decks: [DeckFrame]
    /// 网格内容本身的尺寸（不含 bounds 之外的边距），高度可能超过 bounds（需要纵向滚动）。
    public var contentSize: CGSize
    public var columns: Int
    public var cardSize: CGSize

    public var needsScrolling: Bool = false

    public static let empty = DeckLayoutResult(decks: [], contentSize: .zero, columns: 0, cardSize: .zero)
}

/// Deck 视图：每个应用一个牌堆，牌堆排成网格。
public enum DeckLayout {
    public static func compute(_ input: DeckLayoutInput) -> DeckLayoutResult {
        let count = input.decks.count
        guard count > 0, input.bounds.width > 0, input.bounds.height > 0 else { return .empty }

        let depth = stackDepth(input)
        let extra = input.peek * CGFloat(depth - 1)
        let minCardHeight = input.titleBandHeight + 24

        var best: (columns: Int, card: CGSize, cell: CGSize)?
        for columns in 1...count {
            let rows = Int((Double(count) / Double(columns)).rounded(.up))
            let cellW = (input.bounds.width - input.spacing * CGFloat(columns - 1)) / CGFloat(columns)
            let cellH = (input.bounds.height - input.spacing * CGFloat(rows - 1)) / CGFloat(rows)
            guard cellW > 0, cellH > 0 else { continue }
            var cardW = min(cellW, input.maxCardWidth)
            var cardH = cardW * input.cardAspect
            if cardH + extra + input.headerHeight > cellH {
                cardH = cellH - extra - input.headerHeight
                cardW = cardH / input.cardAspect
            }
            guard cardH >= minCardHeight, cardW >= input.minCardWidth else { continue }
            let area = cardW * cardH
            if best == nil || area > best!.card.width * best!.card.height + 0.5 {
                best = (columns, CGSize(width: cardW, height: cardH), CGSize(width: cellW, height: cellH))
            }
        }

        if let best {
            return place(input: input, columns: best.columns, card: best.card, cell: best.cell, depth: depth, scrolling: false)
        }
        // 放不下：固定最小卡片尺寸，纵向滚动。
        let cardW = input.minCardWidth
        let cardH = max(cardW * input.cardAspect, minCardHeight)
        let columns = max(1, Int((input.bounds.width + input.spacing) / (cardW + input.spacing)))
        let cellW = (input.bounds.width - input.spacing * CGFloat(columns - 1)) / CGFloat(columns)
        let cellH = cardH + extra + input.headerHeight
        return place(
            input: input,
            columns: min(columns, count),
            card: CGSize(width: min(cardW, cellW), height: cardH),
            cell: CGSize(width: cellW, height: cellH),
            depth: depth,
            scrolling: true
        )
    }

    static func stackDepth(_ input: DeckLayoutInput) -> Int {
        let maxWindows = input.decks.map(\.windowIDs.count).max() ?? 1
        return max(1, min(input.maxStackDepth, maxWindows))
    }

    static func place(input: DeckLayoutInput, columns: Int, card: CGSize, cell: CGSize, depth: Int, scrolling: Bool) -> DeckLayoutResult {
        let count = input.decks.count
        let rows = Int((Double(count) / Double(columns)).rounded(.up))
        let peek = input.peek
        let extra = peek * CGFloat(depth - 1)
        let contentHeight = cell.height * CGFloat(rows) + input.spacing * CGFloat(rows - 1)
        // 不需要滚动时，整个网格在 bounds 中垂直居中。
        let originY = scrolling ? input.bounds.minY : input.bounds.minY + max(0, (input.bounds.height - contentHeight) / 2)
        let stackHeight = card.height + extra + input.headerHeight

        var decks: [DeckFrame] = []
        decks.reserveCapacity(count)
        for row in 0..<rows {
            let rowStart = row * columns
            let rowEnd = min(rowStart + columns, count)
            let itemsInRow = rowEnd - rowStart
            let rowY = originY + CGFloat(row) * (cell.height + input.spacing)
            let stackTop = rowY + max(0, (cell.height - stackHeight) / 2)
            // 所有牌堆的最前卡片默认对齐，窗口少的牌堆上方留空。
            let frontY = stackTop + extra
            let cardBottom = frontY + card.height

            let rowItems = (rowStart..<rowEnd).map { index -> (deck: DeckItem, visible: Int, deckCard: CGSize) in
                let deck = input.decks[index]
                let visible = min(deck.windowIDs.count, depth)
                let deckCard = adaptedCardSize(
                    for: deck,
                    visible: visible,
                    baseCard: card,
                    cellTop: rowY,
                    cardBottom: cardBottom,
                    extra: extra,
                    peek: peek,
                    input: input
                )
                return (deck, visible, deckCard)
            }

            // 还原比例模式下，竖屏 / 窄窗卡片宽度收窄后不再按固定列宽居中留出大片空隙，
            // 改为按各卡片实际宽度紧凑排列并保持统一的左右间距，整行水平居中。
            let rowWidth: CGFloat = if input.adaptiveCardAspect {
                rowItems.reduce(0) { $0 + $1.deckCard.width } + input.spacing * CGFloat(itemsInRow - 1)
            } else {
                cell.width * CGFloat(itemsInRow) + input.spacing * CGFloat(itemsInRow - 1)
            }
            var cursorX = input.bounds.minX + (input.bounds.width - rowWidth) / 2

            for item in rowItems {
                let deck = item.deck
                let visible = item.visible
                let deckCard = item.deckCard
                let deckFrontY = cardBottom - deckCard.height

                let cellFrame: CGRect
                let cardX: CGFloat
                let headerFrame: CGRect
                if input.adaptiveCardAspect {
                    cardX = cursorX
                    cellFrame = CGRect(x: cardX, y: rowY, width: deckCard.width, height: cell.height)
                    // 标题行对称借用左右间距的一半，避免窄卡应用名过早截断且不与相邻标题重叠。
                    let leftRoom = cardX - input.bounds.minX
                    let rightRoom = input.bounds.maxX - (cardX + deckCard.width)
                    let headerPad = max(0, min(input.spacing / 2, leftRoom, rightRoom))
                    headerFrame = CGRect(
                        x: cardX - headerPad,
                        y: cardBottom.rounded(),
                        width: deckCard.width + headerPad * 2,
                        height: input.headerHeight
                    )
                    cursorX += deckCard.width + input.spacing
                } else {
                    cellFrame = CGRect(x: cursorX, y: rowY, width: cell.width, height: cell.height)
                    cardX = cellFrame.minX + (cell.width - deckCard.width) / 2
                    headerFrame = CGRect(
                        x: cellFrame.minX,
                        y: cardBottom.rounded(),
                        width: cell.width,
                        height: input.headerHeight
                    )
                    cursorX += cell.width + input.spacing
                }

                var cards: [DeckCardFrame] = []
                for layer in 0..<visible {
                    let inset = min(input.layerInset * CGFloat(layer), deckCard.width / 4)
                    let frame = CGRect(
                        x: (cardX + inset).rounded(),
                        y: (deckFrontY - peek * CGFloat(layer)).rounded(),
                        width: (deckCard.width - inset * 2).rounded(),
                        height: deckCard.height.rounded()
                    )
                    let visibleFrame = layer == 0
                        ? frame
                        : CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: min(peek, frame.height))
                    cards.append(DeckCardFrame(windowID: deck.windowIDs[layer], frame: frame, depth: layer, visibleFrame: visibleFrame))
                }
                let topY = cards.last?.frame.minY ?? deckFrontY
                let stackFrame = CGRect(x: cardX, y: topY, width: deckCard.width, height: headerFrame.maxY - topY)
                decks.append(DeckFrame(
                    appID: deck.appID,
                    cellFrame: cellFrame,
                    stackFrame: stackFrame,
                    headerFrame: headerFrame,
                    cards: cards,
                    overflowCount: max(0, deck.windowIDs.count - visible)
                ))
            }
        }

        var result = DeckLayoutResult(
            decks: decks,
            contentSize: CGSize(width: input.bounds.width, height: contentHeight),
            columns: columns,
            cardSize: card
        )
        result.needsScrolling = scrolling && contentHeight > input.bounds.height
        return result
    }

    /// 自适应卡片尺寸：竖屏 / 窄窗向上借用单元格富余高度并收窄宽度，极宽窗适当压低高度，始终保持行底线对齐且不超出单元格。
    private static func adaptedCardSize(
        for deck: DeckItem,
        visible: Int,
        baseCard: CGSize,
        cellTop: CGFloat,
        cardBottom: CGFloat,
        extra: CGFloat,
        peek: CGFloat,
        input: DeckLayoutInput
    ) -> CGSize {
        guard input.adaptiveCardAspect, visible > 0,
              let windowSize = deck.frontWindowSize,
              windowSize.width > 0, windowSize.height > 0 else {
            return baseCard
        }
        let winAspect = windowSize.width / windowSize.height
        let baseThumbH = max(baseCard.height - input.titleBandHeight, 24)
        let baseThumbAspect = baseCard.width / baseThumbH

        // 竖屏或接近正方形的窗口：利用单元格上方富余高度拉高卡片，并按真实比例收窄宽度。
        if winAspect < min(baseThumbAspect * 0.72, 1.15) {
            let stackPeekTotal = peek * CGFloat(visible - 1)
            let cellHeadroom = max(cardBottom - cellTop - stackPeekTotal, baseCard.height)
            let maxH = min(cellHeadroom, max(baseCard.height + extra - stackPeekTotal, baseCard.height * 1.65))
            let desiredH = baseCard.width / winAspect + input.titleBandHeight
            let adaptedH = min(maxH, max(baseCard.height, desiredH))
            let actualThumbH = max(adaptedH - input.titleBandHeight, 24)
            let minW = min(baseCard.width, max(140, input.minCardWidth * 0.78))
            let adaptedW = min(baseCard.width, max(actualThumbH * winAspect, minW))
            return CGSize(width: adaptedW, height: adaptedH)
        }

        // 极扁的横向窗口：保持宽度，适当压低高度以贴合窗口比例。
        if winAspect > baseThumbAspect * 1.65 {
            let desiredH = baseCard.width / winAspect + input.titleBandHeight
            let minH = min(baseCard.height, input.titleBandHeight + 56)
            let adaptedH = max(minH, min(baseCard.height, desiredH))
            return CGSize(width: baseCard.width, height: adaptedH)
        }

        return baseCard
    }

    /// 悬停展开的区域：单元格放大 `factor` 倍，限制在 bounds 内。
    public static func expansionRegion(cell: CGRect, bounds: CGRect, factor: CGFloat = 1.6) -> CGRect {
        let w = min(cell.width * factor, bounds.width)
        let h = min(cell.height * factor, bounds.height)
        var x = cell.midX - w / 2
        var y = cell.midY - h / 2
        x = min(max(x, bounds.minX), bounds.maxX - w)
        y = min(max(y, bounds.minY), bounds.maxY - h)
        return CGRect(x: x, y: y, width: w, height: h)
    }
}
