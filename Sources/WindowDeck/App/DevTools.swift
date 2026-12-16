import AppKit
import WindowDeckCore

/// 开发用命令行入口：
///   --self-test               打印能力 / 权限 / 原生调度中心开关 / 窗口目录统计（不输出窗口标题）后退出
///   --render-preview <dir>    用合成数据离屏渲染调度中心增强与桌面悬浮球到 PNG（深色 + 浅色），便于视觉验收（不需要任何权限）
@MainActor
enum DevTools {
    static func handle(arguments: [String]) -> Bool {
        if arguments.contains("--self-test") {
            runSelfTest()
            return true
        }
        if let index = arguments.firstIndex(of: "--render-preview") {
            let dir = arguments.indices.contains(index + 1) ? arguments[index + 1] : FileManager.default.currentDirectoryPath
            renderPreviews(to: URL(fileURLWithPath: dir))
            return true
        }
        return false
    }

    // MARK: 自检

    private static var retained: [AnyObject] = []

    private static func runSelfTest() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let caps = CapabilityRegistry.probe()
        print("== capabilities")
        for item in caps.items { print("  \(item.available ? "✓" : "✗") \(item.name)") }
        print("== permissions & system")
        print("  accessibility=\(PermissionService.isAccessibilityTrusted) groupByApp=\(MissionControlCompanionController.isNativeGroupByAppEnabled)")
        print("  currentSpaces=\(SkyLight.currentSpaceIDs().count)")

        let store = SettingsStore(defaults: UserDefaults(suiteName: "windowdeck.selftest") ?? .standard)
        let catalog = WindowCatalog(settingsStore: store, capabilities: caps)
        retained.append(catalog)
        let started = Date()
        catalog.start()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            MainActor.assumeIsolated {
                let begin = Date()
                let snapshot = catalog.snapshot()
                let snapshotMs = Date().timeIntervalSince(begin) * 1000
                print("== catalog after \(String(format: "%.1f", Date().timeIntervalSince(started)))s: \(snapshot.apps.count) apps, \(snapshot.windows.count) windows (snapshot \(String(format: "%.1f", snapshotMs))ms)")
                for app in snapshot.apps where !app.windowIDs.isEmpty {
                    let windows = snapshot.windows(of: app)
                    let minimized = windows.filter(\.isMinimized).count
                    print("  \(app.name): \(windows.count) windows (minimized \(minimized))\(app.isHidden ? " [hidden]" : "")")
                }
                exit(0)
            }
        }
        NSApplication.shared.run()
    }

    // MARK: 离屏预览

    private static func renderPreviews(to dir: URL) {
        NSApplication.shared.setActivationPolicy(.prohibited)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for isDark in [true, false] {
            renderMissionControlCompanionShowcase(
                dark: isDark,
                to: dir.appendingPathComponent(isDark ? "mc-companion.png" : "mc-companion-light.png")
            )
            renderFloatingWheelShowcase(
                dark: isDark,
                to: dir.appendingPathComponent(isDark ? "floating-wheel.png" : "floating-wheel-light.png")
            )
        }
    }

    private final class FlippedPreviewCanvas: NSView {
        override var isFlipped: Bool { true }
    }

    /// 离屏渲染原生调度中心增强（左：悬停 VS Code 多窗口堆叠模式；右：侧边常驻含多应用切换条模式）。
    private static func renderMissionControlCompanionShowcase(dark: Bool, to url: URL) {
        let canvasSize = CGSize(width: 820, height: 620)
        let canvas = FlippedPreviewCanvas(frame: CGRect(origin: .zero, size: canvasSize))
        canvas.wantsLayer = true
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: canvasSize), styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = canvas

        func badgeIcon(color: NSColor, glyph: String) -> NSImage {
            NSImage(size: NSSize(width: 64, height: 64), flipped: false) { r in
                let inset = r.insetBy(dx: 4, dy: 4)
                color.setFill()
                NSBezierPath(roundedRect: inset, xRadius: 14, yRadius: 14).fill()
                let attr = NSAttributedString(
                    string: glyph,
                    attributes: [.font: NSFont.systemFont(ofSize: 28, weight: .bold), .foregroundColor: NSColor.white]
                )
                let sz = attr.size()
                attr.draw(at: NSPoint(x: inset.midX - sz.width / 2, y: inset.midY - sz.height / 2))
                return true
            }
        }

        let now = Date()
        let rawVSCode: [MissionControlRawWindow] = [
            .init(windowID: 101, displayID: 2, bundleID: "com.microsoft.VSCode", spaceID: 101, appName: "Code", pid: 10,
                  title: "MissionControlCompanionLayout.swift — WindowDeck", mcFrameAX: CGRect(x: 120, y: 200, width: 800, height: 500),
                  lastFocusedAt: now, zOrderIndex: 0),
            .init(windowID: 102, displayID: 2, bundleID: "com.microsoft.VSCode", spaceID: 101, appName: "Code", pid: 10,
                  title: "types.rs — sample-service", mcFrameAX: CGRect(x: 150, y: 220, width: 800, height: 500),
                  lastFocusedAt: now.addingTimeInterval(-20), zOrderIndex: 1),
            .init(windowID: 103, displayID: 2, bundleID: "com.microsoft.VSCode", spaceID: 101, appName: "Code", pid: 10,
                  title: "verify.py — analytics-cli", mcFrameAX: CGRect(x: 180, y: 240, width: 800, height: 500),
                  lastFocusedAt: now.addingTimeInterval(-60), zOrderIndex: 2),
            .init(windowID: 104, displayID: 2, bundleID: "com.microsoft.VSCode", spaceID: 101, appName: "Code", pid: 10,
                  title: "Git: 更改 (0 文件) — feature-search", mcFrameAX: CGRect(x: 200, y: 250, width: 800, height: 500),
                  lastFocusedAt: now.addingTimeInterval(-120), zOrderIndex: 3),
            .init(windowID: 105, displayID: 2, bundleID: "com.microsoft.VSCode", spaceID: 101, appName: "Code", pid: 10,
                  title: "Preview README.md — docs-site", mcFrameAX: CGRect(x: 220, y: 260, width: 800, height: 500),
                  lastFocusedAt: now.addingTimeInterval(-180), zOrderIndex: 4),
            .init(windowID: 106, displayID: 2, bundleID: "com.microsoft.VSCode", spaceID: 101, appName: "Code", pid: 10,
                  title: "欢迎 — sample-cli", mcFrameAX: CGRect(x: 240, y: 270, width: 800, height: 500),
                  lastFocusedAt: now.addingTimeInterval(-240), zOrderIndex: 5),
            .init(windowID: 107, displayID: 2, bundleID: "com.microsoft.VSCode", spaceID: 101, appName: "Code", pid: 10,
                  title: "server.ts — ExampleService [SSH: devbox.example.com]", mcFrameAX: CGRect(x: 260, y: 280, width: 800, height: 500),
                  lastFocusedAt: now.addingTimeInterval(-300), zOrderIndex: 6),
        ]
        let rawSafari: [MissionControlRawWindow] = [
            .init(windowID: 201, displayID: 2, bundleID: "com.apple.Safari", spaceID: 101, appName: "Safari", pid: 20,
                  title: "Safari", mcFrameAX: CGRect(x: 1200, y: 300, width: 600, height: 420), zOrderIndex: 0),
            .init(windowID: 202, displayID: 2, bundleID: "com.apple.Safari", spaceID: 101, appName: "Safari", pid: 20,
                  title: "Design Spec — Overview", mcFrameAX: CGRect(x: 1240, y: 320, width: 600, height: 420), zOrderIndex: 1),
            .init(windowID: 203, displayID: 2, bundleID: "com.apple.Safari", spaceID: 101, appName: "Safari", pid: 20,
                  title: "Release Notes — WindowDeck", mcFrameAX: CGRect(x: 1280, y: 340, width: 600, height: 420), zOrderIndex: 2),
        ]

        let groups = MissionControlCompanionLayout.buildGroups(
            from: rawVSCode + rawSafari,
            currentSpaceIDs: [101],
            minWindowCount: 2,
            sortOrder: .title,
            cleanup: TitleCleanup()
        )
        let codeIcon = badgeIcon(color: .systemBlue, glyph: "C")
        let safariIcon = badgeIcon(color: .systemTeal, glyph: "S")

        // 左卡：悬停多窗口堆叠（无应用切换条，按标题 A→Z 排序）
        let leftView = MissionControlCompanionView(frame: .zero)
        let leftSize = leftView.configure(
            group: groups[0],
            icon: codeIcon,
            sortOrder: .title,
            showCloseButton: true
        )
        leftView.frame = CGRect(x: 36, y: 40, width: leftSize.width, height: leftSize.height)
        leftView.setPreviewState(hoveredRowIndex: nil, closeHovered: false, linkedWindowID: 102)
        canvas.addSubview(leftView)

        // 右卡：侧边常驻模式（含多应用切换条，按最近使用排序）
        let recentGroups = MissionControlCompanionLayout.buildGroups(
            from: rawVSCode + rawSafari,
            currentSpaceIDs: [101],
            minWindowCount: 2,
            sortOrder: .recent,
            cleanup: TitleCleanup()
        )
        let rightView = MissionControlCompanionView(frame: .zero)
        let rightSize = rightView.configure(
            group: recentGroups[0],
            icon: codeIcon,
            sortOrder: .recent,
            showCloseButton: true,
            switcherGroups: [(recentGroups[0], codeIcon), (recentGroups[1], safariIcon)]
        )
        rightView.frame = CGRect(x: 426, y: 40, width: rightSize.width, height: rightSize.height)
        rightView.setPreviewState(hoveredRowIndex: 0, closeHovered: false, sortHovered: true)
        canvas.addSubview(rightView)

        canvas.layoutSubtreeIfNeeded()
        canvas.displayIfNeeded()
        write(view: canvas, dark: dark, scale: 2, to: url)
        print("rendered \(url.lastPathComponent)")
    }

    /// 离屏渲染悬浮球各数量（0…12）、多页胶囊、悬停状态、名称气泡与多窗口子菜单，用于视觉验收。
    private static func renderFloatingWheelShowcase(dark: Bool, to url: URL) {
        let canvasSize = CGSize(width: 1120, height: 680)
        let canvas = FlippedPreviewCanvas(frame: CGRect(origin: .zero, size: canvasSize))
        canvas.wantsLayer = true
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: canvasSize), styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = canvas

        let iconPalette: [(String, NSColor, String)] = [
            ("Code", .systemBlue, "C"),
            ("Safari", .systemTeal, "S"),
            ("Terminal", .init(white: 0.16, alpha: 1), ">_"),
            ("Slack", .systemPurple, "#"),
            ("Finder", .systemCyan, "F"),
            ("Notes", .systemYellow, "N"),
            ("Music", .systemPink, "♪"),
            ("Mail", .systemIndigo, "@"),
            ("Arc", .systemOrange, "A"),
            ("Figma", .systemRed, "Fi"),
            ("Preview", .systemGreen, "P"),
            ("Termius", .systemMint, "T"),
        ]

        func sampleIcon(_ idx: Int) -> NSImage {
            let (_, color, glyph) = iconPalette[idx % iconPalette.count]
            let raw = NSImage(size: NSSize(width: 128, height: 128), flipped: false) { r in
                let inset = r.insetBy(dx: 10, dy: 10)
                color.setFill()
                NSBezierPath(roundedRect: inset, xRadius: 26, yRadius: 26).fill()
                let fg: NSColor = color == .systemYellow ? .black : .white
                let attr = NSAttributedString(
                    string: glyph,
                    attributes: [.font: NSFont.systemFont(ofSize: 48, weight: .bold), .foregroundColor: fg]
                )
                let sz = attr.size()
                attr.draw(at: NSPoint(x: inset.midX - sz.width / 2, y: inset.midY - sz.height / 2))
                return true
            }
            return FloatingWheelController.makeCircularIcon(from: raw)
        }

        func makeItems(_ count: Int) -> [FloatingWheelAppItem] {
            (0..<count).map { i in
                let spec = iconPalette[i % iconPalette.count]
                let winCount = i == 0 ? 3 : (i == 3 ? 2 : 1)
                let windows = (0..<winCount).map { w in
                    var info = WindowInfo(
                        id: CGWindowID(i * 10 + w + 1),
                        pid: pid_t(i + 1),
                        title: w == 0 ? "FloatingWheelView.swift — WindowDeck" : (w == 1 ? "Design Spec — Overview" : "Scratchpad"),
                        frame: CGRect(x: 0, y: 0, width: 1200, height: 800)
                    )
                    if w == 2 { info.isMinimized = true }
                    return info
                }
                let app = AppInfo(pid: pid_t(i + 1), bundleID: "com.demo.\(spec.0.lowercased())", name: spec.0, windowIDs: windows.map(\.id))
                return FloatingWheelAppItem(app: app, windows: windows, isFrontmost: i == 0)
            }
        }

        let cases: [(label: String, count: Int, maxItems: Int, hoverIdx: Int?, active: Bool)] = [
            ("0 apps", 0, 8, nil, true),
            ("1 app", 1, 8, nil, true),
            ("2 apps", 2, 8, nil, true),
            ("3 apps", 3, 8, 0, true),
            ("4 apps", 4, 8, nil, true),
            ("5 apps", 5, 8, nil, true),
            ("6 rosette", 6, 8, 1, true),
            ("7 rosette", 7, 8, nil, true),
            ("8 rosette", 8, 8, 0, true),
            ("9 (p1/2)", 9, 8, 2, true),
            ("9 (p2/2)", 9, 8, nil, true),
            ("12 rosette", 12, 12, 4, true),
        ]

        let cols = 6
        let cellW: CGFloat = 175
        let cellH: CGFloat = 185
        for (idx, c) in cases.enumerated() {
            let col = idx % cols
            let row = idx / cols
            let cellOrigin = CGPoint(x: 32 + CGFloat(col) * cellW, y: 24 + CGFloat(row) * cellH)

            let items = makeItems(c.count)
            let pageIdx = c.label.contains("p2/2") ? 1 : 0
            let page = FloatingWheelGeometry.layout(items: items, page: pageIdx, maxItems: c.maxItems)
            let wheel = FloatingWheelView(frame: CGRect(
                x: cellOrigin.x + (cellW - page.panelSize) / 2,
                y: cellOrigin.y + (cellH - 22 - page.panelSize) / 2,
                width: page.panelSize,
                height: page.panelSize
            ))
            wheel.configure(idleOpacity: 0.42, page: page, animated: false, reduceMotion: true) { item in
                sampleIcon(Int(item.app.pid - 1))
            }
            let hoverPID = c.hoverIdx.flatMap { i in page.slots.indices.contains(i) ? page.slots[i].item.app.pid : nil }
            wheel.setPreviewState(active: c.active, hoveredPID: hoverPID)
            canvas.addSubview(wheel)

            let caption = NSTextField(labelWithString: c.label)
            caption.font = .systemFont(ofSize: 11, weight: .medium)
            caption.textColor = dark ? NSColor.white.withAlphaComponent(0.75) : NSColor.black.withAlphaComponent(0.7)
            caption.alignment = .center
            caption.frame = CGRect(x: cellOrigin.x, y: cellOrigin.y + cellH - 20, width: cellW, height: 16)
            canvas.addSubview(caption)
        }

        let badgeShort = FloatingWheelBadgeView(frame: .zero)
        let shortSize = badgeShort.configure(appName: "Termius", detail: nil)
        badgeShort.frame = CGRect(x: 60, y: 455, width: shortSize.width, height: shortSize.height)
        canvas.addSubview(badgeShort)

        let badgeLong = FloatingWheelBadgeView(frame: .zero)
        let longSize = badgeLong.configure(appName: "Code", detail: "FloatingWheelView.swift — WindowDeck")
        badgeLong.frame = CGRect(x: 60, y: 495, width: longSize.width, height: longSize.height)
        canvas.addSubview(badgeLong)

        let idleItems = makeItems(6)
        let idlePage = FloatingWheelGeometry.layout(items: idleItems, page: 0, maxItems: 8)
        let idleWheel = FloatingWheelView(frame: CGRect(x: 380, y: 445, width: idlePage.panelSize, height: idlePage.panelSize))
        idleWheel.configure(idleOpacity: 0.42, page: idlePage, animated: false, reduceMotion: true) { item in
            sampleIcon(Int(item.app.pid - 1))
        }
        idleWheel.setPreviewState(active: false, hoveredPID: nil)
        canvas.addSubview(idleWheel)

        let popover = FloatingWheelPopoverView(frame: .zero)
        let multiItem = makeItems(1)[0]
        let popSize = popover.configure(item: multiItem, icon: sampleIcon(0), sortOrder: .title, cleanup: TitleCleanup())
        popover.frame = CGRect(x: 560, y: 445, width: popSize.width, height: popSize.height)
        popover.setPreviewState(hoveredRowIndex: 0, closeHovered: true)
        canvas.addSubview(popover)

        canvas.layoutSubtreeIfNeeded()
        canvas.displayIfNeeded()
        write(view: canvas, dark: dark, scale: 2, to: url)
        print("rendered \(url.lastPathComponent)")
    }

    private static func write(view: NSView, dark: Bool, scale: CGFloat = 1, to url: URL) {
        let size = view.bounds.size
        guard let context = CGContext(
            data: nil,
            width: Int(size.width * scale),
            height: Int(size.height * scale),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }
        let backdrop = dark ? NSColor(srgbRed: 0.18, green: 0.22, blue: 0.3, alpha: 1) : NSColor(srgbRed: 0.82, green: 0.86, blue: 0.92, alpha: 1)
        context.setFillColor(backdrop.cgColor)
        context.fill(CGRect(origin: .zero, size: CGSize(width: size.width * scale, height: size.height * scale)))
        context.translateBy(x: 0, y: size.height * scale)
        context.scaleBy(x: scale, y: -scale)
        CATransaction.flush()
        view.layer?.render(in: context)
        guard let image = context.makeImage() else { return }
        let rep = NSBitmapImageRep(cgImage: image)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}
