import Foundation
import SQLite3
import Testing
@testable import WindowDeckCore

@Suite("ChromeFavicons")
struct ChromeFaviconsTests {
    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    // MARK: URL 解析与候选生成

    @Test func exactURLCandidatesNormalizeAndStripFragmentAndQuery() {
        let candidates = ChromeFaviconReader.exactURLCandidates(for: "HTTPS://WWW.Example.COM:443/docs/page?tab=2#section")
        #expect(candidates == [
            "https://www.example.com/docs/page?tab=2",
            "https://www.example.com/docs/page",
            "https://www.example.com/",
        ])
    }

    @Test func nonWebURLsReturnEmptyCandidates() {
        #expect(ChromeFaviconReader.exactURLCandidates(for: "chrome://settings/").isEmpty)
        #expect(ChromeFaviconReader.exactURLCandidates(for: "about:blank").isEmpty)
        #expect(ChromeFaviconReader.exactURLCandidates(for: "file:///tmp/index.html").isEmpty)
        #expect(ChromeFaviconReader.originPrefixes(for: "chrome://newtab/").isEmpty)
    }

    @Test func originPrefixesIncludeWwwAndSchemeFallbacks() {
        #expect(ChromeFaviconReader.originPrefixes(for: "https://www.figma.com/file/xyz") == [
            "https://www.figma.com/",
            "https://figma.com/",
            "http://www.figma.com/",
            "http://figma.com/",
        ])
        // IP 地址与 localhost 不加 www.，带非默认端口不跨协议。
        #expect(ChromeFaviconReader.originPrefixes(for: "http://127.0.0.1:8080/dashboard") == [
            "http://127.0.0.1:8080/",
        ])
        #expect(ChromeFaviconReader.originPrefixes(for: "http://10.0.0.10/review") == [
            "http://10.0.0.10/",
            "https://10.0.0.10/",
        ])
    }

    // MARK: 位图选择

    @Test func selectsBestBitmapPreferringStandard32px() {
        let b16 = FaviconBitmap(data: Data([1]), width: 16, height: 16, lastUpdated: 100, iconType: 1)
        let b32 = FaviconBitmap(data: Data([2]), width: 32, height: 32, lastUpdated: 90, iconType: 1)
        let b64 = FaviconBitmap(data: Data([3]), width: 64, height: 64, lastUpdated: 200, iconType: 1)
        let touch32 = FaviconBitmap(data: Data([4]), width: 32, height: 32, lastUpdated: 500, iconType: 2)

        #expect(ChromeFaviconReader.selectBestBitmap(from: [b16, b64, touch32, b32]) == b32)
        // 没有 >= 32 的标准图时选小于 32 中最大的。
        let b24 = FaviconBitmap(data: Data([5]), width: 24, height: 24, lastUpdated: 10, iconType: 1)
        #expect(ChromeFaviconReader.selectBestBitmap(from: [b16, b24, touch32]) == b24)
        // 只有 touch icon 时依然可用。
        #expect(ChromeFaviconReader.selectBestBitmap(from: [touch32]) == touch32)
    }

    // MARK: Profile 发现与 SQLite 查询

    @Test func discoversProfilesOrderedByLocalState() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wd-fav-profiles-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        for name in ["Default", "Profile 1", "Profile 2", "Guest Profile"] {
            let dir = root.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data().write(to: dir.appendingPathComponent("Favicons"))
        }
        let localState = """
        {
          "profile": {
            "last_used": "Profile 2",
            "last_active_profiles": ["Profile 2", "Default"],
            "info_cache": {
              "Default": { "active_time": 100 },
              "Profile 1": { "active_time": 200 },
              "Profile 2": { "active_time": 300 }
            }
          }
        }
        """
        try Data(localState.utf8).write(to: root.appendingPathComponent("Local State"))

        let dbs = ChromeFaviconReader.discoverFaviconDatabases(in: root)
        let names = dbs.map { $0.deletingLastPathComponent().lastPathComponent }
        #expect(names == ["Profile 2", "Default", "Profile 1", "Guest Profile"])
    }

    @Test func loadsExactAndPrefixAndMultiProfileFaviconsFromSQLite() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wd-fav-db-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let db1 = root.appendingPathComponent("Favicons1")
        let db2 = root.appendingPathComponent("Favicons2")

        let pngExact = Data([0x89, 0x50, 0x4E, 0x47, 0x01])
        let pngOrigin = Data([0x89, 0x50, 0x4E, 0x47, 0x02])
        let pngOtherSubdomain = Data([0x89, 0x50, 0x4E, 0x47, 0x03])
        let pngProfile2 = Data([0x89, 0x50, 0x4E, 0x47, 0x04])

        try createSyntheticFaviconsDB(at: db1, rows: [
            (pageURL: "https://portal.example.com/home", iconID: 1, iconType: 1, width: 16, data: Data([0x01]), updated: 10),
            (pageURL: "https://portal.example.com/home", iconID: 1, iconType: 1, width: 32, data: pngExact, updated: 10),
            (pageURL: "https://ci.example.com/home", iconID: 2, iconType: 1, width: 32, data: pngOrigin, updated: 20),
            // 相似前缀但不是同一 host，不能误匹配到 `https://ci.example.com/`
            (pageURL: "https://ci.example.com.evil.example/x", iconID: 3, iconType: 1, width: 32, data: pngOtherSubdomain, updated: 999),
        ])
        try createSyntheticFaviconsDB(at: db2, rows: [
            (pageURL: "https://figma.example/files", iconID: 10, iconType: 1, width: 32, data: pngProfile2, updated: 30),
        ])

        let result = ChromeFaviconReader.loadFavicons(
            for: [
                "https://portal.example.com/home#inbox",
                "https://ci.example.com/pipeline/1645/detail",
                "https://www.figma.example/file/abc",
                "https://unknown.example.com/page",
                "chrome://settings/",
            ],
            from: [db1, db2]
        )

        #expect(result["https://portal.example.com/home#inbox"]?.data == pngExact)
        #expect(result["https://ci.example.com/pipeline/1645/detail"]?.data == pngOrigin)
        #expect(result["https://www.figma.example/file/abc"]?.data == pngProfile2)
        #expect(result["https://unknown.example.com/page"] == nil)
        #expect(result["chrome://settings/"] == nil)
    }

    @Test func readsUncheckpointedWALDataSafely() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wd-fav-wal-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let dbURL = root.appendingPathComponent("Favicons")
        let pngWAL = Data([0x89, 0x50, 0x4E, 0x47, 0x77])

        // 以 WAL 模式打开并保持打开（模拟正在运行的 Chrome），不 checkpoint，直接验证并发读取能读到最新数据。
        var db: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
        defer { if let db { sqlite3_close(db) } }
        guard let db else { return }
        sqlite3_exec(db, "PRAGMA journal_mode=WAL;", nil, nil, nil)
        try createTablesAndInsert(db: db, rows: [
            (pageURL: "https://board.example.com/tasks", iconID: 1, iconType: 1, width: 32, data: pngWAL, updated: 50),
        ])

        let result = ChromeFaviconReader.loadFavicons(for: ["https://board.example.com/tasks?id=1"], from: [dbURL])
        #expect(result["https://board.example.com/tasks?id=1"]?.data == pngWAL)
    }

    // MARK: HTML 图标解析

    @Test func extractsAndRanksLinkIconsFromHTML() {
        let html = """
        <!doctype html>
        <html>
        <head>
          <link rel="stylesheet" href="/app.css">
          <link rel="mask-icon" href="/safari-pinned.svg" color="#000">
          <link rel="icon" type="image/svg+xml" href="/logo.svg">
          <link rel="apple-touch-icon" sizes="180x180" href="/apple-touch.png">
          <link rel="shortcut icon" href="/static/fav-16.png" sizes="16x16">
          <link href="//cdn.example.com/fav-32.png" rel="icon" sizes="32x32">
        </head>
        </html>
        """
        let base = URL(string: "https://ci.example.com/pipeline/1645")!
        let urls = FaviconHTMLParser.extractIconURLs(fromHTML: html, baseURL: base)
        #expect(urls.map(\.absoluteString) == [
            "https://cdn.example.com/fav-32.png",
            "https://ci.example.com/static/fav-16.png",
            "https://ci.example.com/apple-touch.png",
            "https://ci.example.com/logo.svg",
        ])
    }

    @Test func decodesBase64DataURLIcon() {
        let raw = Data([0x89, 0x50, 0x4E, 0x47])
        let url = URL(string: "data:image/png;base64,\(raw.base64EncodedString())")!
        #expect(FaviconHTMLParser.decodeDataURL(url) == raw)
    }

    @Test func extractsNormalizedOriginURL() {
        #expect(ChromeFaviconReader.originURL(for: "HTTPS://PORTAL.EXAMPLE.COM:443/home")?.absoluteString == "https://portal.example.com")
        #expect(ChromeFaviconReader.originURL(for: "http://127.0.0.1:8080/a")?.absoluteString == "http://127.0.0.1:8080")
        #expect(ChromeFaviconReader.originURL(for: "chrome://settings/") == nil)
    }

    // MARK: 测试辅助

    private typealias SyntheticRow = (pageURL: String, iconID: Int, iconType: Int, width: Int, data: Data, updated: Int64)

    private func createSyntheticFaviconsDB(at url: URL, rows: [SyntheticRow]) throws {
        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        defer { if let db { sqlite3_close(db) } }
        guard let db else { return }
        try createTablesAndInsert(db: db, rows: rows)
    }

    private func createTablesAndInsert(db: OpaquePointer, rows: [SyntheticRow]) throws {
        let ddl = """
        CREATE TABLE favicons (id INTEGER PRIMARY KEY, url LONGVARCHAR NOT NULL, icon_type INTEGER DEFAULT 1);
        CREATE TABLE favicon_bitmaps (id INTEGER PRIMARY KEY, icon_id INTEGER NOT NULL, last_updated INTEGER DEFAULT 0, image_data BLOB, width INTEGER DEFAULT 0, height INTEGER DEFAULT 0);
        CREATE TABLE icon_mapping (id INTEGER PRIMARY KEY, page_url LONGVARCHAR NOT NULL, icon_id INTEGER NOT NULL);
        CREATE INDEX icon_mapping_page_url_idx ON icon_mapping(page_url);
        CREATE INDEX favicon_bitmaps_icon_id_idx ON favicon_bitmaps(icon_id);
        """
        #expect(sqlite3_exec(db, ddl, nil, nil, nil) == SQLITE_OK)

        var insertedIcons = Set<Int>()
        for row in rows {
            if insertedIcons.insert(row.iconID).inserted {
                var s: OpaquePointer?
                sqlite3_prepare_v2(db, "INSERT INTO favicons (id, url, icon_type) VALUES (?, ?, ?)", -1, &s, nil)
                sqlite3_bind_int64(s, 1, Int64(row.iconID))
                sqlite3_bind_text(s, 2, row.pageURL + "/favicon.ico", -1, Self.sqliteTransient)
                sqlite3_bind_int(s, 3, Int32(row.iconType))
                #expect(sqlite3_step(s) == SQLITE_DONE)
                sqlite3_finalize(s)

                var m: OpaquePointer?
                sqlite3_prepare_v2(db, "INSERT INTO icon_mapping (page_url, icon_id) VALUES (?, ?)", -1, &m, nil)
                sqlite3_bind_text(m, 1, row.pageURL, -1, Self.sqliteTransient)
                sqlite3_bind_int64(m, 2, Int64(row.iconID))
                #expect(sqlite3_step(m) == SQLITE_DONE)
                sqlite3_finalize(m)
            }
            var b: OpaquePointer?
            sqlite3_prepare_v2(db, "INSERT INTO favicon_bitmaps (icon_id, last_updated, image_data, width, height) VALUES (?, ?, ?, ?, ?)", -1, &b, nil)
            sqlite3_bind_int64(b, 1, Int64(row.iconID))
            sqlite3_bind_int64(b, 2, row.updated)
            _ = row.data.withUnsafeBytes { ptr in
                sqlite3_bind_blob(b, 3, ptr.baseAddress, Int32(row.data.count), Self.sqliteTransient)
            }
            sqlite3_bind_int(b, 4, Int32(row.width))
            sqlite3_bind_int(b, 5, Int32(row.width))
            #expect(sqlite3_step(b) == SQLITE_DONE)
            sqlite3_finalize(b)
        }
    }
}
