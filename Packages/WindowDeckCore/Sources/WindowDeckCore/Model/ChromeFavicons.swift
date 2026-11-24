import Foundation
import SQLite3

/// 从 Chrome 本地 `Favicons` 数据库读取到的单张位图。
public struct FaviconBitmap: Sendable, Equatable {
    public let data: Data
    public let width: Int
    public let height: Int
    public let lastUpdated: Int64
    /// Chromium `favicons.icon_type`：`1` 表示标准 favicon，`2`/`4`/`8` 为 touch icon / manifest icon。
    public let iconType: Int

    public init(data: Data, width: Int, height: Int, lastUpdated: Int64 = 0, iconType: Int = 1) {
        self.data = data
        self.width = width
        self.height = height
        self.lastUpdated = lastUpdated
        self.iconType = iconType
    }
}

/// 发现 Chrome 本地 `Favicons` 数据库的结果。
public struct ChromeFaviconDiscoveryResult: Sendable, Equatable {
    public let databases: [URL]
    /// 目录受 macOS 应用数据保护（`com.apple.macl` / `EPERM`）拒绝访问。
    public let permissionDenied: Bool

    public init(databases: [URL], permissionDenied: Bool) {
        self.databases = databases
        self.permissionDenied = permissionDenied
    }
}

/// 从 Chrome（含 Beta / Dev / Canary）本地 `Favicons` SQLite 数据库批量读取标签页网站图标。
///
/// 设计要点：
/// - 完全本地读取，不发任何网络请求，天然支持内网 / SSO / localhost / IP 站点；
/// - 读取前把 `Favicons`（及 `-wal` / `-shm`）拷贝到临时目录，避免与运行中的 Chrome 发生锁冲突或阻塞；
/// - 查询全部命中 `icon_mapping(page_url)` 索引：先按精确候选 URL 批量 `IN` 查询，未命中再按 Origin 范围前缀（`>= 'scheme://host/' AND < 'scheme://host0'`）兜底。
public enum ChromeFaviconReader {
    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// 浏览器 Bundle ID 对应的本地用户数据目录。
    public static func userDataDirectory(
        forBundleID bundleID: String,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL? {
        let relative: String
        switch bundleID {
        case "com.google.Chrome":
            relative = "Library/Application Support/Google/Chrome"
        case "com.google.Chrome.beta":
            relative = "Library/Application Support/Google/Chrome Beta"
        case "com.google.Chrome.dev":
            relative = "Library/Application Support/Google/Chrome Dev"
        case "com.google.Chrome.canary":
            relative = "Library/Application Support/Google/Chrome Canary"
        default:
            return nil
        }
        return homeDirectory.appendingPathComponent(relative, isDirectory: true)
    }

    /// 发现一个 Chrome 用户数据目录下所有可用的 `Favicons` 数据库文件，按最近活跃的 Profile 优先排序。
    public static func discoverFaviconDatabases(in userDataDir: URL) -> [URL] {
        discoverFaviconDatabasesDetailed(in: userDataDir).databases
    }

    /// 发现 `Favicons` 数据库，并区分“无权限（macOS 应用数据保护 / EPERM）”与“未安装或空目录”。
    public static func discoverFaviconDatabasesDetailed(in userDataDir: URL) -> ChromeFaviconDiscoveryResult {
        let fm = FileManager.default
        var orderedProfiles: [String] = []
        var seen = Set<String>()
        var permissionDenied = false

        func checkPermissionError(_ error: Error) {
            let ns = error as NSError
            if (ns.domain == NSCocoaErrorDomain && ns.code == NSFileReadNoPermissionError)
                || (ns.domain == NSPOSIXErrorDomain && (ns.code == Int(EPERM) || ns.code == Int(EACCES))) {
                permissionDenied = true
            } else if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError,
                      underlying.domain == NSPOSIXErrorDomain,
                      underlying.code == Int(EPERM) || underlying.code == Int(EACCES) {
                permissionDenied = true
            }
        }

        func appendProfile(_ name: String) {
            guard !name.isEmpty, seen.insert(name).inserted else { return }
            orderedProfiles.append(name)
        }

        // 1. 优先从 `Local State` 读取最近使用的 Profile 顺序。
        let localStateURL = userDataDir.appendingPathComponent("Local State", isDirectory: false)
        do {
            let data = try Data(contentsOf: localStateURL)
            if let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let profile = root["profile"] as? [String: Any] {
                if let lastUsed = profile["last_used"] as? String {
                    appendProfile(lastUsed)
                }
                if let lastActive = profile["last_active_profiles"] as? [String] {
                    for name in lastActive { appendProfile(name) }
                }
                if let infoCache = profile["info_cache"] as? [String: Any] {
                    let sorted = infoCache.keys.sorted { lhs, rhs in
                        let la = (infoCache[lhs] as? [String: Any])?["active_time"] as? Double ?? 0
                        let ra = (infoCache[rhs] as? [String: Any])?["active_time"] as? Double ?? 0
                        return la != ra ? la > ra : lhs < rhs
                    }
                    for name in sorted { appendProfile(name) }
                }
            }
        } catch {
            checkPermissionError(error)
        }

        // 2. 扫描目录兜底（`Local State` 缺失或包含未登记目录时）。
        appendProfile("Default")
        do {
            let entries = try fm.contentsOfDirectory(at: userDataDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
            var regularDirs: [String] = []
            var lowPriorityDirs: [String] = []
            for entry in entries {
                guard (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
                let name = entry.lastPathComponent
                if name == "System Profile" || name == "Guest Profile" {
                    lowPriorityDirs.append(name)
                } else {
                    regularDirs.append(name)
                }
            }
            for name in regularDirs.sorted() { appendProfile(name) }
            for name in lowPriorityDirs.sorted() { appendProfile(name) }
        } catch {
            checkPermissionError(error)
        }

        let databases = orderedProfiles.compactMap { name -> URL? in
            let dbURL = userDataDir.appendingPathComponent(name, isDirectory: true).appendingPathComponent("Favicons", isDirectory: false)
            return fm.fileExists(atPath: dbURL.path) ? dbURL : nil
        }
        return ChromeFaviconDiscoveryResult(databases: databases, permissionDenied: databases.isEmpty && permissionDenied)
    }

    /// 提取规范化的网页 Origin（`scheme://host[:port]`，仅限 `http` / `https`）。
    public static func originURL(for urlString: String) -> URL? {
        guard let parsed = parseWebURL(urlString) else { return nil }
        return URL(string: "\(parsed.scheme)://\(parsed.host)\(parsed.portSuffix)")
    }

    /// 计算一组 `Favicons` 数据库（含 `-wal`）的轻量指纹，用于判断 Chrome 是否有新的图标写入。
    public static func databaseSignature(for databaseURLs: [URL]) -> String {
        let fm = FileManager.default
        var parts: [String] = []
        parts.reserveCapacity(databaseURLs.count * 2)
        for dbURL in databaseURLs {
            for url in [dbURL, URL(fileURLWithPath: dbURL.path + "-wal")] {
                if let attrs = try? fm.attributesOfItem(atPath: url.path) {
                    let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                    let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                    parts.append("\(url.path):\(size):\(Int64((mtime * 1000).rounded()))")
                }
            }
        }
        return parts.joined(separator: "|")
    }

    /// 构造精确匹配的候选 `page_url` 列表（按优先级从高到低，去重）。
    /// 非 `http` / `https` 地址返回空数组。
    public static func exactURLCandidates(for urlString: String) -> [String] {
        guard let parsed = parseWebURL(urlString) else { return [] }
        var candidates: [String] = []
        var seen = Set<String>()
        func add(_ value: String) {
            if !value.isEmpty, seen.insert(value).inserted {
                candidates.append(value)
            }
        }

        // Chrome 写入 `icon_mapping.page_url` 时会去掉 `#fragment` 并将 scheme/host 归一化为小写。
        add(parsed.withoutFragment)
        if let withoutQuery = parsed.withoutQuery {
            add(withoutQuery)
        }
        add(parsed.originPrefix)
        return candidates
    }

    /// 构造 Origin 前缀兜底列表（均以 `/` 结尾），用于 SPA 子路由或 `www.` / `http(s)` 差异时的索引范围查询。
    public static func originPrefixes(for urlString: String) -> [String] {
        guard let parsed = parseWebURL(urlString) else { return [] }
        var prefixes: [String] = []
        var seen = Set<String>()
        func add(_ value: String) {
            if seen.insert(value).inserted {
                prefixes.append(value)
            }
        }

        add(parsed.originPrefix)

        let portSuffix = parsed.portSuffix
        let altHost: String? = if parsed.host.hasPrefix("www.") {
            String(parsed.host.dropFirst(4))
        } else if !isIPAddressOrLocalhost(parsed.host) {
            "www." + parsed.host
        } else {
            nil
        }
        if let altHost, !altHost.isEmpty {
            add("\(parsed.scheme)://\(altHost)\(portSuffix)/")
        }

        if portSuffix.isEmpty {
            let altScheme = parsed.scheme == "https" ? "http" : "https"
            add("\(altScheme)://\(parsed.host)/")
            if let altHost, !altHost.isEmpty {
                add("\(altScheme)://\(altHost)/")
            }
        }

        return prefixes
    }

    /// 从多张候选位图中选出最适合展示的一张。
    /// 策略：优先标准 favicon（`iconType == 1`）；尺寸上优先 `>= targetWidth` 中最小的（避免不必要的过大位图），
    /// 其次 `< targetWidth` 中最大的，最后按 `lastUpdated` 最新者胜出。
    public static func selectBestBitmap(from candidates: [FaviconBitmap], targetWidth: Int = 32) -> FaviconBitmap? {
        let valid = candidates.filter { !$0.data.isEmpty }
        guard !valid.isEmpty else { return nil }
        return valid.min { a, b in
            let aStandard = a.iconType == 1
            let bStandard = b.iconType == 1
            if aStandard != bStandard { return aStandard }

            let aRank = sizeRank(width: a.width, target: targetWidth)
            let bRank = sizeRank(width: b.width, target: targetWidth)
            if aRank != bRank { return aRank < bRank }

            if a.lastUpdated != b.lastUpdated { return a.lastUpdated > b.lastUpdated }
            return a.data.count > b.data.count
        }
    }

    /// 批量从指定的 `Favicons` 数据库列表中读取给定 URL 的网站图标（key 为传入的原始 URL 字符串）。
    public static func loadFavicons(
        for urls: [String],
        from databaseURLs: [URL],
        targetWidth: Int = 32
    ) -> [String: FaviconBitmap] {
        guard !urls.isEmpty, !databaseURLs.isEmpty else { return [:] }
        var remaining: [String] = []
        var seen = Set<String>()
        for url in urls where seen.insert(url).inserted {
            if parseWebURL(url) != nil {
                remaining.append(url)
            }
        }
        guard !remaining.isEmpty else { return [:] }

        var resolved: [String: FaviconBitmap] = [:]
        for dbURL in databaseURLs {
            guard !remaining.isEmpty else { break }
            let matched = querySingleDatabase(dbURL, urls: remaining, targetWidth: targetWidth)
            if !matched.isEmpty {
                for (url, bitmap) in matched {
                    resolved[url] = bitmap
                }
                remaining.removeAll { resolved[$0] != nil }
            }
        }
        return resolved
    }

    // MARK: 内部查询

    private static func querySingleDatabase(
        _ dbURL: URL,
        urls: [String],
        targetWidth: Int
    ) -> [String: FaviconBitmap] {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("windowdeck-favicons-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        } catch {
            return [:]
        }
        defer { try? fm.removeItem(at: tempDir) }

        let copiedDB = tempDir.appendingPathComponent("Favicons", isDirectory: false)
        do {
            try fm.copyItem(at: dbURL, to: copiedDB)
        } catch {
            return [:]
        }
        // 同步拷贝 WAL / SHM（若存在），确保读取到 Chrome 最近刚写入尚未 checkpoint 的图标。
        for suffix in ["-wal", "-shm"] {
            let src = URL(fileURLWithPath: dbURL.path + suffix)
            if fm.fileExists(atPath: src.path) {
                let dst = URL(fileURLWithPath: copiedDB.path + suffix)
                try? fm.copyItem(at: src, to: dst)
            }
        }

        var db: OpaquePointer?
        // 在临时拷贝上以 READWRITE 打开，允许 SQLite 正常回放 `-wal` 日志；失败时退回只读。
        var rc = sqlite3_open_v2(copiedDB.path, &db, SQLITE_OPEN_READWRITE, nil)
        if rc != SQLITE_OK {
            if let db { sqlite3_close(db) }
            db = nil
            rc = sqlite3_open_v2(copiedDB.path, &db, SQLITE_OPEN_READONLY, nil)
        }
        guard rc == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return [:]
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 200)

        let hasFaviconsTable = tableExists(db: db, name: "favicons")
        var resolved: [String: FaviconBitmap] = [:]

        // 阶段 1：按精确候选 URL 批量 `IN` 查询。
        var candidatesByURL: [String: [String]] = [:]
        var allCandidates: [String] = []
        var seenCandidate = Set<String>()
        for url in urls {
            let list = exactURLCandidates(for: url)
            candidatesByURL[url] = list
            for c in list where seenCandidate.insert(c).inserted {
                allCandidates.append(c)
            }
        }

        if !allCandidates.isEmpty {
            var bitmapsByPageURL: [String: [FaviconBitmap]] = [:]
            let chunkSize = 200
            var offset = 0
            while offset < allCandidates.count {
                let end = min(offset + chunkSize, allCandidates.count)
                let chunk = Array(allCandidates[offset..<end])
                queryExactURLs(db: db, pageURLs: chunk, hasFaviconsTable: hasFaviconsTable, into: &bitmapsByPageURL)
                offset = end
            }

            for url in urls {
                for candidate in candidatesByURL[url] ?? [] {
                    if let list = bitmapsByPageURL[candidate],
                       let best = selectBestBitmap(from: list, targetWidth: targetWidth) {
                        resolved[url] = best
                        break
                    }
                }
            }
        }

        // 阶段 2：未命中的 URL 按 Origin 前缀做索引范围查询（`>= 'https://host/' AND < 'https://host0'`）。
        let unresolved = urls.filter { resolved[$0] == nil }
        if !unresolved.isEmpty {
            var prefixCache: [String: FaviconBitmap?] = [:]
            for url in unresolved {
                for prefix in originPrefixes(for: url) {
                    let cached: FaviconBitmap?
                    if let entry = prefixCache[prefix] {
                        cached = entry
                    } else {
                        let fetched = queryOriginPrefix(db: db, prefix: prefix, hasFaviconsTable: hasFaviconsTable, targetWidth: targetWidth)
                        prefixCache[prefix] = fetched
                        cached = fetched
                    }
                    if let cached {
                        resolved[url] = cached
                        break
                    }
                }
            }
        }

        return resolved
    }

    private static func tableExists(db: OpaquePointer, name: String) -> Bool {
        let sql = "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ? LIMIT 1"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, name, -1, sqliteTransient)
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    private static func queryExactURLs(
        db: OpaquePointer,
        pageURLs: [String],
        hasFaviconsTable: Bool,
        into result: inout [String: [FaviconBitmap]]
    ) {
        let placeholders = Array(repeating: "?", count: pageURLs.count).joined(separator: ",")
        let sql = if hasFaviconsTable {
            """
            SELECT m.page_url, b.width, b.height, b.image_data, b.last_updated, COALESCE(f.icon_type, 1)
            FROM icon_mapping m
            JOIN favicon_bitmaps b ON m.icon_id = b.icon_id
            LEFT JOIN favicons f ON m.icon_id = f.id
            WHERE m.page_url IN (\(placeholders))
              AND b.image_data IS NOT NULL AND length(b.image_data) > 0
            """
        } else {
            """
            SELECT m.page_url, b.width, b.height, b.image_data, b.last_updated, 1
            FROM icon_mapping m
            JOIN favicon_bitmaps b ON m.icon_id = b.icon_id
            WHERE m.page_url IN (\(placeholders))
              AND b.image_data IS NOT NULL AND length(b.image_data) > 0
            """
        }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        for (i, url) in pageURLs.enumerated() {
            sqlite3_bind_text(stmt, Int32(i + 1), url, -1, sqliteTransient)
        }
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let cPageURL = sqlite3_column_text(stmt, 0),
                  let blobPtr = sqlite3_column_blob(stmt, 3) else { continue }
            let byteCount = Int(sqlite3_column_bytes(stmt, 3))
            guard byteCount > 0 else { continue }
            let pageURL = String(cString: cPageURL)
            let width = Int(sqlite3_column_int(stmt, 1))
            let height = Int(sqlite3_column_int(stmt, 2))
            let data = Data(bytes: blobPtr, count: byteCount)
            let lastUpdated = sqlite3_column_int64(stmt, 4)
            let iconType = Int(sqlite3_column_int(stmt, 5))
            result[pageURL, default: []].append(FaviconBitmap(data: data, width: width, height: height, lastUpdated: lastUpdated, iconType: iconType))
        }
    }

    private static func queryOriginPrefix(
        db: OpaquePointer,
        prefix: String,
        hasFaviconsTable: Bool,
        targetWidth: Int
    ) -> FaviconBitmap? {
        guard prefix.hasSuffix("/") else { return nil }
        // `'/'` 的 ASCII 是 47，`'0'` 是 48；用 `[prefix, upperBound)` 做范围扫描可直接走 `icon_mapping_page_url_idx` B-tree 索引。
        let upperBound = String(prefix.dropLast()) + "0"
        let sql = if hasFaviconsTable {
            """
            SELECT b.width, b.height, b.image_data, b.last_updated, COALESCE(f.icon_type, 1)
            FROM icon_mapping m
            JOIN favicon_bitmaps b ON m.icon_id = b.icon_id
            LEFT JOIN favicons f ON m.icon_id = f.id
            WHERE m.page_url >= ? AND m.page_url < ?
              AND b.image_data IS NOT NULL AND length(b.image_data) > 0
            ORDER BY CASE WHEN COALESCE(f.icon_type, 1) = 1 THEN 0 ELSE 1 END, b.last_updated DESC
            LIMIT 24
            """
        } else {
            """
            SELECT b.width, b.height, b.image_data, b.last_updated, 1
            FROM icon_mapping m
            JOIN favicon_bitmaps b ON m.icon_id = b.icon_id
            WHERE m.page_url >= ? AND m.page_url < ?
              AND b.image_data IS NOT NULL AND length(b.image_data) > 0
            ORDER BY b.last_updated DESC
            LIMIT 24
            """
        }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, prefix, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 2, upperBound, -1, sqliteTransient)

        var bitmaps: [FaviconBitmap] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let blobPtr = sqlite3_column_blob(stmt, 2) else { continue }
            let byteCount = Int(sqlite3_column_bytes(stmt, 2))
            guard byteCount > 0 else { continue }
            let width = Int(sqlite3_column_int(stmt, 0))
            let height = Int(sqlite3_column_int(stmt, 1))
            let data = Data(bytes: blobPtr, count: byteCount)
            let lastUpdated = sqlite3_column_int64(stmt, 3)
            let iconType = Int(sqlite3_column_int(stmt, 4))
            bitmaps.append(FaviconBitmap(data: data, width: width, height: height, lastUpdated: lastUpdated, iconType: iconType))
        }
        return selectBestBitmap(from: bitmaps, targetWidth: targetWidth)
    }

    // MARK: 辅助函数

    private struct ParsedWebURL {
        let scheme: String
        let host: String
        let portSuffix: String
        let originPrefix: String
        let withoutFragment: String
        let withoutQuery: String?
    }

    private static func parseWebURL(_ raw: String) -> ParsedWebURL? {
        guard var components = URLComponents(string: raw),
              let rawScheme = components.scheme?.lowercased(),
              rawScheme == "http" || rawScheme == "https",
              let rawHost = components.host?.lowercased(),
              !rawHost.isEmpty else {
            return nil
        }
        components.scheme = rawScheme
        components.host = rawHost
        // 默认端口（http:80 / https:443）在 Chrome 中会被省略。
        if (rawScheme == "http" && components.port == 80) || (rawScheme == "https" && components.port == 443) {
            components.port = nil
        }
        let portSuffix = components.port.map { ":\($0)" } ?? ""
        let originPrefix = "\(rawScheme)://\(rawHost)\(portSuffix)/"

        // 空路径在 Chrome 中规范化为 `/`。
        if components.percentEncodedPath.isEmpty {
            components.percentEncodedPath = "/"
        }
        components.fragment = nil
        let withoutFragment = components.string ?? originPrefix

        let withoutQuery: String?
        if components.percentEncodedQuery != nil {
            components.percentEncodedQuery = nil
            withoutQuery = components.string
        } else {
            withoutQuery = nil
        }
        return ParsedWebURL(
            scheme: rawScheme,
            host: rawHost,
            portSuffix: portSuffix,
            originPrefix: originPrefix,
            withoutFragment: withoutFragment,
            withoutQuery: withoutQuery
        )
    }

    private static func isIPAddressOrLocalhost(_ host: String) -> Bool {
        if host == "localhost" || host.contains(":") { return true }
        let parts = host.split(separator: ".")
        return parts.count == 4 && parts.allSatisfy { Int($0) != nil }
    }

    /// 尺寸优先级（越小越优）：`>= target` 的越小越好，`< target` 的越大越好，`0` 最末。
    private static func sizeRank(width: Int, target: Int) -> (Int, Int) {
        if width >= target { return (0, width - target) }
        if width > 0 { return (1, target - width) }
        return (2, 0)
    }
}

/// 从网页 HTML `<head>` 中提取 `<link rel="...icon..." href="...">` 候选图标地址（按光栅格式和尺寸优选排序）。
public enum FaviconHTMLParser {
    private struct Candidate {
        let url: URL
        let isRaster: Bool
        let isStandardIcon: Bool
        let sizeRank: (Int, Int)
        let order: Int
    }

    private static let linkTagRegex = try! NSRegularExpression(pattern: #"<link\b[^>]*>"#, options: [.caseInsensitive])
    private static let attrRegex = try! NSRegularExpression(
        pattern: #"([a-zA-Z_:][-a-zA-Z0-9_:.]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+))"#,
        options: []
    )

    /// 提取并排序页面声明的图标 URL（支持相对路径、`//cdn...` 与 `data:image/...;base64,...`）。
    public static func extractIconURLs(fromHTML html: String, baseURL: URL, targetWidth: Int = 32) -> [URL] {
        // 仅扫描 `<head>` 或前 64KB，避免在巨大页面上浪费时间。
        let slice = html.count > 65536 ? String(html.prefix(65536)) : html
        let ns = slice as NSString
        let matches = linkTagRegex.matches(in: slice, range: NSRange(location: 0, length: ns.length))
        var candidates: [Candidate] = []
        var seen = Set<String>()

        for (index, match) in matches.enumerated() {
            let tag = ns.substring(with: match.range)
            let attrs = parseAttributes(in: tag)
            guard let relRaw = attrs["rel"], let hrefRaw = attrs["href"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !hrefRaw.isEmpty else { continue }

            let relTokens = Set(relRaw.lowercased().split(whereSeparator: \.isWhitespace).map(String.init))
            let isStandard = relTokens.contains("icon")
            let isTouch = relTokens.contains("apple-touch-icon") || relTokens.contains("apple-touch-icon-precomposed")
            guard isStandard || isTouch else { continue }

            let resolved: URL?
            if hrefRaw.lowercased().hasPrefix("data:") {
                resolved = URL(string: hrefRaw)
            } else {
                resolved = URL(string: hrefRaw, relativeTo: baseURL)?.absoluteURL
            }
            guard let url = resolved, seen.insert(url.absoluteString).inserted else { continue }

            let typeAttr = attrs["type"]?.lowercased() ?? ""
            let lowerURL = url.absoluteString.lowercased()
            let isSVG = typeAttr.contains("svg") || url.pathExtension.lowercased() == "svg" || lowerURL.hasPrefix("data:image/svg")
            let width = parseLargestWidth(attrs["sizes"])
            let rank: (Int, Int) = if width >= targetWidth {
                (0, width - targetWidth)
            } else if width > 0 {
                (1, targetWidth - width)
            } else {
                (1, targetWidth)
            }
            candidates.append(Candidate(url: url, isRaster: !isSVG, isStandardIcon: isStandard, sizeRank: rank, order: index))
        }

        return candidates.sorted { a, b in
            if a.isRaster != b.isRaster { return a.isRaster }
            if a.isStandardIcon != b.isStandardIcon { return a.isStandardIcon }
            if a.sizeRank != b.sizeRank { return a.sizeRank < b.sizeRank }
            return a.order < b.order
        }.map(\.url)
    }

    /// 解码 `data:image/...;base64,...` 内联图标数据。
    public static func decodeDataURL(_ url: URL) -> Data? {
        let raw = url.absoluteString
        guard raw.lowercased().hasPrefix("data:"),
              let comma = raw.firstIndex(of: ",") else { return nil }
        let meta = raw[raw.index(raw.startIndex, offsetBy: 5)..<comma].lowercased()
        let payload = String(raw[raw.index(after: comma)...])
        if meta.contains(";base64") {
            return Data(base64Encoded: payload, options: [.ignoreUnknownCharacters])
        }
        return payload.removingPercentEncoding?.data(using: .utf8)
    }

    private static func parseAttributes(in tag: String) -> [String: String] {
        let ns = tag as NSString
        let matches = attrRegex.matches(in: tag, range: NSRange(location: 0, length: ns.length))
        var result: [String: String] = [:]
        for m in matches {
            let key = ns.substring(with: m.range(at: 1)).lowercased()
            let valueRange = [2, 3, 4].map { m.range(at: $0) }.first { $0.location != NSNotFound }
            if let valueRange {
                result[key] = ns.substring(with: valueRange)
            }
        }
        return result
    }

    private static func parseLargestWidth(_ sizes: String?) -> Int {
        guard let sizes else { return 0 }
        var best = 0
        for token in sizes.lowercased().split(whereSeparator: \.isWhitespace) {
            let parts = token.split(separator: "x")
            if let first = parts.first, let w = Int(first), w > best {
                best = w
            }
        }
        return best
    }
}
