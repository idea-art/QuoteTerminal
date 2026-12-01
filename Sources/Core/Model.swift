import Foundation

// MARK: - Offline seed models

public struct Seed: Codable {
    public let source: String
    public let captured_at: String
    public let note: String
    public let watchlist: [WatchItem]
    public let quotes: [String: Quote]
    public let klines: [String: [Bar]]
}

public struct WatchItem: Codable, Equatable, Identifiable, Hashable {
    public var id: String { code }
    public let code: String
    public let name: String
    public let market: String
    public init(code: String, name: String, market: String) {
        self.code = code; self.name = name; self.market = market
    }
}

/// Quote works for both offline seed (fewer fields) and live bridge (extra fields optional).
public struct Quote: Codable {
    public let name: String
    public let price: Double
    public let prev_close: Double
    public let open: Double
    public let high: Double
    public let low: Double
    public let change_percent: Double
    public let turnover_rate: Double
    public let pe_ratio: Double
    public let pb_ratio: Double
    public let market_cap: Double
    public var change: Double?
    public var volume: Double?
    public var amount: Double?
    public var time: String?
}

public struct Bar: Codable, Equatable {
    public let date: String
    public let open: Double
    public let close: Double
    public let high: Double
    public let low: Double
    public let volume: Int
    /// 当日成交额（元）。可选以兼容旧 bridge.json；由东财补充数据按日对齐注入。
    public let amount: Double?

    public init(date: String, open: Double, close: Double, high: Double, low: Double,
                volume: Int, amount: Double? = nil) {
        self.date = date; self.open = open; self.close = close
        self.high = high; self.low = low; self.volume = volume; self.amount = amount
    }
    enum CodingKeys: String, CodingKey {
        case date, open, close, high, low, volume, amount
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        date = try c.decode(String.self, forKey: .date)
        open = try c.decode(Double.self, forKey: .open)
        close = try c.decode(Double.self, forKey: .close)
        high = try c.decode(Double.self, forKey: .high)
        low = try c.decode(Double.self, forKey: .low)
        volume = try c.decode(Int.self, forKey: .volume)
        amount = try c.decodeIfPresent(Double.self, forKey: .amount)
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(date, forKey: .date)
        try c.encode(open, forKey: .open)
        try c.encode(close, forKey: .close)
        try c.encode(high, forKey: .high)
        try c.encode(low, forKey: .low)
        try c.encode(volume, forKey: .volume)
        if let amount { try c.encode(amount, forKey: .amount) }
    }
}

/// 单个交易日的港股通（南向）持仓快照。
public struct HoldingPoint: Codable, Equatable {
    public let date: String
    public let ratio: Double    // 占流通股 %
    public let shares: Double   // 持股量（股）
    public let cap: Double      // 持仓市值（元）
    public init(date: String, ratio: Double, shares: Double, cap: Double) {
        self.date = date; self.ratio = ratio; self.shares = shares; self.cap = cap
    }
}

// MARK: - Live bridge models

public struct MinutePoint: Codable {
    public let t: String
    public let p: Double
    public let cv: Double   // cumulative volume
    public let ca: Double   // cumulative amount
}

/// 个股相关新闻（腾讯证券 gu.qq.com 同源接口）。
public struct NewsItem: Codable, Equatable, Identifiable {
    public var id: String { nid.isEmpty ? url : nid }
    public let nid: String
    public let title: String
    public let time: String
    public let src: String
    public let url: String
    public init(nid: String = "", title: String, time: String, src: String, url: String) {
        self.nid = nid; self.title = title; self.time = time; self.src = src; self.url = url
    }
    enum CodingKeys: String, CodingKey {
        case nid = "id", title, time, src, url
    }
}

public struct Bridge: Codable {
    public let schema: Int
    public var source: String
    public var captured_at: String
    public var market_status: String
    public let watchlist: [WatchItem]
    public var quotes: [String: Quote]
    public var minutes: [String: [MinutePoint]]
    /// v2.50：改为 var，SQLite 可用时 reload 后清空以释放 6MB 全量 K线内存（按需从 DB 读）。
    public var klines: [String: [Bar]]
    public var news: [String: [NewsItem]]
    /// 港股通（南向）个股持仓历史；key=code，仅港股通标的存在。可选兼容旧 bridge.json。
    public let holdings: [String: [HoldingPoint]]

    enum CodingKeys: String, CodingKey {
        case schema, source, captured_at, market_status, watchlist, quotes, minutes, klines, news, holdings
    }
    /// 是否跳过 K 线解析（默认跳过）。由环境变量 `QT_FULL_KLINES=1` 反转，仅用于 A/B 诊断。
    /// 静态缓存：避免每次解码都去读进程环境。
    private static let skipKlines: Bool =
        ProcessInfo.processInfo.environment["QT_FULL_KLINES"] != "1"
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schema = try c.decode(Int.self, forKey: .schema)
        source = try c.decode(String.self, forKey: .source)
        captured_at = try c.decode(String.self, forKey: .captured_at)
        market_status = try c.decode(String.self, forKey: .market_status)
        watchlist = try c.decode([WatchItem].self, forKey: .watchlist)
        quotes = try c.decode([String: Quote].self, forKey: .quotes)
        minutes = try c.decode([String: [MinutePoint]].self, forKey: .minutes)
        // v2.56：klines 故意「不在此解析」—— 它占 bridge.json 体积 90%+（约 10 万根），
        // 解析瞬间的内存峰值可达 300MB+。K 线已有 SQLite 权威副本（与 bridge 同源双写），
        // 按需从 DB 读取即可；确需全量时用 `BridgeWithKlines`（SQLite 不可用时的降级路径）。
        //
        // 诊断开关 QT_FULL_KLINES=1：强制在解码期解析 K 线，用于与轻量路径做 A/B 对照。
        if Self.skipKlines {
            klines = [:]
        } else {
            klines = (try? c.decode([String: [Bar]].self, forKey: .klines)) ?? [:]
        }
        // 兼容尚未注入新闻的旧 bridge.json
        news = try c.decodeIfPresent([String: [NewsItem]].self, forKey: .news) ?? [:]
        holdings = try c.decodeIfPresent([String: [HoldingPoint]].self, forKey: .holdings) ?? [:]
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schema, forKey: .schema)
        try c.encode(source, forKey: .source)
        try c.encode(captured_at, forKey: .captured_at)
        try c.encode(market_status, forKey: .market_status)
        try c.encode(watchlist, forKey: .watchlist)
        try c.encode(quotes, forKey: .quotes)
        try c.encode(minutes, forKey: .minutes)
        try c.encode(klines, forKey: .klines)
        try c.encode(news, forKey: .news)
        try c.encode(holdings, forKey: .holdings)
    }
}

/// 全量桥接（包含 K 线）。
///
/// v2.56：`Bridge` 默认跳过 K 线解析以压住内存峰值；本类型用于
/// ① SQLite 不可用时的降级路径；② 需要校验 K 线内容的离线测试。
public struct BridgeWithKlines: Decodable {
    public let bridge: Bridge

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Bridge.CodingKeys.self)
        var b = try Bridge(from: decoder)
        b.klines = try c.decode([String: [Bar]].self, forKey: .klines)
        self.bridge = b
    }
}

/// 高频轻量补丁：只含每 15s 变化的动态数据（quotes/minutes/news + 元数据）。
/// 由 bridge/live.json 承载，App 增量 patch 进现有 Bridge，不触碰 klines、不清 K线缓存。
public struct LivePatch: Codable {
    public let captured_at: String
    public let source: String
    public let market_status: String
    public let quotes: [String: Quote]
    public let minutes: [String: [MinutePoint]]
    public let news: [String: [NewsItem]]
    /// v2.65 盘中 K线尾根同步：仅当 SQLite 的当日 bar 实际变化时出现。
    /// App 仅清 klineCodes 相关的派生缓存，不触发全量 decode。
    public let klineRevision: Int?
    public let klineCodes: [String]?

    private enum CodingKeys: String, CodingKey {
        case captured_at, source, market_status, quotes, minutes, news
        case klineRevision = "kline_revision"
        case klineCodes = "kline_codes"
    }
}

public enum DataError: Error, CustomStringConvertible {
    case seedNotFound
    case bridgeNotFound(String)
    case decodeFailed(String)

    public var description: String {
        switch self {
        case .seedNotFound: return "seed.json not found in bundle"
        case .bridgeNotFound(let p): return "bridge.json not found at \(p)"
        case .decodeFailed(let m): return "decode failed: \(m)"
        }
    }
}
