import Foundation
import SQLite3

/// v2.50 SQLite 数据源（系统 libsqlite3，零第三方依赖）。
///
/// 设计：
/// - Python 刷新进程双写 bridge.json 与 quotes.sqlite3；本类按需从 DB 读清单/K线/快照，
///   避免每次 reload 全量 decode 6MB bridge.json（内存峰值 452MB 的元凶）。
/// - DB 不可用时（缺失/版本不符/损坏）返回 nil，调用方无缝回退到 JSON 路径。
/// - K线按 code 查询，只 decode 当前标的（~200 根），不是全部 34 标的 × 2000 根。
/// - 线程安全：每次查询独立 connection（SQLite WAL 支持并发读），不共享句柄。
public final class SQLiteStore {
    public static let shared = SQLiteStore()

    private let dbPath: URL?
    private let schemaVersion: Int

    public init(dbPath: URL? = nil, bundleURL: URL? = nil) {
        let root = ProjectPaths.root(bundleURL: bundleURL) ?? ProjectPaths.fallbackRoot(bundleURL: bundleURL)
        self.dbPath = dbPath ?? root.appendingPathComponent("bridge/quotes.sqlite3")
        // schema 版本优先从 bridge/sqlite_schema.json 读（与 DB 同目录，部署后必定存在），
        // 其次尝试 Bundle.module（开发态），最后兜底 1。与 Python 端同源。
        var v = 1
        let candidates = [
            root.appendingPathComponent("bridge/sqlite_schema.json"),
            Bundle.module.url(forResource: "sqlite_schema", withExtension: "json")
        ].compactMap { $0 }
        for url in candidates {
            if let data = try? Data(contentsOf: url),
               let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let sv = obj["schema_version"] as? Int {
                v = sv
                break
            }
        }
        self.schemaVersion = v
    }

    // MARK: - 可用性

    /// DB 是否存在且 schema 版本匹配。quotes 表有数据即视为已迁移完成。
    public var isAvailable: Bool {
        guard let dbPath, FileManager.default.fileExists(atPath: dbPath.path),
              let con = open() else { return false }
        defer { sqlite3_close(con) }
        guard let ver = meta("schema_version", con: con), Int(ver) == schemaVersion else { return false }
        let n = count("quotes", con: con)
        return n > 0
    }

    // MARK: - 清单

    /// 从 DB 读完整清单（含大宗），替代 bridge.json 基线 + plist 合并。
    /// 返回 nil 表示不可用，调用方回退旧逻辑。
    public func watchlist() -> [WatchItem]? {
        guard let con = open() else { return nil }
        defer { sqlite3_close(con) }
        guard isReady(con) else { return nil }
        var stmt: OpaquePointer?
        let sql = "SELECT code,name,market FROM watchlist ORDER BY sort_order"
        guard sqlite3_prepare_v2(con, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        var out: [WatchItem] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let c = colStr(stmt, 0) else { continue }
            let n = colStr(stmt, 1) ?? c.uppercased()
            let m = colStr(stmt, 2) ?? "?"
            out.append(WatchItem(code: c, name: n, market: m))
        }
        return out.isEmpty ? nil : out
    }

    // MARK: - K线（核心：按需加载）

    /// 只查单个标的的 K线。返回 nil 表示 DB 无此标的/不可用，调用方回退 bridge。
    public func klines(for code: String) -> [Bar]? {
        guard let con = open() else { return nil }
        defer { sqlite3_close(con) }
        guard isReady(con) else { return nil }
        var stmt: OpaquePointer?
        let sql = "SELECT bars FROM klines WHERE code=?"
        guard sqlite3_prepare_v2(con, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, code, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let json = colStr(stmt, 0),
              let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([Bar].self, from: data)
    }

    /// DB 中所有有 K线的 code（用于预热缓存时枚举，不 decode 内容）。
    public func klineCodes() -> [String] {
        guard let con = open() else { return [] }
        defer { sqlite3_close(con) }
        guard isReady(con) else { return [] }
        var stmt: OpaquePointer?
        let sql = "SELECT code FROM klines ORDER BY code"
        guard sqlite3_prepare_v2(con, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var out: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = colStr(stmt, 0) { out.append(c) }
        }
        return out
    }

    // MARK: - 快照（可选，当前 live.json 已很轻量，保留接口备用）

    public func quotePayload(for code: String) -> Data? {
        guard let con = open() else { return nil }
        defer { sqlite3_close(con) }
        guard isReady(con) else { return nil }
        var stmt: OpaquePointer?
        let sql = "SELECT payload FROM quotes WHERE code=?"
        guard sqlite3_prepare_v2(con, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, code, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW, let s = colStr(stmt, 0) else { return nil }
        return s.data(using: .utf8)
    }

    // MARK: - meta / 元数据

    public func capturedAt() -> String? {
        guard let con = open() else { return nil }
        defer { sqlite3_close(con) }
        return meta("captured_at", con: con)
    }

    public func marketStatus() -> String? {
        guard let con = open() else { return nil }
        defer { sqlite3_close(con) }
        return meta("market_status", con: con)
    }

    public func stats() -> [String: Int] {
        guard let con = open() else { return [:] }
        defer { sqlite3_close(con) }
        var out: [String: Int] = [:]
        for t in ["meta", "watchlist", "klines", "quotes", "minutes", "news", "holdings"] {
            out[t] = count(t, con: con)
        }
        return out
    }

    // MARK: - 底层工具

    private func open() -> OpaquePointer? {
        guard let dbPath, FileManager.default.fileExists(atPath: dbPath.path) else { return nil }
        var con: OpaquePointer?
        // WAL 模式必须 READWRITE 打开：纯 READONLY 无法创建/挂载 -shm 共享内存文件，
        // 会导致 prepare 返回 SQLITE_MISUSE(14)。READWRITE 不会主动写业务数据，
        // 只是让 SQLite 能维护 WAL 索引（写端是刷新进程，App 侧仅查询）。
        let rc = sqlite3_open_v2(dbPath.path, &con, SQLITE_OPEN_READWRITE, nil)
        if rc != SQLITE_OK {
            if let con { sqlite3_close(con) }
            return nil
        }
        sqlite3_busy_timeout(con, 3000)
        return con
    }

    private func isReady(_ con: OpaquePointer) -> Bool {
        guard let ver = meta("schema_version", con: con), Int(ver) == schemaVersion else { return false }
        return true
    }

    private func meta(_ key: String, con: OpaquePointer) -> String? {
        var stmt: OpaquePointer?
        let sql = "SELECT value FROM meta WHERE key=?"
        guard sqlite3_prepare_v2(con, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, key, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return colStr(stmt, 0)
    }

    private func count(_ table: String, con: OpaquePointer) -> Int {
        var stmt: OpaquePointer?
        let sql = "SELECT COUNT(*) FROM \(table)"
        guard sqlite3_prepare_v2(con, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : 0
    }

    private func colStr(_ stmt: OpaquePointer?, _ i: Int32) -> String? {
        guard let p = sqlite3_column_text(stmt, i) else { return nil }
        return String(cString: p)
    }
}

// SQLite C API 的 SQLITE_TRANSIENT 在 Swift 里需桥接为析构闭包。
private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
