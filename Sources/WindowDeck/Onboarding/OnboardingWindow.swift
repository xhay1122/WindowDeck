import AppKit
import SwiftUI
import WindowDeckCore

/// 首次启动引导：辅助功能（必需）→ 建议开启系统「按应用程序成组窗口」。
@MainActor
final class OnboardingWindowController: NSWindowController, NSWindowDelegate {
    private let onFinish: () -> Void

    init(app: AppDelegate, onFinish: @escaping () -> Void) {
        self.onFinish = onFinish
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 430), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = String(localized: "欢迎使用 WindowDeck")
        window.isReleasedWhenClosed = false
        super.init(window: window)
        let view = OnboardingView(app: app) { [weak self] in
            self?.close()
        }
        window.contentViewController = NSHostingController(rootView: view)
        window.center()
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show() {
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        onFinish()
    }
}

private struct OnboardingView: View {
    let app: AppDelegate
    let done: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let accessibility = PermissionService.isAccessibilityTrusted
            let grouped = MissionControlCompanionController.isNativeGroupByAppEnabled
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 12) {
                    Image(systemName: "list.bullet.rectangle.portrait.fill").font(.system(size: 36)).foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("WindowDeck").font(.title.bold())
                        Text("macOS 原生调度中心增强：多窗口堆叠时在旁浮出清晰排序清单，与系统蓝框实时联动，点击沿原生动画直达。")
                            .foregroundStyle(.secondary)
                    }
                }
                Divider()
                step(1, title: "辅助功能权限（必需）", done: accessibility) {
                    Text("用于读取原生调度中心与窗口标题、联动高亮以及聚焦 / 关闭窗口。在系统设置中打开 WindowDeck 开关后，此处会自动变为已完成。")
                    if !accessibility {
                        Button("打开授权") {
                            PermissionService.requestAccessibility()
                            PermissionService.openAccessibilitySettings()
                        }
                    }
                }
                step(2, title: "开启系统「按应用程序成组窗口」（推荐）", done: grouped) {
                    if grouped {
                        Text("已开启系统「按应用程序成组窗口」，无需修改任何触控板手势，直接使用三指上滑即可体验增强排序清单。")
                    } else {
                        Text("在 系统设置 → 桌面与程序坞 → 调度中心 中打开「按应用程序成组窗口」，让同应用多窗口自动成摞，配合 WindowDeck 排序清单效果最佳。无需关闭系统手势。")
                        Button("打开系统设置") {
                            PermissionService.openMissionControlSettings()
                        }
                    }
                }
                Spacer()
                HStack {
                    Button("打开设置…") { app.showSettings() }
                    Spacer()
                    Button("完成") { done() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!accessibility)
                }
            }
            .padding(24)
            .frame(width: 560, height: 430)
        }
    }

    @ViewBuilder
    private func step(_ index: Int, title: LocalizedStringKey, done: Bool, @ViewBuilder content: () -> some View) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle().fill(done ? Color.green : Color.secondary.opacity(0.25)).frame(width: 26, height: 26)
                if done {
                    Image(systemName: "checkmark").font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
                } else {
                    Text(verbatim: "\(index)").font(.system(size: 13, weight: .semibold))
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.headline)
                content()
            }
        }
    }
}
