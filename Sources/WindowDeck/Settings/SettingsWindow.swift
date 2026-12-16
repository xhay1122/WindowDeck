import AppKit
import Observation
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers
import WindowDeckCore

enum SettingsTab: String, CaseIterable, Identifiable {
    case missionControl, floatingWheel, appearance, filter, general, diagnostics

    var id: String { rawValue }

    var title: String {
        switch self {
        case .missionControl: String(localized: "调度中心增强")
        case .floatingWheel: String(localized: "桌面悬浮球")
        case .appearance: String(localized: "外观与标题")
        case .filter: String(localized: "过滤")
        case .general: String(localized: "通用")
        case .diagnostics: String(localized: "权限与诊断")
        }
    }

    var symbol: String {
        switch self {
        case .missionControl: "list.bullet.rectangle"
        case .floatingWheel: "circle.hexagongrid"
        case .appearance: "paintbrush"
        case .filter: "line.3.horizontal.decrease.circle"
        case .general: "gearshape"
        case .diagnostics: "stethoscope"
        }
    }
}

@MainActor
@Observable
final class SettingsNavigation {
    var tab: SettingsTab = .missionControl
}

@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private let navigation = SettingsNavigation()

    init(app: AppDelegate) {
        let root = SettingsView(app: app, store: app.settingsStore, navigation: navigation)
        let hosting = NSHostingController(rootView: root)
        let window = NSWindow(contentViewController: hosting)
        window.title = String(localized: "WindowDeck 设置")
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 720, height: 520))
        window.minSize = NSSize(width: 640, height: 440)
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(tab: SettingsTab?) {
        if let tab { navigation.tab = tab }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }
}

struct SettingsView: View {
    let app: AppDelegate
    @Bindable var store: SettingsStore
    @Bindable var navigation: SettingsNavigation

    var body: some View {
        NavigationSplitView {
            List(SettingsTab.allCases, selection: $navigation.tab) { tab in
                Label(tab.title, systemImage: tab.symbol).tag(tab)
            }
            .navigationSplitViewColumnWidth(min: 150, ideal: 170, max: 200)
        } detail: {
            Group {
                switch navigation.tab {
                case .missionControl: MissionControlCompanionSettingsView(store: store)
                case .floatingWheel: FloatingWheelSettingsView(app: app, store: store)
                case .appearance: AppearanceSettingsView(store: store)
                case .filter: FilterSettingsView(store: store)
                case .general: GeneralSettings(store: store)
                case .diagnostics: DiagnosticsView(app: app, store: store)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(navigation.tab.title)
        }
    }
}

// MARK: 调度中心增强

private struct MissionControlCompanionSettingsView: View {
    @Bindable var store: SettingsStore

    var body: some View {
        let grouped = MissionControlCompanionController.isNativeGroupByAppEnabled
        Form {
            Section {
                Toggle("启用调度中心增强", isOn: $store.settings.missionControlCompanion.enabled)
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: grouped ? "checkmark.circle.fill" : "info.circle.fill")
                        .foregroundStyle(grouped ? .green : .blue)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(grouped
                            ? "已检测到系统开启「按应用程序成组窗口」，配合使用效果最佳。"
                            : "建议在 系统设置 → 桌面与程序坞 → 调度中心 中开启「按应用程序成组窗口」，让同应用窗口自动聚拢成摞。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !grouped {
                        Button("打开系统设置") {
                            PermissionService.openMissionControlSettings()
                        }
                    }
                }
            } footer: {
                Text("完整保留 macOS 原生调度中心与触控板手势流畅度；当同一应用（如 VS Code、Chrome）打开多个窗口堆叠在一起时，在旁浮出清晰的窗口列表，与原生蓝框实时联动高亮，点击沿原生动画直达目标窗口。")
                    .foregroundStyle(.secondary)
            }

            Section("触发与排序") {
                Picker("触发方式", selection: $store.settings.missionControlCompanion.triggerMode) {
                    Text("悬停多窗口堆叠时展开").tag(MissionControlTriggerMode.onHoverStack)
                    Text("打开调度中心时自动侧边常驻").tag(MissionControlTriggerMode.alwaysSidebar)
                }
                .disabled(!store.settings.missionControlCompanion.enabled)

                Picker("默认排序方式", selection: $store.settings.missionControlCompanion.sortOrder) {
                    Text("按标题 / 项目名 (A→Z)").tag(MissionControlSortOrder.title)
                    Text("按最近使用").tag(MissionControlSortOrder.recent)
                    Text("按屏幕位置").tag(MissionControlSortOrder.spatial)
                }
                .disabled(!store.settings.missionControlCompanion.enabled)

                Stepper(
                    "应用至少有 \(store.settings.missionControlCompanion.minWindowCount) 个窗口时显示",
                    value: $store.settings.missionControlCompanion.minWindowCount,
                    in: MissionControlCompanionSettings.minWindowCountRange
                )
                .disabled(!store.settings.missionControlCompanion.enabled)
            }

            Section("界面与位置") {
                Toggle("悬停行尾显示关闭按钮", isOn: $store.settings.missionControlCompanion.showCloseButton)
                    .disabled(!store.settings.missionControlCompanion.enabled)

                Picker("偏好停靠位置", selection: $store.settings.missionControlCompanion.preferredSide) {
                    Text("自动").tag(CompanionPreferredSide.auto)
                    Text("右侧").tag(CompanionPreferredSide.right)
                    Text("左侧").tag(CompanionPreferredSide.left)
                }
                .pickerStyle(.segmented)
                .disabled(!store.settings.missionControlCompanion.enabled)
            }
        }
    }
}

// MARK: 桌面悬浮球

private struct FloatingWheelSettingsView: View {
    let app: AppDelegate
    @Bindable var store: SettingsStore

    var body: some View {
        Form {
            Section {
                Toggle("启用桌面悬浮球", isOn: $store.settings.floatingWheel.enabled)
            } footer: {
                Text("在桌面上显示可自由拖动的圆形半透明悬浮球，直接展示当前屏幕打开的应用图标，点击即可切换到对应窗口。")
                    .foregroundStyle(.secondary)
            }

            Section("多显示器与交互") {
                Picker("多显示器模式", selection: $store.settings.floatingWheel.multiDisplay) {
                    Text("单个可跨屏拖动").tag(FloatingWheelMultiDisplayMode.singleDraggable)
                    Text("每块屏幕一个").tag(FloatingWheelMultiDisplayMode.perScreen)
                }
                .pickerStyle(.segmented)
                .disabled(!store.settings.floatingWheel.enabled)

                Toggle("多窗口应用悬停展开窗口列表", isOn: $store.settings.floatingWheel.expandMultiWindowApps)
                    .disabled(!store.settings.floatingWheel.enabled)

                Picker("多窗口排序方式", selection: $store.settings.floatingWheel.sortOrder) {
                    Text("按标题 / 项目名 (A→Z)").tag(WindowSortOrder.title)
                    Text("按最近使用").tag(WindowSortOrder.recent)
                    Text("按屏幕位置").tag(WindowSortOrder.spatial)
                }
                .disabled(!store.settings.floatingWheel.enabled || !store.settings.floatingWheel.expandMultiWindowApps)

                Text("开启后，悬停在有多个窗口的应用图标上会列出各窗口标题以直达指定窗口，并可在列表右上角一键切换排序；关闭后，点击图标直接切换到当前屏幕最近使用的窗口。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("外观与位置") {
                LabeledContent("闲置不透明度 \(Int((store.settings.floatingWheel.idleOpacity * 100).rounded()))%") {
                    Slider(value: $store.settings.floatingWheel.idleOpacity, in: FloatingWheelSettings.idleOpacityRange, step: 0.05)
                }
                .disabled(!store.settings.floatingWheel.enabled)

                Stepper("每页最多显示 \(store.settings.floatingWheel.maxItems) 个应用", value: $store.settings.floatingWheel.maxItems, in: FloatingWheelSettings.maxItemsRange)
                    .disabled(!store.settings.floatingWheel.enabled)

                HStack {
                    Text("如果悬浮球被拖到角落或拔掉外接显示器后位置不合适，可以恢复默认位置。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("重置悬浮球位置") {
                        app.floatingWheel.resetPositions()
                    }
                    .disabled(!store.settings.floatingWheel.enabled)
                }
            }
        }
    }
}

// MARK: 外观与标题

private struct AppearanceSettingsView: View {
    @Bindable var store: SettingsStore

    var body: some View {
        Form {
            Section {
                Picker("应用主题", selection: $store.settings.appearance.theme) {
                    Text("跟随系统").tag(AppTheme.system)
                    Text("浅色").tag(AppTheme.light)
                    Text("深色").tag(AppTheme.dark)
                }
                .pickerStyle(.segmented)
                Picker("浮层主题", selection: $store.settings.appearance.panelTheme) {
                    Text("跟随应用").tag(PanelTheme.followApp)
                    Text("浅色").tag(PanelTheme.light)
                    Text("深色").tag(PanelTheme.dark)
                }
                .pickerStyle(.segmented)
            } footer: {
                Text("应用主题作用于设置窗口与引导窗口；浮层主题作用于调度中心增强与桌面悬浮球。")
                    .foregroundStyle(.secondary)
            }

            Section("标题清洗") {
                Toggle("去掉标题末尾的应用名", isOn: $store.settings.titleCleanup.stripAppSuffix)
                Toggle("弱化同一应用窗口标题的相同部分", isOn: $store.settings.titleCleanup.foldCommonAffix)
                Toggle("突出显示项目名与主标题", isOn: $store.settings.titleCleanup.highlightPrimarySegment)
                Text("将多段标题拆分出主次层级；对 VS Code / Cursor 等编辑器自动把项目名置前高亮、文件名弱化显示，方便在调度中心增强和桌面悬浮球的窗口列表中一眼区分。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("动画") {
                Picker("减少动态效果", selection: $store.settings.appearance.reduceMotion) {
                    Text("跟随系统").tag(ReduceMotionMode.system)
                    Text("开").tag(ReduceMotionMode.on)
                    Text("关").tag(ReduceMotionMode.off)
                }
            }
        }
    }
}

// MARK: 过滤

private struct FilterSettingsView: View {
    @Bindable var store: SettingsStore
    private let runningState = State(initialValue: [NSRunningApplication]())

    private var running: [NSRunningApplication] {
        get { runningState.wrappedValue }
        nonmutating set { runningState.wrappedValue = newValue }
    }

    var body: some View {
        Form {
            Section {
                Toggle("显示已收起的窗口", isOn: $store.settings.showMinimized)
                Toggle("显示已隐藏应用的窗口", isOn: $store.settings.showHiddenApps)
                Toggle("包含菜单栏工具类应用的窗口", isOn: $store.settings.includeAccessoryApps)
            } footer: {
                Text("上述开关控制悬浮球与后台窗口目录包含的窗口范围。")
                    .foregroundStyle(.secondary)
            }

            Section {
                ForEach(running, id: \.processIdentifier) { app in
                    if let bundleID = app.bundleIdentifier {
                        Toggle(isOn: excludedBinding(bundleID)) {
                            HStack {
                                if let icon = app.icon { Image(nsImage: icon).resizable().frame(width: 18, height: 18) }
                                Text(app.localizedName ?? bundleID)
                            }
                        }
                    }
                }
                ForEach(notRunningExcluded, id: \.self) { bundleID in
                    Toggle(bundleID, isOn: excludedBinding(bundleID))
                }
            } header: {
                Text("排除的应用")
            } footer: {
                Text("被排除的应用不会出现在调度中心增强和桌面悬浮球中。")
                    .foregroundStyle(.secondary)
            }
        }
        .onAppear {
            running = NSWorkspace.shared.runningApplications
                .filter { $0.activationPolicy == .regular && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
                .sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }
        }
    }

    private var notRunningExcluded: [String] {
        let runningIDs = Set(running.compactMap(\.bundleIdentifier))
        return store.settings.excludedBundleIDs.filter { !runningIDs.contains($0) }
    }

    private func excludedBinding(_ bundleID: String) -> Binding<Bool> {
        Binding(
            get: { store.settings.excludedBundleIDs.contains(bundleID) },
            set: { excluded in
                store.update { s in
                    s.excludedBundleIDs.removeAll { $0 == bundleID }
                    if excluded { s.excludedBundleIDs.append(bundleID) }
                }
            }
        )
    }
}

// MARK: 通用

private struct GeneralSettings: View {
    @Bindable var store: SettingsStore
    // CommandLineTools 工具链缺少 SwiftUI 宏插件，直接使用 State 属性包装器类型。
    private let languageState = State(initialValue: AppLanguage.current)

    private var language: AppLanguage {
        get { languageState.wrappedValue }
        nonmutating set { languageState.wrappedValue = newValue }
    }

    var body: some View {
        Form {
            Section {
                Toggle("登录时启动", isOn: $store.settings.launchAtLogin)
                Picker("语言", selection: Binding(get: { language }, set: { language = $0; $0.apply() })) {
                    Text("跟随系统").tag(AppLanguage.system)
                    // 语言名称始终用该语言本身显示，不翻译。
                    Text(verbatim: "简体中文").tag(AppLanguage.simplifiedChinese)
                    Text(verbatim: "English").tag(AppLanguage.english)
                }
                if language != AppLanguage.atLaunch {
                    HStack {
                        Text("重新启动后生效。").foregroundStyle(.secondary)
                        Spacer()
                        Button("重新启动 WindowDeck") { PermissionService.relaunch() }
                    }
                }
            }
        }
    }
}

// MARK: 权限与诊断

private struct DiagnosticsView: View {
    let app: AppDelegate
    @Bindable var store: SettingsStore
    private let messageState = State(initialValue: String?.none)

    private var message: String? {
        get { messageState.wrappedValue }
        nonmutating set { messageState.wrappedValue = newValue }
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            Form {
                Section("权限") {
                    PermissionRow(
                        title: String(localized: "辅助功能"),
                        detail: String(localized: "必需：监听原生调度中心、读取窗口与执行跳转关闭"),
                        granted: PermissionService.isAccessibilityTrusted,
                        action: {
                            PermissionService.requestAccessibility()
                            PermissionService.openAccessibilitySettings()
                        }
                    )
                    HStack {
                        Spacer()
                        Button("重新启动 WindowDeck") { PermissionService.relaunch() }
                    }
                }
                Section("系统能力") {
                    ForEach(app.capabilities.items) { item in
                        HStack(alignment: .top) {
                            Image(systemName: item.available ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundStyle(item.available ? .green : .red)
                            VStack(alignment: .leading) {
                                Text(item.name)
                                if !item.available {
                                    Text("降级：\(item.fallback)").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                Section("原生调度中心状态") {
                    let grouped = MissionControlCompanionController.isNativeGroupByAppEnabled
                    LabeledContent(
                        "按应用程序成组窗口",
                        value: grouped ? String(localized: "已开启") : String(localized: "未开启")
                    )
                }
                Section("配置") {
                    HStack {
                        Button("导出配置…", action: exportSettings)
                        Button("导入配置…", action: importSettings)
                        Button("导出诊断信息…", action: exportDiagnostics)
                        Spacer()
                        Button("恢复默认设置", role: .destructive) { store.resetToDefaults() }
                    }
                    if let message {
                        Text(message).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func exportSettings() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "WindowDeck-settings.json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try store.exportData().write(to: url)
            message = String(localized: "已导出到 \(url.path)")
        } catch {
            message = String(localized: "导出失败：\(error.localizedDescription)")
        }
    }

    private func importSettings() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try store.importData(Data(contentsOf: url))
            message = String(localized: "已导入")
        } catch {
            message = String(localized: "导入失败：\(error.localizedDescription)")
        }
    }

    private func exportDiagnostics() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "WindowDeck-diagnostics.txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        var lines: [String] = []
        lines.append("macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        lines.append(String(localized: "辅助功能=\(String(PermissionService.isAccessibilityTrusted)) 按应用成组=\(String(MissionControlCompanionController.isNativeGroupByAppEnabled))"))
        for item in app.capabilities.items { lines.append("\(item.name): \(item.available)") }
        let snapshot = app.catalog.snapshot()
        // 不导出窗口标题，只导出数量。
        lines.append("apps=\(snapshot.apps.count) windows=\(snapshot.windows.count) currentSpaces=\(snapshot.currentSpaceIDs.count)")
        if let data = try? store.exportData(), let json = String(data: data, encoding: .utf8) {
            lines.append("settings:\n\(json)")
        }
        lines.append("logs:\n" + Log.exportCurrentProcessLogs())
        do {
            try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
            message = String(localized: "已导出到 \(url.path)")
        } catch {
            message = String(localized: "导出失败：\(error.localizedDescription)")
        }
    }
}

struct PermissionRow: View {
    let title: String
    let detail: String
    let granted: Bool
    let action: () -> Void

    var body: some View {
        HStack {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(granted ? .green : .orange)
            VStack(alignment: .leading) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if granted {
                Text("已授权").foregroundStyle(.secondary)
            } else {
                Button("去授权", action: action)
            }
        }
    }
}
