import Foundation

/// 自选股 → MSN 财经个股页链接。
///
/// 链接规律（从 MSN Finance 前端 JS + 搜索接口实测反推）：
/// `https://www.msn.cn/zh-cn/money/stockdetails/{symbol}-{country}-{type}/fi-{secId}?ocid=ansMSNMoney11`
/// - `symbol` / `country` / `type` / `secId` 均来自 MSN 自己的搜索接口：
///   `https://services.bingapis.com/contentservices-finance.csautosuggest/api/v1/Query?query=...&market=zh-cn&count=10`
///   返回 `data.stocks[]` 是「JSON 字符串」，里面的 `RT00S`(symbol)、`RT0EC`(country)、
///   `OS010`(ST/FE/XI/FO)、`SecId`(fi-id)、`RT00E`(交易所号) 拼成 URL。
/// - 例：工商银行 601398 → `601398-cn-stock/fi-ad9b1h`；腾讯 → `700-hk-stock/fi-ah5lh7`。
///
/// `known` 表是已对当前自选股列表逐条 curl/WebFetch 验证过的快照，命中即秒开；
/// 未命中的新自选股走异步联网解析并缓存在内存中，避免每次右键都查接口。
public enum MsnFinanceLink {
    public static let base = "https://www.msn.cn/zh-cn/money/stockdetails"
    public static let autosuggest = "https://services.bingapis.com/contentservices-finance.csautosuggest/api/v1/Query"

    public struct QuoteRef {
        public let symbol: String
        public let country: String
        public let kind: String
        public let id: String

        public init(symbol: String, country: String, kind: String, id: String) {
            self.symbol = symbol; self.country = country; self.kind = kind; self.id = id
        }

        public var url: URL? {
            MsnFinanceLink.url(symbol: symbol, country: country, kind: kind, id: id)
        }
    }

    /// 当前自选股 + 用户样例，全部实测 200 且标题/代码匹配。
    public static let known: [String: QuoteRef] = [
        "hk00700": QuoteRef(symbol: "700",    country: "HK", kind: "stock", id: "ah5lh7"),
        "hk00388": QuoteRef(symbol: "388",    country: "HK", kind: "stock", id: "ah4ovh"),
        "hk01810": QuoteRef(symbol: "1810",   country: "HK", kind: "stock", id: "bgnyp2"),
        "hk03690": QuoteRef(symbol: "3690",   country: "HK", kind: "stock", id: "bgpeqh"),
        "hk09618": QuoteRef(symbol: "9618",   country: "HK", kind: "stock", id: "busxgh"),
        "hk06862": QuoteRef(symbol: "6862",   country: "HK", kind: "stock", id: "bgqe1h"),
        "sh601318": QuoteRef(symbol: "601318", country: "CN", kind: "stock", id: "ad99yc"),
        "sh600489": QuoteRef(symbol: "600489", country: "CN", kind: "stock", id: "ad86im"),
        "sh513050": QuoteRef(symbol: "513050", country: "CN", kind: "etf",   id: "ad79im"),
        "sh000001": QuoteRef(symbol: "000001", country: "CN", kind: "index", id: "adfh77"),
        "sz000001": QuoteRef(symbol: "000001", country: "CN", kind: "stock", id: "adaimw"),
        "sh601398": QuoteRef(symbol: "601398", country: "CN", kind: "stock", id: "ad9b1h"),
        "uspdd":    QuoteRef(symbol: "PDD",    country: "US", kind: "stock", id: "bjojk2"),
    ]

    /// 同步取值：只查已验证表，供 UI 立即打开与 CoreSmoke 离线测试。
    public static func url(for code: String) -> URL? {
        let key = SymbolSearch.normalize(code).lowercased()
        return known[key]?.url
    }

    public static func url(symbol: String, country: String, kind: String, id: String) -> URL? {
        let path = "\(symbol.lowercased())-\(country.lowercased())-\(kind.lowercased())/fi-\(id)"
        return URL(string: "\(base)/\(path)?ocid=ansMSNMoney11")
    }

    // MARK: - 异步解析（新自选股 / 热力图兜底）

    private static var cache: [String: URL] = [:]
    private static let lock = NSLock()

    /// 已解析链接的磁盘缓存。MSN autosuggest 偶发 429/503（热力图批量点击时尤其明显），
    /// 一旦成功解析就持久化，重启后点击同一只股票不再依赖网络，也不会误跳腾讯自选股。
    private static let cacheFile: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("QuoteTerminal", isDirectory: true)
                   .appendingPathComponent("msn_links.json", isDirectory: false)
    }()

    private static var diskCache: [String: String] = {
        guard let data = try? Data(contentsOf: cacheFile),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String]
        else { return [:] }
        return obj
    }()

    private static func persistDiskCache(_ entries: [String: String]) {
        let dir = cacheFile.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir,
                                                 withIntermediateDirectories: true)
        guard let data = try? JSONSerialization.data(withJSONObject: entries) else { return }
        try? data.write(to: cacheFile, options: .atomic)
    }

    public static func resolve(code: String) async -> URL? {
        let key = SymbolSearch.normalize(code).lowercased()
        if let hit = known[key]?.url { return hit }
        if let hit = lock.withLock({ cache[key] }) { return hit }
        if let raw = lock.withLock({ diskCache[key] }), let hit = URL(string: raw) {
            lock.withLock { cache[key] = hit }
            return hit
        }

        guard let d = descriptor(for: key),
              var comps = URLComponents(string: autosuggest) else { return nil }
        comps.queryItems = [
            URLQueryItem(name: "query", value: d.query),
            URLQueryItem(name: "market", value: "zh-cn"),
            URLQueryItem(name: "count", value: "10"),
        ]
        guard let url = comps.url else { return nil }

        // 限流/抖动是常态：最多 3 次，退避 0.25s / 0.7s。全失败才交给上层走 MSN 域内兜底页。
        for attempt in 0..<3 {
            if attempt > 0 {
                let delay: UInt64 = attempt == 1 ? 250_000_000 : 700_000_000
                try? await Task.sleep(nanoseconds: delay)
            }
            do {
                var req = URLRequest(url: url)
                req.timeoutInterval = 8
                req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36",
                             forHTTPHeaderField: "User-Agent")
                req.setValue("application/json, text/plain, */*",
                             forHTTPHeaderField: "Accept")
                let (data, response) = try await URLSession.shared.data(for: req)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { continue }
                guard let parsed = parse(data, code: key) else { continue }
                let entries = lock.withLock { () -> [String: String] in
                    cache[key] = parsed
                    diskCache[key] = parsed.absoluteString
                    return diskCache
                }
                persistDiskCache(entries)
                return parsed
            } catch {
                continue
            }
        }
        return nil
    }

    /// MSN 域内兜底页：autosuggest 彻底失败（含北交所等无覆盖标的）时仍留在 MSN，
    /// 绝不再降级到腾讯自选股。查询串走 MSN 财经自身搜索，用户可继续点进个股页。
    public static func fallbackURL(code: String) -> URL? {
        let key = SymbolSearch.normalize(code).lowercased()
        let query = descriptor(for: key)?.query ?? key
        guard !query.isEmpty, var comps = URLComponents(string: "https://www.msn.cn/zh-cn/money")
        else { return nil }
        comps.queryItems = [URLQueryItem(name: "q", value: query)]
        return comps.url
    }

    private struct Descriptor {
        let query: String
        let country: String
        let exchange: String?   // RT00E: 134=HK, 136=SHA, 137=SZE
        let kind: String?       // 已知类型时优先（如 sh000001 是指数不是股票）
    }

    private static func descriptor(for code: String) -> Descriptor? {
        if code.hasPrefix("hk") {
            var s = String(code.dropFirst(2))
            // MSN 港股 symbol 不带前导零（hk00700 → "700"）。旧条件 s.count > 4
            // 只去掉一个零，把 00700 截成 0700 导致 autosuggest 匹配不到；
            // 改为去掉全部前导零（至少留 1 位）。
            while s.count > 1, s.hasPrefix("0") { s.removeFirst() }
            return Descriptor(query: s, country: "HK", exchange: "134", kind: nil)
        }
        if code.hasPrefix("us") {
            return Descriptor(query: String(code.dropFirst(2)).uppercased(),
                              country: "US", exchange: nil, kind: "stock")
        }
        if code.hasPrefix("sh") || code.hasPrefix("sz") {
            let digits = String(code.dropFirst(2))
            guard !digits.isEmpty else { return nil }
            return Descriptor(query: digits, country: "CN",
                              exchange: code.hasPrefix("sh") ? "136" : "137", kind: nil)
        }
        return nil
    }

    /// 把 autosuggest 响应解析成个股 URL。公开以便 CoreSmoke 用离线样本回归。
    public static func parse(_ data: Data, code: String) -> URL? {
        let key = SymbolSearch.normalize(code).lowercased()
        guard let d = descriptor(for: key),
              let outer = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = outer["data"] as? [String: Any],
              let stocks = payload["stocks"] as? [String] else { return nil }

        for raw in stocks {
            guard let inner = raw.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: inner)) as? [String: Any],
                  let symbol = obj["RT00S"] as? String, !symbol.isEmpty,
                  let country = obj["RT0EC"] as? String,
                  let id = obj["SecId"] as? String,
                  let os010 = obj["OS010"] as? String else { continue }
            let exchange = obj["RT00E"] as? String ?? ""
            guard country == d.country,
                  symbol.lowercased() == d.query.lowercased(),
                  d.exchange == nil || exchange == d.exchange else { continue }
            let kind = d.kind ?? kind(for: os010)
            if let url = url(symbol: symbol, country: country, kind: kind, id: id) { return url }
        }
        return nil
    }

    private static func kind(for os010: String) -> String {
        switch os010 {
        case "ST": return "stock"
        case "FE": return "etf"
        case "XI": return "index"
        case "FO": return "fund"
        case "CR": return "crypto"
        case "CUR": return "currency"
        case "COM": return "commodity"
        default: return "stock"
        }
    }
}
