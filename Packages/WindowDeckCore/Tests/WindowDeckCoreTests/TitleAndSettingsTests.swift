import Foundation
import Testing
@testable import WindowDeckCore

@Suite("TitleFormatter")
struct TitleFormatterTests {
    @Test(arguments: [
        ("README.md — WindowDeck — Visual Studio Code", "Visual Studio Code", "README.md — WindowDeck"),
        ("GitHub - Google Chrome", "Google Chrome", "GitHub"),
        ("Inbox | Mail", "mail", "Inbox"),
        ("Google Chrome", "Google Chrome", "Google Chrome"),
        ("Notes", "Safari", "Notes"),
        ("- Safari", "Safari", "- Safari"),
    ])
    func stripsAppSuffix(_ title: String, _ app: String, _ expected: String) {
        #expect(TitleFormatter.stripAppSuffix(title, appName: app) == expected)
    }

    @Test func emptyTitlesBecomeNumberedPlaceholders() {
        let result = TitleFormatter.format(titles: ["", "Doc", "  "], appName: "Pages", cleanup: TitleCleanup())
        #expect(result[0] == FormattedTitle(core: "Pages · 窗口 1", isPlaceholder: true))
        #expect(result[1].full == "Doc")
        #expect(result[2] == FormattedTitle(core: "Pages · 窗口 2", isPlaceholder: true))
    }

    @Test func foldsCommonPrefixAtSeparator() {
        let result = TitleFormatter.format(
            titles: ["WindowDeck — main.swift", "WindowDeck — Package.swift"],
            appName: "Xcode",
            cleanup: TitleCleanup()
        )
        #expect(result[0] == FormattedTitle(prefix: "WindowDeck — ", core: "main.swift"))
        #expect(result[1] == FormattedTitle(prefix: "WindowDeck — ", core: "Package.swift"))
    }

    @Test func foldsCommonSuffix() {
        let result = TitleFormatter.format(
            titles: ["Issue 12 - project/repo", "Pull request 7 - project/repo"],
            appName: "Safari",
            cleanup: TitleCleanup()
        )
        #expect(result[0].core == "Issue 12")
        #expect(result[0].suffix == " - project/repo")
        #expect(result[1].core == "Pull request 7")
    }

    @Test func doesNotSplitWords() {
        let result = TitleFormatter.format(titles: ["Report2024", "Report2025"], appName: "Numbers", cleanup: TitleCleanup())
        #expect(result.map(\.prefix) == ["", ""])
    }

    @Test func identicalTitlesStayIntact() {
        let result = TitleFormatter.format(titles: ["Untitled — Draft", "Untitled — Draft"], appName: "TextEdit", cleanup: TitleCleanup())
        #expect(result.allSatisfy { !$0.core.trimmingCharacters(in: .whitespaces).isEmpty })
        #expect(result.allSatisfy { $0.full == "Untitled — Draft" })
    }

    @Test func cleanupCanBeDisabled() {
        var cleanup = TitleCleanup()
        cleanup.stripAppSuffix = false
        cleanup.foldCommonAffix = false
        cleanup.highlightPrimarySegment = false
        let result = TitleFormatter.format(titles: ["A — X — Code", "B — X — Code"], appName: "Code", cleanup: cleanup)
        #expect(result[0] == FormattedTitle(core: "A — X — Code"))
    }

    @Test func highlightsVSCodeProjectNameAndDemotesFileAndStatus() {
        let titles = [
            "README.md — docs-site",
            "欢迎 — sample-cli",
            "project.md — ExampleService [SSH: devbox.example.com:2200]",
            "index.html (工作树) (index.html) — web-dashboard — 已修改",
            "ExampleService — 已修改",
        ]
        let result = TitleFormatter.format(titles: titles, appName: "Code", bundleID: "com.microsoft.VSCode", cleanup: TitleCleanup())
        #expect(result[0] == FormattedTitle(core: "docs-site", secondary: "README.md"))
        #expect(result[1] == FormattedTitle(core: "sample-cli", secondary: "欢迎"))
        #expect(result[2] == FormattedTitle(core: "ExampleService", secondary: "project.md · [SSH: devbox.example.com:2200]"))
        #expect(result[3] == FormattedTitle(core: "web-dashboard", secondary: "index.html (工作树) (index.html) · 已修改"))
        #expect(result[4] == FormattedTitle(core: "ExampleService", secondary: "已修改"))
    }

    @Test func vscodeSameProjectFlipsToHighlightFilesEvenWithDirtyStatus() {
        let titles = [
            "CardView.swift — WindowDeck",
            "TitleRenderer.swift — WindowDeck — 已修改",
        ]
        let result = TitleFormatter.format(titles: titles, appName: "Code", bundleID: "com.microsoft.VSCode", cleanup: TitleCleanup())
        #expect(result[0] == FormattedTitle(core: "CardView.swift", secondary: "WindowDeck"))
        #expect(result[1] == FormattedTitle(core: "TitleRenderer.swift", secondary: "WindowDeck · 已修改"))
    }

    @Test func vscodeCustomProjectFirstWithRemoteOrWorkspaceIsNotSwapped() {
        let titles = [
            "ExampleService [SSH: devbox] — main.rs",
            "WindowDeck (Workspace) — CardView.swift",
        ]
        let result = TitleFormatter.format(titles: titles, appName: "Cursor", bundleID: "com.todesktop.230313mzl4w4u92", cleanup: TitleCleanup())
        #expect(result[0] == FormattedTitle(core: "ExampleService", secondary: "main.rs · [SSH: devbox]"))
        #expect(result[1] == FormattedTitle(core: "WindowDeck (Workspace)", secondary: "CardView.swift"))
    }

    @Test func projectFirstIDEsAndTerminalSplitCleanly() {
        let xcode = TitleFormatter.format(
            titles: ["WindowDeck — CardView.swift", "Notes — README.md"],
            appName: "Xcode",
            bundleID: "com.apple.dt.Xcode",
            cleanup: TitleCleanup()
        )
        #expect(xcode[0] == FormattedTitle(core: "WindowDeck", secondary: "CardView.swift"))
        #expect(xcode[1] == FormattedTitle(core: "Notes", secondary: "README.md"))

        let terminal = TitleFormatter.format(
            titles: ["~/Projects/WindowDeck — zsh — 120×40"],
            appName: "Terminal",
            bundleID: "com.apple.Terminal",
            cleanup: TitleCleanup()
        )
        #expect(terminal[0] == FormattedTitle(core: "~/Projects/WindowDeck", secondary: "zsh · 120×40"))
    }

    @Test func genericAppsUseStrongerSeparatorForSecondary() {
        let result = TitleFormatter.format(
            titles: ["Issue 17 - Fix bug | GitHub", "Docs | Apple"],
            appName: "Safari",
            bundleID: "com.apple.Safari",
            cleanup: TitleCleanup()
        )
        #expect(result[0] == FormattedTitle(core: "Issue 17 - Fix bug", secondary: "GitHub"))
        #expect(result[1] == FormattedTitle(core: "Docs", secondary: "Apple"))
    }

    @Test func normalizesNewlines() {
        #expect(TitleFormatter.normalize(" a\nb\r\nc ") == "a b c")
    }

    @Test(arguments: [
        (Truncation.tail, "abcd…"),
        (Truncation.head, "…ghij"),
        (Truncation.middle, "ab…ij"),
    ])
    func truncation(_ mode: Truncation, _ expected: String) {
        #expect(TitleFormatter.truncate("abcdefghij", keeping: 4, mode: mode) == expected)
    }

    @Test func truncationKeepsShortText() {
        #expect(TitleFormatter.truncate("短标题", keeping: 10, mode: .middle) == "短标题")
        #expect(TitleFormatter.truncate("😀😀😀😀", keeping: 2, mode: .middle) == "😀…😀")
    }
}

@Suite("AppSettings")
struct AppSettingsTests {
    @Test func roundTrip() throws {
        var settings = AppSettings()
        settings.titleStyle.fontSize = 28
        settings.hotkeys.deck = KeyCombo(keyCode: 2, carbonModifiers: 256)
        settings.excludedBundleIDs = ["com.example.app"]
        let decoded = try SettingsCodec.decode(SettingsCodec.encode(settings))
        #expect(decoded == settings)
    }

    @Test func defaultsHaveNoHotkeys() {
        let settings = AppSettings()
        #expect(settings.hotkeys.deck == nil)
        #expect(settings.hotkeys.expose == nil)
    }

    @Test func missingFieldsFallBackToDefaults() throws {
        let json = #"{"showThumbnails": false, "titleStyle": {"fontSize": 22}, "deck": {}}"#
        let settings = try SettingsCodec.decode(Data(json.utf8))
        #expect(settings.showThumbnails == false)
        #expect(settings.titleStyle.fontSize == 22)
        #expect(settings.titleStyle.maxLines == 2)
        #expect(settings.titleCleanup.highlightPrimarySegment == true)
        #expect(settings.deck == DeckSettings())
        #expect(settings.gesture == GestureSettings())
        #expect(settings.schemaVersion == AppSettings.currentSchemaVersion)
    }

    @Test func outOfRangeValuesAreClamped() throws {
        let json = #"{"titleStyle": {"fontSize": 200, "maxLines": 9}, "gesture": {"fingers": 7, "sensitivity": 3}, "deck": {"contentPeek": -5}}"#
        let settings = try SettingsCodec.decode(Data(json.utf8))
        #expect(settings.titleStyle.fontSize == 40)
        #expect(settings.titleStyle.maxLines == 3)
        #expect(settings.gesture.fingers == 3)
        #expect(settings.gesture.sensitivity == 1)
        #expect(settings.deck.contentPeek == 0)
    }

    @Test func wrongTypesFallBackToDefaults() throws {
        let json = #"{"showThumbnails": "yes", "multiDisplay": "unknown"}"#
        let settings = try SettingsCodec.decode(Data(json.utf8))
        #expect(settings.showThumbnails == true)
        #expect(settings.multiDisplay == .perScreen)
    }

    @Test func themeDefaultsToSystemAndRoundTrips() throws {
        // 旧版本配置没有 theme 字段，或值无法识别时，回退到跟随系统。
        let old = try SettingsCodec.decode(Data(#"{"appearance": {"dimOpacity": 0.5}}"#.utf8))
        #expect(old.appearance.theme == .system)
        #expect(old.appearance.dimOpacity == 0.5)
        let unknown = try SettingsCodec.decode(Data(#"{"appearance": {"theme": "sepia"}}"#.utf8))
        #expect(unknown.appearance.theme == .system)

        var settings = AppSettings()
        settings.appearance.theme = .dark
        #expect(try SettingsCodec.decode(SettingsCodec.encode(settings)).appearance.theme == .dark)
    }

    @Test func overlayThemeDefaultsToFollowAppAndRoundTrips() throws {
        // 旧版本配置没有 overlayTheme 字段，或值无法识别时，回退到跟随应用。
        let old = try SettingsCodec.decode(Data(#"{"appearance": {"theme": "light"}}"#.utf8))
        #expect(old.appearance.overlayTheme == .followApp)
        let unknown = try SettingsCodec.decode(Data(#"{"appearance": {"overlayTheme": "sepia"}}"#.utf8))
        #expect(unknown.appearance.overlayTheme == .followApp)

        var settings = AppSettings()
        settings.appearance.theme = .light
        settings.appearance.overlayTheme = .dark
        let decoded = try SettingsCodec.decode(SettingsCodec.encode(settings))
        #expect(decoded.appearance.theme == .light)
        #expect(decoded.appearance.overlayTheme == .dark)
    }

    @Test func deckAspectModeDefaultsToSmartFitAndRoundTrips() throws {
        let old = try SettingsCodec.decode(Data(#"{"deck": {"contentPeek": 24}}"#.utf8))
        #expect(old.deck.aspectMode == .smartFit)
        #expect(old.deck.contentPeek == 24)
        let unknown = try SettingsCodec.decode(Data(#"{"deck": {"aspectMode": "stretch"}}"#.utf8))
        #expect(unknown.deck.aspectMode == .smartFit)

        for mode in DeckAspectMode.allCases {
            var settings = AppSettings()
            settings.deck.aspectMode = mode
            let decoded = try SettingsCodec.decode(SettingsCodec.encode(settings))
            #expect(decoded.deck.aspectMode == mode)
        }
    }

    @Test func sensitivityMapsToThreshold() {
        var g = GestureSettings()
        g.sensitivity = 0
        #expect(abs(g.distanceThreshold - 0.18) < 1e-9)
        g.sensitivity = 1
        #expect(abs(g.distanceThreshold - 0.06) < 1e-9)
    }

    @Test func estimatedBandHeightGrowsWithFont() {
        var style = TitleStyle()
        let base = style.estimatedBandHeight()
        style.fontSize = 32
        #expect(style.estimatedBandHeight() > base)
    }
}

@Suite("MRUOrdering")
struct MRUOrderingTests {
    @Test func timestampsFirstThenFallback() {
        let now = Date()
        let items: [(String, Date?, Int)] = [
            ("old", now.addingTimeInterval(-10), 0),
            ("none-back", nil, 5),
            ("new", now, 9),
            ("none-front", nil, 1),
        ]
        let sorted = MRUOrdering.sort(items, timestamp: { $0.1 }, fallbackRank: { $0.2 }).map(\.0)
        #expect(sorted == ["new", "old", "none-front", "none-back"])
    }
}
