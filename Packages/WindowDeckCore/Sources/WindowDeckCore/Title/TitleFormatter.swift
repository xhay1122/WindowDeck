import Foundation

public struct TitleCleanup: Codable, Sendable, Equatable {
    /// 去掉 " — AppName" 一类后缀。
    public var stripAppSuffix: Bool = true
    /// 同一应用窗口标题的公共前后缀弱化显示。
    public var foldCommonAffix: Bool = true
    /// 按分隔符拆出主标题与次要信息（例如把 VS Code 等编辑器的项目名突出显示，文件名弱化）。
    public var highlightPrimarySegment: Bool = true

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = TitleCleanup()
        stripAppSuffix = c.value(.stripAppSuffix, default: d.stripAppSuffix)
        foldCommonAffix = c.value(.foldCommonAffix, default: d.foldCommonAffix)
        highlightPrimarySegment = c.value(.highlightPrimarySegment, default: d.highlightPrimarySegment)
    }
}

/// 格式化后的标题：`prefix` / `suffix` 是同一应用窗口间的公共部分（弱化显示），
/// `core` 是区分度最高的主标题，`secondary` 是次要分段（如编辑器当前文件名、远程主机或状态后缀）。
public struct FormattedTitle: Equatable, Sendable {
    public var prefix: String
    public var core: String
    public var suffix: String
    public var secondary: String
    /// 原标题为空，`core` 是占位文本。
    public var isPlaceholder: Bool

    public init(prefix: String = "", core: String, suffix: String = "", secondary: String = "", isPlaceholder: Bool = false) {
        self.prefix = prefix
        self.core = core
        self.suffix = suffix
        self.secondary = secondary
        self.isPlaceholder = isPlaceholder
    }

    public var full: String {
        let main = prefix + core + suffix
        return secondary.isEmpty ? main : "\(main) — \(secondary)"
    }
}

public enum TitleFormatter {
    /// 常见的标题分隔符，按优先级排列（用于去掉末尾应用名）。
    static let separators = [" — ", " – ", " - ", " | ", " · ", " • ", " ― "]
    /// 用于把多段标题拆成主次分段的分隔符，优先在更强的视觉分隔符处断开（如 " — " / " | " 优先于 " - "）。
    static let segmentSeparators = [" — ", " – ", " ― ", " | ", " - ", " · ", " • "]
    /// 公共前后缀只能在这些字符处断开，避免把单词切成两半。
    static let boundaryCharacters: Set<Character> = [" ", "-", "—", "–", "|", "·", "•", "/", "\\", ":", "：", "(", ")", "[", "]", "_"]
    /// 公共部分至少这么长才折叠，避免对 "a" 一类无意义前缀做弱化。
    static let minimumAffixLength = 3

    /// 应用标题的分段习惯。
    enum AppTitleConvention {
        /// `<文件> — <项目>[ — <状态>]`（VS Code / Cursor / Windsurf / Trae 等）。
        case fileBeforeProject
        /// `<项目或目录> — <文件或进程>`（Xcode / JetBrains / Zed / 终端等）。
        case projectBeforeFile
        /// `<主标题> — <上下文或站点>`（浏览器及其他应用）。
        case generic
    }

    private static let fileBeforeProjectBundlePrefixes = [
        "com.microsoft.vscode",
        "com.visualstudio.code",
        "com.vscodium",
        "com.exafunction.windsurf",
        "com.codeium.windsurf",
        "com.trae.",
        "com.bytedance.trae",
        "dev.kiro.",
        "com.google.antigravity",
        "com.posit.positron",
        "com.sublimetext.",
    ]

    private static let fileBeforeProjectBundleIDs: Set<String> = [
        "com.todesktop.230313mzl4w4u92", // Cursor
    ]

    private static let fileBeforeProjectAppNames: Set<String> = [
        "code",
        "visual studio code",
        "code - insiders",
        "vscodium",
        "cursor",
        "windsurf",
        "trae",
        "kiro",
        "antigravity",
        "positron",
        "sublime text",
        "codebuddy",
        "codebuddy ide",
    ]

    private static let projectBeforeFileBundlePrefixes = [
        "com.jetbrains.",
        "dev.zed.",
        "dev.warp.",
    ]

    private static let projectBeforeFileBundleIDs: Set<String> = [
        "com.apple.dt.xcode",
        "com.google.android.studio",
        "com.panic.nova",
        "com.apple.terminal",
        "com.googlecode.iterm2",
        "net.kovidgoyal.kitty",
        "com.mitchellh.ghostty",
        "com.github.wez.wezterm",
        "org.alacritty",
    ]

    private static let projectBeforeFileAppNames: Set<String> = [
        "xcode",
        "zed",
        "nova",
        "terminal",
        "终端",
        "iterm2",
        "iterm",
        "warp",
        "kitty",
        "ghostty",
        "wezterm",
        "alacritty",
        "intellij idea",
        "webstorm",
        "pycharm",
        "rustrover",
        "goland",
        "clion",
        "android studio",
        "fleet",
    ]

    /// VS Code 系编辑器常见状态尾缀（不应被误认为项目名）。
    private static let trailingStatusSegments: Set<String> = [
        "已修改",
        "edited",
        "modified",
        "dirty",
        "[administrator]",
        "[管理员]",
        "只读",
        "read-only",
        "readonly",
    ]

    /// VS Code 系应用在标题末尾可能带有的完整应用名（当 appName 为简写如 "Code" 时兜底去掉）。
    private static let vscodeExtraAppSuffixes: Set<String> = [
        "visual studio code",
        "visual studio code - insiders",
        "code - insiders",
        "vscodium",
    ]

    /// VS Code 远程连接后缀前缀（如 `[SSH: host]`、`[WSL: Ubuntu]`）。
    private static let remoteTagPrefixes = [
        "ssh:",
        "wsl:",
        "dev container",
        "codespaces",
        "tunnel:",
        "container",
        "attached container",
        "remote:",
        "docker:",
    ]

    /// 规范化：去掉换行与首尾空白。
    public static func normalize(_ title: String) -> String {
        title
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    /// 去掉 " — AppName" / " - AppName" 一类后缀；去掉后为空则保持原样。
    public static func stripAppSuffix(_ title: String, appName: String) -> String {
        let name = appName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return title }
        for separator in separators {
            let tail = separator + name
            if title.count > tail.count,
               title.lowercased().hasSuffix(tail.lowercased()) {
                let stripped = String(title.dropLast(tail.count)).trimmingCharacters(in: .whitespaces)
                if !stripped.isEmpty { return stripped }
            }
        }
        return title
    }

    /// 空标题的占位文本，`index` 从 1 开始。
    /// 文案从主 Bundle 的 Localizable.strings 读取（App 内为 WindowDeck.app）；没有对应翻译时使用中文原文。
    public static func placeholder(appName: String, index: Int) -> String {
        String(format: NSLocalizedString("%@ · 窗口 %ld", bundle: .main, comment: "空标题窗口的占位文本：应用名 · 窗口序号"), appName, index)
    }

    /// 对同一应用的一组窗口标题做清洗、公共前后缀折叠与主次分段提取。返回值与输入一一对应。
    public static func format(titles: [String], appName: String, bundleID: String? = nil, cleanup: TitleCleanup) -> [FormattedTitle] {
        let convention = titleConvention(appName: appName, bundleID: bundleID)
        let cleaned: [String] = titles.map { raw in
            var text = normalize(raw)
            if cleanup.stripAppSuffix {
                text = stripAppSuffix(text, appName: appName)
                if convention == .fileBeforeProject {
                    text = stripExtraVSCodeSuffix(text)
                }
            }
            return text
        }

        var result: [FormattedTitle] = []
        result.reserveCapacity(cleaned.count)
        var placeholderIndex = 0
        for title in cleaned {
            if title.isEmpty {
                placeholderIndex += 1
                result.append(FormattedTitle(core: placeholder(appName: appName, index: placeholderIndex), isPlaceholder: true))
            } else {
                result.append(FormattedTitle(core: title))
            }
        }

        let realIndices = result.indices.filter { !result[$0].isPlaceholder }
        var foldedCommonAffix = false

        if cleanup.foldCommonAffix, realIndices.count >= 2 {
            let chars = realIndices.map { Array(result[$0].core) }
            let prefixLength = commonPrefixLength(chars)
            let reversed = chars.map { Array($0.dropFirst(prefixLength).reversed()) }
            let suffixLength = commonPrefixLength(reversed)

            if prefixLength > 0 || suffixLength > 0 {
                foldedCommonAffix = true
                for (k, index) in realIndices.enumerated() {
                    let c = chars[k]
                    let core = c[prefixLength..<(c.count - suffixLength)]
                    guard !core.allSatisfy({ $0 == " " }) else { continue }
                    result[index] = FormattedTitle(
                        prefix: String(c[0..<prefixLength]),
                        core: String(core),
                        suffix: String(c[(c.count - suffixLength)...])
                    )
                }
            }
        }

        guard cleanup.highlightPrimarySegment else { return result }

        // 已经按公共前后缀折叠出差异部分时，不再打乱折叠结果；仅对仍包含多段的标题拆分主次。
        if !foldedCommonAffix {
            applySegmentHierarchy(&result, indices: realIndices, convention: convention, foldSamePrimary: cleanup.foldCommonAffix)
        }
        return result
    }

    static func titleConvention(appName: String, bundleID: String?) -> AppTitleConvention {
        if let bundle = bundleID?.lowercased(), !bundle.isEmpty {
            if fileBeforeProjectBundleIDs.contains(bundle)
                || fileBeforeProjectBundlePrefixes.contains(where: { bundle.hasPrefix($0) })
                || bundle.contains("codebuddy") {
                return .fileBeforeProject
            }
            if projectBeforeFileBundleIDs.contains(bundle)
                || projectBeforeFileBundlePrefixes.contains(where: { bundle.hasPrefix($0) }) {
                return .projectBeforeFile
            }
        }
        let lowerName = appName.trimmingCharacters(in: .whitespaces).lowercased()
        if fileBeforeProjectAppNames.contains(lowerName) { return .fileBeforeProject }
        if projectBeforeFileAppNames.contains(lowerName) { return .projectBeforeFile }
        return .generic
    }

    private static func stripExtraVSCodeSuffix(_ title: String) -> String {
        for separator in separators {
            for extra in vscodeExtraAppSuffixes {
                let tail = separator + extra
                if title.count > tail.count, title.lowercased().hasSuffix(tail) {
                    let stripped = String(title.dropLast(tail.count)).trimmingCharacters(in: .whitespaces)
                    if !stripped.isEmpty { return stripped }
                }
            }
        }
        return title
    }

    private struct ParsedSegments {
        var primary: String
        var secondary: String
        /// 当所有窗口主段完全相同时，可切换显示的“文件名/区分段”。
        var alternatePrimary: String?
        /// 切换后拼在主段后面的附带信息（如远程标签、状态）。
        var metadataParts: [String]
    }

    private static func applySegmentHierarchy(
        _ result: inout [FormattedTitle],
        indices: [Int],
        convention: AppTitleConvention,
        foldSamePrimary: Bool
    ) {
        var parsed: [Int: ParsedSegments] = [:]
        for index in indices {
            if let seg = parseSegments(result[index].core, convention: convention) {
                parsed[index] = seg
            }
        }
        guard !parsed.isEmpty else { return }

        // 当同一应用有多个窗口且主段（项目名）全部相同时，改用有区分度的文件/副段做主标题。
        let shouldFlipToAlternate: Bool = {
            guard foldSamePrimary, indices.count >= 2, parsed.count == indices.count else { return false }
            let primaries = Set(indices.compactMap { parsed[$0]?.primary })
            guard primaries.count == 1 else { return false }
            let alternates = indices.compactMap { parsed[$0]?.alternatePrimary }.filter { !$0.isEmpty }
            return alternates.count == indices.count && Set(alternates).count >= 2
        }()

        for (index, seg) in parsed {
            if shouldFlipToAlternate, let alt = seg.alternatePrimary, !alt.isEmpty {
                let secondaryParts = [seg.primary] + seg.metadataParts
                result[index] = FormattedTitle(core: alt, secondary: secondaryParts.joined(separator: " · "))
            } else {
                result[index] = FormattedTitle(core: seg.primary, secondary: seg.secondary)
            }
        }
    }

    private static func parseSegments(_ title: String, convention: AppTitleConvention) -> ParsedSegments? {
        guard let separator = segmentSeparators.first(where: { title.contains($0) }) else {
            return parseSingleSegmentRemote(title, convention: convention)
        }
        let rawParts = title.components(separatedBy: separator)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard rawParts.count >= 2 else { return nil }

        switch convention {
        case .fileBeforeProject:
            var parts = rawParts
            var statusParts: [String] = []
            while parts.count >= 2, let last = parts.last, trailingStatusSegments.contains(last.lowercased()) {
                statusParts.insert(parts.removeLast(), at: 0)
            }
            // 用户自定义把项目名（含远程/工作区标记）放到了第一段时，不再反转顺序。
            if parts.count >= 2, looksLikeProjectSegment(parts[0]), !looksLikeProjectSegment(parts[parts.count - 1]) {
                let (projectName, remoteTag) = extractRemoteTag(parts[0])
                let fileText = parts.dropFirst().joined(separator: " · ")
                var metadata: [String] = []
                if let remoteTag { metadata.append(remoteTag) }
                metadata += statusParts
                let secondaryParts = [fileText] + metadata
                return ParsedSegments(
                    primary: projectName,
                    secondary: secondaryParts.filter { !$0.isEmpty }.joined(separator: " · "),
                    alternatePrimary: fileText,
                    metadataParts: metadata
                )
            }
            if parts.count == 1 {
                let (projectName, remoteTag) = extractRemoteTag(parts[0])
                var metadata: [String] = []
                if let remoteTag { metadata.append(remoteTag) }
                metadata += statusParts
                guard !metadata.isEmpty else { return nil }
                return ParsedSegments(
                    primary: projectName,
                    secondary: metadata.joined(separator: " · "),
                    alternatePrimary: nil,
                    metadataParts: metadata
                )
            }
            let (projectName, remoteTag) = extractRemoteTag(parts.removeLast())
            let fileText = parts.joined(separator: " · ")
            var metadata: [String] = []
            if let remoteTag { metadata.append(remoteTag) }
            metadata += statusParts
            let secondaryParts = [fileText] + metadata
            return ParsedSegments(
                primary: projectName,
                secondary: secondaryParts.filter { !$0.isEmpty }.joined(separator: " · "),
                alternatePrimary: fileText,
                metadataParts: metadata
            )

        case .projectBeforeFile:
            let primary = rawParts[0]
            let secondary = rawParts.dropFirst().joined(separator: " · ")
            return ParsedSegments(
                primary: primary,
                secondary: secondary,
                alternatePrimary: secondary,
                metadataParts: []
            )

        case .generic:
            let secondary = rawParts[rawParts.count - 1]
            let primary = rawParts.dropLast().joined(separator: separator)
            guard !primary.isEmpty, !secondary.isEmpty else { return nil }
            return ParsedSegments(
                primary: primary,
                secondary: secondary,
                alternatePrimary: nil,
                metadataParts: []
            )
        }
    }

    /// VS Code 无打开文件但连接远程主机时（例如 `MyApp [SSH: host]`），也把远程标记拆为次要信息。
    private static func parseSingleSegmentRemote(_ title: String, convention: AppTitleConvention) -> ParsedSegments? {
        guard convention == .fileBeforeProject else { return nil }
        let (name, tag) = extractRemoteTag(title)
        guard let tag else { return nil }
        return ParsedSegments(primary: name, secondary: tag, alternatePrimary: nil, metadataParts: [tag])
    }

    private static func looksLikeProjectSegment(_ segment: String) -> Bool {
        if extractRemoteTag(segment).tag != nil { return true }
        let lower = segment.lowercased()
        return lower.hasSuffix("(workspace)") || segment.hasSuffix("(工作区)")
    }

    /// 把 `MyApp [SSH: host]` 拆成 `("MyApp", "[SSH: host]")`。
    static func extractRemoteTag(_ segment: String) -> (name: String, tag: String?) {
        guard segment.hasSuffix("]"), let open = segment.lastIndex(of: "["), open > segment.startIndex else {
            return (segment, nil)
        }
        let inner = String(segment[segment.index(after: open)..<segment.index(before: segment.endIndex)])
            .trimmingCharacters(in: .whitespaces)
        let lower = inner.lowercased()
        let isRemote = remoteTagPrefixes.contains { lower.hasPrefix($0) }
        guard isRemote else { return (segment, nil) }
        let name = String(segment[..<open]).trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return (segment, nil) }
        return (name, String(segment[open...]))
    }

    /// 所有序列的公共前缀长度，回退到分隔字符处；保证每个序列在前缀之后至少还剩 1 个字符。
    /// 对反转后的序列调用即可得到公共后缀（此时要求后缀以分隔字符开头）。
    static func commonPrefixLength(_ sequences: [[Character]]) -> Int {
        guard let first = sequences.first else { return 0 }
        let limit = (sequences.map(\.count).min() ?? 0) - 1
        guard limit > 0 else { return 0 }
        var length = 0
        while length < limit, sequences.allSatisfy({ $0[length] == first[length] }) {
            length += 1
        }
        // 回退到分隔字符：断点处的最后一个公共字符必须是分隔字符。
        while length > 0, !boundaryCharacters.contains(first[length - 1]) {
            length -= 1
        }
        return length >= minimumAffixLength ? length : 0
    }
}
