import AppKit
import CryptoKit
import ImageIO
import WindowDeckCore

/// 读取并缓存 Chrome（含 Beta / Dev / Canary）标签页的网站图标。
///
/// 两层获取策略：
/// 1. **优先读取 Chrome 本地 `Favicons` SQLite 数据库**（0 网络请求，完整覆盖内网 / SSO / SVG 转位图；
///    在 macOS 应用数据保护 `com.apple.macl` 生效的机器上需要授予完全磁盘访问权限）；
/// 2. **本地磁盘缓存 + 本机直连 HTTP 兜底**（当本地库受 `EPERM` 拦截或单个标签未命中时自动启用：
///    直连 `<origin>/favicon.ico`，失败时读取同站 HTML `<link rel="icon">`，跳过跨域名 SSO 登录跳转，结果持久化到 Caches 目录）。
@MainActor
final class BrowserFaviconService {
    /// 某个浏览器的图标缓存新增了条目（参数为 bundleID）。
    var onChange: ((String) -> Void)?

    private struct Cache {
        /// URL → 图标（精确或按 origin 复用）。
        var imagesByURL: [String: NSImage] = [:]
        /// Origin（`scheme://host[:port]`）→ 图标（来自磁盘缓存或 HTTP 兜底）。
        var imagesByOrigin: [String: NSImage] = [:]
        /// 本地 DB 未命中的 URL → 对应 DB 指纹。
        var dbMisses: [String: String] = [:]
        /// HTTP 未命中的 Origin → 过期时间（避免重复请求不可达或纯 SSO 站点）。
        var httpMissUntil: [String: Date] = [:]
    }

    private let dbQueue = DispatchQueue(label: "com.windowdeck.browserfavicons.db", qos: .userInitiated)
    private var caches: [String: Cache] = [:]
    private var inFlightDB: Set<String> = []
    private var pendingURLs: [String: Set<String>] = [:]
    private var inFlightOrigins: Set<String> = []
    private var loggedPermissionDenied: Set<String> = []
    private let maxCachedIconsPerBrowser = 500
    private let httpMissCooldown: TimeInterval = 600
    private let diskCacheTTL: TimeInterval = 7 * 24 * 3600

    private let diskCacheDir: URL? = {
        guard let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let bundle = Bundle.main.bundleIdentifier ?? "app.windowdeck.WindowDeck"
        let dir = base.appendingPathComponent(bundle, isDirectory: true).appendingPathComponent("favicons", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    /// 同步读取已缓存的网站图标字典（优先精确 URL 命中，其次按 Origin 复用）。
    func cachedIcons(for urls: [String], bundleID: String) -> [String: NSImage] {
        guard let cache = caches[bundleID] else { return [:] }
        var result: [String: NSImage] = [:]
        for url in urls {
            if let image = cache.imagesByURL[url] {
                result[url] = image
            } else if let origin = ChromeFaviconReader.originURL(for: url)?.absoluteString,
                      let image = cache.imagesByOrigin[origin] {
                result[url] = image
            }
        }
        return result
    }

    /// 异步预取一批标签页的网站图标；仅在真正解析出新图标时触发 `onChange`。
    func prefetch(urls: [String], bundleID: String) {
        guard !urls.isEmpty else { return }
        pendingURLs[bundleID, default: []].formUnion(urls)
        guard !inFlightDB.contains(bundleID) else { return }
        drain(bundleID: bundleID)
    }

    private func drain(bundleID: String) {
        guard let batchSet = pendingURLs.removeValue(forKey: bundleID), !batchSet.isEmpty else { return }
        let batch = Array(batchSet)
        let cache = caches[bundleID] ?? Cache()
        let knownURLs = Set(cache.imagesByURL.keys)
        let knownOrigins = Set(cache.imagesByOrigin.keys)
        let knownDBMisses = cache.dbMisses
        let cacheDir = diskCacheDir
        let ttl = diskCacheTTL
        inFlightDB.insert(bundleID)

        dbQueue.async { [weak self] in
            let outcome = Self.loadFromLocalSources(
                urls: batch,
                bundleID: bundleID,
                knownURLs: knownURLs,
                knownOrigins: knownOrigins,
                knownDBMisses: knownDBMisses,
                diskCacheDir: cacheDir,
                diskCacheTTL: ttl
            )
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.inFlightDB.remove(bundleID)
                    self.applyLocalOutcome(outcome, batch: batch, bundleID: bundleID)
                    if !(self.pendingURLs[bundleID]?.isEmpty ?? true) {
                        self.drain(bundleID: bundleID)
                    }
                }
            }
        }
    }

    private func applyLocalOutcome(_ outcome: LocalOutcome, batch: [String], bundleID: String) {
        if outcome.permissionDenied, loggedPermissionDenied.insert(bundleID).inserted {
            Log.overlay.info("chrome favicons db blocked by macOS app data protection (EPERM) for \(bundleID, privacy: .public); using direct HTTP fallback")
        }

        var updated = caches[bundleID] ?? Cache()
        var addedAny = false

        for (url, cgImage) in outcome.decodedByURL {
            let image = makeImage(cgImage)
            updated.imagesByURL[url] = image
            updated.dbMisses[url] = nil
            addedAny = true
        }
        for (origin, cgImage) in outcome.decodedByOrigin {
            let image = makeImage(cgImage)
            updated.imagesByOrigin[origin] = image
            updated.httpMissUntil[origin] = nil
            addedAny = true
        }
        if let signature = outcome.dbSignature {
            for url in outcome.dbMissed {
                updated.dbMisses[url] = signature
            }
        }
        if updated.imagesByURL.count > maxCachedIconsPerBrowser {
            let keep = Set(batch)
            updated.imagesByURL = updated.imagesByURL.filter { keep.contains($0.key) }
        }
        caches[bundleID] = updated

        if addedAny {
            onChange?(bundleID)
        }

        // 仍有未命中的网页 Origin → 启动 HTTP 兜底抓取。
        let now = Date()
        var originsToFetch: [URL] = []
        var seenOrigins = Set<String>()
        for url in batch {
            guard updated.imagesByURL[url] == nil,
                  let originURL = ChromeFaviconReader.originURL(for: url) else { continue }
            let key = originURL.absoluteString
            guard updated.imagesByOrigin[key] == nil,
                  seenOrigins.insert(key).inserted,
                  !inFlightOrigins.contains(key) else { continue }
            if let until = updated.httpMissUntil[key], until > now { continue }
            originsToFetch.append(originURL)
        }

        if !originsToFetch.isEmpty {
            fetchViaHTTP(origins: originsToFetch, bundleID: bundleID)
        }
    }

    private func fetchViaHTTP(origins: [URL], bundleID: String) {
        for origin in origins { inFlightOrigins.insert(origin.absoluteString) }
        let cacheDir = diskCacheDir
        let maxConcurrent = 6

        Task { @MainActor in
            var anyAdded = false
            await withTaskGroup(of: (String, CGImage?).self) { group in
                var next = 0
                func enqueueNext() {
                    guard next < origins.count else { return }
                    let origin = origins[next]
                    next += 1
                    group.addTask {
                        let image = await Self.fetchOriginFavicon(origin: origin, diskCacheDir: cacheDir)
                        return (origin.absoluteString, image)
                    }
                }
                for _ in 0..<min(maxConcurrent, origins.count) { enqueueNext() }

                while let (originKey, cgImage) = await group.next() {
                    self.inFlightOrigins.remove(originKey)
                    var updated = self.caches[bundleID] ?? Cache()
                    if let cgImage {
                        updated.imagesByOrigin[originKey] = self.makeImage(cgImage)
                        updated.httpMissUntil[originKey] = nil
                        anyAdded = true
                        self.caches[bundleID] = updated
                        // 增量刷新：快站点先出来，不必等慢站点超时。
                        self.onChange?(bundleID)
                    } else {
                        updated.httpMissUntil[originKey] = Date().addingTimeInterval(self.httpMissCooldown)
                        self.caches[bundleID] = updated
                    }
                    enqueueNext()
                }
            }
            if anyAdded {
                Log.overlay.info("browser favicons(http): finished batch of \(origins.count) origin(s)")
            }
        }
    }

    private func makeImage(_ cgImage: CGImage) -> NSImage {
        let image = NSImage(cgImage: cgImage, size: .zero)
        image.isTemplate = false
        return image
    }

    // MARK: 阶段 1：本地 Chrome DB + 磁盘缓存

    private struct LocalOutcome: Sendable {
        var decodedByURL: [String: CGImage] = [:]
        var decodedByOrigin: [String: CGImage] = [:]
        var dbMissed: [String] = []
        var dbSignature: String?
        var permissionDenied = false
    }

    private nonisolated static func loadFromLocalSources(
        urls: [String],
        bundleID: String,
        knownURLs: Set<String>,
        knownOrigins: Set<String>,
        knownDBMisses: [String: String],
        diskCacheDir: URL?,
        diskCacheTTL: TimeInterval
    ) -> LocalOutcome {
        var outcome = LocalOutcome()

        // 1. 尝试 Chrome 本地 `Favicons` 数据库。
        if let userDataDir = ChromeFaviconReader.userDataDirectory(forBundleID: bundleID) {
            let discovery = ChromeFaviconReader.discoverFaviconDatabasesDetailed(in: userDataDir)
            outcome.permissionDenied = discovery.permissionDenied
            if !discovery.databases.isEmpty {
                let signature = ChromeFaviconReader.databaseSignature(for: discovery.databases)
                outcome.dbSignature = signature
                let needed = urls.filter { !knownURLs.contains($0) && knownDBMisses[$0] != signature }
                if !needed.isEmpty {
                    let started = Date()
                    let bitmaps = ChromeFaviconReader.loadFavicons(for: needed, from: discovery.databases)
                    for (url, bitmap) in bitmaps {
                        if let cgImage = decodeImage(bitmap.data) {
                            outcome.decodedByURL[url] = cgImage
                        }
                    }
                    outcome.dbMissed = needed.filter { outcome.decodedByURL[$0] == nil }
                    let ms = Int(Date().timeIntervalSince(started) * 1000)
                    Log.overlay.info("browser favicons(local db): matched \(outcome.decodedByURL.count)/\(needed.count) across \(discovery.databases.count) db(s) in \(ms)ms")
                }
            }
        }

        // 2. 对未命中的 Origin 尝试读取 WindowDeck 自身的磁盘缓存。
        if let diskCacheDir {
            let now = Date()
            var seenOrigins = Set<String>()
            for url in urls where !knownURLs.contains(url) && outcome.decodedByURL[url] == nil {
                guard let originKey = ChromeFaviconReader.originURL(for: url)?.absoluteString,
                      !knownOrigins.contains(originKey),
                      seenOrigins.insert(originKey).inserted else { continue }
                if let data = readDiskCache(originKey: originKey, in: diskCacheDir, now: now, ttl: diskCacheTTL),
                   let cgImage = decodeImage(data) {
                    outcome.decodedByOrigin[originKey] = cgImage
                }
            }
        }

        return outcome
    }

    // MARK: 阶段 2：本机直连 HTTP 兜底

    private nonisolated static let httpSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 2.5
        config.timeoutIntervalForResource = 4.5
        config.httpMaximumConnectionsPerHost = 2
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.waitsForConnectivity = false
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.httpAdditionalHeaders = [
            "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/135.0.0.0 Safari/537.36",
        ]
        return URLSession(configuration: config)
    }()

    private nonisolated static func fetchOriginFavicon(origin: URL, diskCacheDir: URL?) async -> CGImage? {
        // 1. 直接请求 `<origin>/favicon.ico`。
        let icoURL = origin.appendingPathComponent("favicon.ico")
        if let (data, cgImage) = await fetchDecodableImage(from: icoURL) {
            writeDiskCache(data, originKey: origin.absoluteString, in: diskCacheDir)
            return cgImage
        }

        // 2. 请求 `<origin>/` 解析 `<link rel="...icon..." href="...">`（跳过跨域名 SSO 登录页跳转）。
        let rootURL = origin.appendingPathComponent("/")
        guard let (html, finalURL) = await fetchSameHostHTML(from: rootURL, expectedHost: origin.host) else {
            return nil
        }
        let candidates = FaviconHTMLParser.extractIconURLs(fromHTML: html, baseURL: finalURL)
        for candidate in candidates.prefix(4) {
            if candidate.scheme?.lowercased() == "data" {
                if let data = FaviconHTMLParser.decodeDataURL(candidate), let cgImage = decodeImage(data) {
                    writeDiskCache(data, originKey: origin.absoluteString, in: diskCacheDir)
                    return cgImage
                }
                continue
            }
            if let (data, cgImage) = await fetchDecodableImage(from: candidate) {
                writeDiskCache(data, originKey: origin.absoluteString, in: diskCacheDir)
                return cgImage
            }
        }
        return nil
    }

    private nonisolated static func fetchDecodableImage(from url: URL) async -> (Data, CGImage)? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 2.5
        guard let (data, response) = try? await httpSession.data(for: req),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              !data.isEmpty, data.count <= 512 * 1024 else {
            return nil
        }
        // 排除重定向到登录页返回的 HTML。
        if let mime = http.mimeType?.lowercased(), mime.contains("html") || mime.contains("text/") {
            return nil
        }
        guard let cgImage = decodeImage(data) else { return nil }
        return (data, cgImage)
    }

    private nonisolated static func fetchSameHostHTML(from url: URL, expectedHost: String?) async -> (String, URL)? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 2.5
        guard let (data, response) = try? await httpSession.data(for: req),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let finalURL = http.url,
              sameHostIgnoringWww(finalURL.host, expectedHost),
              !data.isEmpty else {
            return nil
        }
        let capped = data.count > 131_072 ? data.prefix(131_072) : data[...]
        guard let html = String(data: capped, encoding: .utf8) ?? String(data: capped, encoding: .isoLatin1) else {
            return nil
        }
        return (html, finalURL)
    }

    private nonisolated static func sameHostIgnoringWww(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let a = lhs?.lowercased(), let b = rhs?.lowercased() else { return false }
        let strip: (String) -> String = { $0.hasPrefix("www.") ? String($0.dropFirst(4)) : $0 }
        return strip(a) == strip(b)
    }

    // MARK: 磁盘缓存与解码

    private nonisolated static func cacheFileURL(originKey: String, in dir: URL) -> URL {
        let digest = SHA256.hash(data: Data(originKey.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return dir.appendingPathComponent(hex + ".img", isDirectory: false)
    }

    private nonisolated static func readDiskCache(originKey: String, in dir: URL, now: Date, ttl: TimeInterval) -> Data? {
        let file = cacheFileURL(originKey: originKey, in: dir)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
              let modified = attrs[.modificationDate] as? Date,
              now.timeIntervalSince(modified) < ttl else {
            return nil
        }
        return try? Data(contentsOf: file)
    }

    private nonisolated static func writeDiskCache(_ data: Data, originKey: String, in dir: URL?) {
        guard let dir else { return }
        let file = cacheFileURL(originKey: originKey, in: dir)
        try? data.write(to: file, options: [.atomic])
    }

    private nonisolated static func decodeImage(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}
