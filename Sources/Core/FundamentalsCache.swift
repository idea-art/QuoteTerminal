import Foundation
import SQLite3

/// v2.75 基本面缓存：Swift 独立 SQLite 库（不碰 Python 刷新进程写的 quotes.sqlite3）。
///
/// - 新增自选股时首次全量抓取；打开窗口时若缓存过期（默认 24h）才增量刷新。
/// - 每次抓取按 code UPSERT 单条，其他标的缓存完全不受影响。
/// - 网络失败保留旧缓存并回传，不显示空白。
public final class FundamentalsCache {
    public static let shared = FundamentalsCache()

    public static let defaultTTLDays = 1.0
    private let dbPath: URL?
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    public init(dbPath: URL? = nil, bundleURL: URL? = nil) {
        // ★ 显式传 Bundle.main.bundleURL：部署版缓存必须落在 App bundle 内，
        //   否则 ProjectPaths 会优先命中工作区路径，导致 /Applications 版本把数据写到开发目录。
        let bURL = bundleURL ?? Bundle.main.bundleURL
        let root = ProjectPaths.root(bundleURL: bURL) ?? ProjectPaths.fallbackRoot(bundleURL: bURL)
        self.dbPath = dbPath ?? root.appendingPathComponent("bridge/fundamentals.sqlite3")
        createTableIfNeeded()
    }

    // MARK: - 公开接口

    /// 读缓存。未缓存或过期返回 nil（可先展示旧值再后台刷新）。
    public func cached(for code: String) -> FundamentalsData.Snapshot? {
        guard let con = open(), let stmt = prepare(con, code) else { return nil }
        defer { sqlite3_finalize(stmt); sqlite3_close(con) }
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let p = sqlite3_column_text(stmt, 0),
              let data = String(cString: p).data(using: .utf8) else { return nil }
        return try? decoder.decode(FundamentalsData.Snapshot.self, from: data)
    }

    public func isStale(_ code: String, ttlDays: Double = defaultTTLDays) -> Bool {
        guard let con = open() else { return true }
        defer { sqlite3_close(con) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(con, "SELECT fetched_at FROM fundamentals WHERE code=?", -1, &stmt, nil) == SQLITE_OK else {
            return true
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, code, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return true }
        let t = sqlite3_column_double(stmt, 0)
        return Date().timeIntervalSince1970 - t > ttlDays * 86400
    }

    /// 首次添加或过期时抓取并 UPSERT。force=true 忽略 TTL。
    /// 原上市地无 statistics 页时（AH 两地上市常见），按同名反查另一上市地镜像，
    /// 仍以原 code 保存缓存，并在 Snapshot.primary 记录实际主上市地代码。
    @discardableResult
    public func refresh(code: String, name: String? = nil, force: Bool = false) async -> FundamentalsData.Snapshot? {
        if !force, let hit = cached(for: code), !isStale(code) { return hit }
        let chinese: String
        if let given = name { chinese = given }
        else { chinese = await AHMirror.chineseName(for: code) }
        let label = chinese.isEmpty ? code.uppercased() : chinese
        let knownMirror = StockAnalysisLink.knownAHMirrors[code.lowercased()]
        if let snap = await fetchStatistics(code: code, label: label, primary: knownMirror) {
            save(snap)
            return snap
        }
        for alt in await AHMirror.mirrorCandidates(for: code) where alt != knownMirror {
            if let snap = await fetchStatistics(code: alt, label: label,
                                                primary: alt, saveAs: code) {
                save(snap)
                return snap
            }
        }
        return nil
    }

    private func fetchStatistics(code: String, label: String,
                                 primary: String?, saveAs: String? = nil) async -> FundamentalsData.Snapshot? {
        guard let url = StockAnalysisLink.statisticsURL(for: code) else { return nil }
        var req = URLRequest(url: url)
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        req.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        req.timeoutInterval = 25
        guard let (data, response) = try? await URLSession.shared.data(for: req),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let html = String(data: data, encoding: .utf8) else { return nil }
        let target = saveAs ?? code
        return FundamentalsData.parse(html: html, code: target, name: label,
                                      currency: currency(for: target), primary: primary)
    }

    /// 全局增量刷新：只处理已缓存且过期的标的（新增标的由 addWatch 触发）。
    @discardableResult
    public func refreshStale(codes: [String]) async -> Int {
        var n = 0
        for code in codes where isStale(code) {
            if await refresh(code: code) != nil { n += 1 }
        }
        return n
    }

    public func currency(for code: String) -> String {
        let s = code.lowercased()
        if s.hasPrefix("hk") { return "HKD" }
        if s.hasPrefix("us") { return "USD" }
        if s.hasPrefix("sh") || s.hasPrefix("sz") { return "CNY" }
        return ""
    }

    // MARK: - SQLite

    private func save(_ snap: FundamentalsData.Snapshot) {
        guard let con = open() else { return }
        defer { sqlite3_close(con) }
        var stmt: OpaquePointer?
        let sql = """
        INSERT INTO fundamentals(code,name,payload,fetched_at,source)
        VALUES(?,?,?,?,?)
        ON CONFLICT(code) DO UPDATE SET
          name=excluded.name, payload=excluded.payload,
          fetched_at=excluded.fetched_at, source=excluded.source
        """
        guard sqlite3_prepare_v2(con, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        guard let data = try? encoder.encode(snap),
              let json = String(data: data, encoding: .utf8) else { return }
        sqlite3_bind_text(stmt, 1, snap.code, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, snap.name, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, json, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 4, snap.fetchedAt.timeIntervalSince1970)
        sqlite3_bind_text(stmt, 5, snap.source, -1, SQLITE_TRANSIENT)
        _ = sqlite3_step(stmt)
    }

    private func createTableIfNeeded() {
        guard let dbPath else { return }
        var con: OpaquePointer?
        guard sqlite3_open_v2(dbPath.path, &con,
                              SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else { return }
        defer { sqlite3_close(con) }
        let sql = """
        CREATE TABLE IF NOT EXISTS fundamentals(
          code TEXT PRIMARY KEY, name TEXT NOT NULL, payload TEXT NOT NULL,
          fetched_at REAL NOT NULL, source TEXT NOT NULL)
        """
        var err: UnsafeMutablePointer<Int8>?
        sqlite3_exec(con, sql, nil, nil, &err)
        if let err { sqlite3_free(err) }
    }

    private func open() -> OpaquePointer? {
        guard let dbPath else { return nil }
        var con: OpaquePointer?
        guard sqlite3_open_v2(dbPath.path, &con, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { return nil }
        sqlite3_busy_timeout(con, 3000)
        return con
    }

    private func prepare(_ con: OpaquePointer, _ code: String) -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(con, "SELECT payload FROM fundamentals WHERE code=?", -1, &stmt, nil) == SQLITE_OK else { return nil }
        sqlite3_bind_text(stmt, 1, code, -1, SQLITE_TRANSIENT)
        return stmt
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
