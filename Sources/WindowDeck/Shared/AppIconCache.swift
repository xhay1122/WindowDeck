import AppKit

/// 按 PID 缓存运行中应用的图标，避免高频刷新时在主线程同步触发 IconServices IPC。
@MainActor
final class AppIconCache {
    static let shared = AppIconCache()
    private var cache: [pid_t: NSImage] = [:]

    func icon(for pid: pid_t) -> NSImage? {
        if let cached = cache[pid] { return cached }
        guard let icon = NSRunningApplication(processIdentifier: pid)?.icon else { return nil }
        cache[pid] = icon
        return icon
    }

    func remove(pid: pid_t) {
        cache[pid] = nil
    }
}
