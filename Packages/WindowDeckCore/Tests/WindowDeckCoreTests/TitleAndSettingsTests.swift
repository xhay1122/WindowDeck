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
}

@Suite("AppSettings")
struct AppSettingsTests {
    @Test func roundTrip() throws {
        var settings = AppSettings()
        settings.excludedBundleIDs = ["com.example.app"]
        settings.showMinimized = false
        settings.appearance.theme = .dark
        settings.appearance.panelTheme = .light
        settings.titleCleanup.foldCommonAffix = false
        let decoded = try SettingsCodec.decode(SettingsCodec.encode(settings))
        #expect(decoded == settings)
    }

    @Test func legacySettingsIgnoreRemovedFieldsAndKeepKnownValues() throws {
        let json = #"""
        {
          "showThumbnails": false,
          "gesture": {"enabled": true, "fingers": 3},
          "deck": {"contentPeek": 24},
          "appearance": {"dimOpacity": 0.5, "theme": "dark", "overlayTheme": "light"},
          "excludedBundleIDs": ["com.example.legacy"]
        }
        """#
        let settings = try SettingsCodec.decode(Data(json.utf8))
        #expect(settings.appearance.theme == .dark)
        #expect(settings.appearance.panelTheme == .light)
        #expect(settings.excludedBundleIDs == ["com.example.legacy"])
        #expect(settings.titleCleanup.highlightPrimarySegment == true)
        #expect(settings.missionControlCompanion == MissionControlCompanionSettings())
        #expect(settings.floatingWheel == FloatingWheelSettings())
        #expect(settings.schemaVersion == AppSettings.currentSchemaVersion)
    }

    @Test func wrongTypesFallBackToDefaults() throws {
        let json = #"{"showMinimized": "yes", "appearance": {"theme": "sepia", "panelTheme": "neon"}}"#
        let settings = try SettingsCodec.decode(Data(json.utf8))
        #expect(settings.showMinimized == true)
        #expect(settings.appearance.theme == .system)
        #expect(settings.appearance.panelTheme == .followApp)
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
