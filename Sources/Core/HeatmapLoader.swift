import Foundation

// MARK: - 热力图数据快照（可缓存到磁盘）

public struct HeatmapSnapshot: Codable {
    public let market: String
    public let stocks: [HeatmapStock]
    public let updatedAt: TimeInterval
    public let reportedTotal: Int
    /// 实际取数成功的数据源（rawValue）。旧缓存无此字段 → nil，向后兼容。
    public let source: String?
    public init(market: String, stocks: [HeatmapStock],
                updatedAt: TimeInterval, reportedTotal: Int, source: String? = nil) {
        self.market = market; self.stocks = stocks
        self.updatedAt = updatedAt; self.reportedTotal = reportedTotal
        self.source = source
    }
}

/// 热力图加载器（新浪为主数据源，东财 clist 为备源）。
///
/// 稳定性设计（实测得出，见 README v2.36）：
/// 1) 东财 clist 实测失效（接口级封禁）；改用新浪三市场公开接口，实测稳定（0.5s/页）。
/// 2) 服务端仍强制分页（A股100 / 港股60 / 美股60），故按页拉取。
/// 3) 并发从 8 降到 4（用户要求"适度调低"，进一步降低被限流概率），
///    并对「失败 / 空数据」页做最多 3 轮串行重试补齐。
/// 4) 双数据源互备：新浪失败自动尝试东财；都失败则 stale-while-revalidate 用磁盘缓存兜底。
public final class HeatmapLoader {
    public static let shared = HeatmapLoader()

    /// 数据源策略：TradingView（真实行业）→ 新浪（实测稳定）→ 东财（历史备源）。
    public enum Source: String, CaseIterable {
        case tradingview, sina, eastmoney

        public var label: String {
            switch self {
            case .tradingview: return "TradingView"
            case .sina: return "新浪财经"
            case .eastmoney: return "东方财富"
            }
        }

        /// 工具栏循环顺序：TV → 新浪 → 东财 → TV
        public func next() -> Source {
            let all = Source.allCases
            let idx = all.firstIndex(of: self) ?? 0
            return all[(idx + 1) % all.count]
        }

        /// 从该源开始的降级顺序（指定源优先，失败依次降级其余源）。
        public var fallbackOrder: [Source] {
            [self] + Source.allCases.filter { $0 != self }
        }
    }

    /// 默认数据源（保持 v2.37 行为：TradingView 优先）。
    public static let defaultSource: Source = .tradingview

    /// 热力图合理显示数量：过多色块（1500）阅读意义不大。
    /// 参考 TradingView SPX500 约 500 只：A股 600 / 港股 400 / 美股 500。
    public static func displayTop(_ market: HeatmapMarket) -> Int {
        switch market {
        case .a:  return 600
        case .hk: return 400
        case .us: return 500
        }
    }

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 25
        cfg.httpMaximumConnectionsPerHost = 4
        cfg.urlCache = nil                       // 自己做磁盘缓存，避免双重缓存导致陈旧
        cfg.httpAdditionalHeaders = [
            "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36",
            "Accept": "application/json, text/plain, */*",
        ]
        return URLSession(configuration: cfg)
    }()

    /// 页级并发上限（用户要求调低）。
    public static let maxConcurrency = 4

    private let cacheDir: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let d = base.appendingPathComponent("QuoteTerminal", isDirectory: true)
            .appendingPathComponent("heatmap", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    private let queue = DispatchQueue(label: "quote.heatmap.loader", qos: .userInitiated)

    // MARK: - 缓存（同步，供首屏秒开）

    /// 缓存文件名按数据源区分，避免切换源后秒开显示另一源的旧数据。
    /// source=nil 时读旧版单文件缓存（heatmap_{market}.json），向后兼容历史缓存与 CoreSmoke。
    public func cacheURL(_ market: HeatmapMarket, source: Source? = nil) -> URL {
        let name = source.map { "heatmap_\(market.rawValue)_\($0.rawValue).json" }
            ?? "heatmap_\(market.rawValue).json"
        return cacheDir.appendingPathComponent(name)
    }

    /// 读磁盘缓存；不存在或损坏返回 nil。优先读指定源缓存，缺失时回退旧版单文件缓存。
    public func cached(_ market: HeatmapMarket, source: Source? = nil) -> HeatmapSnapshot? {
        let urls: [URL]
        if let s = source {
            urls = [cacheURL(market, source: s), cacheURL(market)]  // 源专属 → 旧版兜底
        } else {
            urls = [cacheURL(market)]
        }
        for url in urls {
            guard let data = try? Data(contentsOf: url),
                  let snap = try? JSONDecoder().decode(HeatmapSnapshot.self, from: data),
                  !snap.stocks.isEmpty else { continue }
            return snap
        }
        return nil
    }

    /// 缓存年龄（秒）；无缓存返回 .infinity。
    public func cacheAge(_ market: HeatmapMarket, source: Source? = nil) -> TimeInterval {
        guard let s = cached(market, source: source) else { return .infinity }
        return Date().timeIntervalSince1970 - s.updatedAt
    }

    private func writeCache(_ snap: HeatmapSnapshot, source: Source) {
        guard let data = try? JSONEncoder().encode(snap) else { return }
        let market = HeatmapMarket(rawValue: snap.market) ?? .a
        try? data.write(to: cacheURL(market, source: source), options: .atomic)
    }

    // MARK: - URL 构造（纯函数，供 CoreSmoke 断言）

    /// 新浪数据源分页 URL（主源）。三个市场接口/参数各异。
    public static func sinaURL(_ market: HeatmapMarket, page: Int) -> URL? {
        let size = market.sinaPageSize
        var c: URLComponents
        switch market {
        case .a:
            c = URLComponents(string: "https://vip.stock.finance.sina.com.cn/quotes_service/api/json_v2.php/Market_Center.getHQNodeData")!
            c.queryItems = [
                URLQueryItem(name: "page", value: String(page)),
                URLQueryItem(name: "num", value: String(size)),
                URLQueryItem(name: "sort", value: "mktcap"),
                URLQueryItem(name: "asc", value: "0"),
                URLQueryItem(name: "node", value: "hs_a"),
            ]
        case .hk:
            c = URLComponents(string: "https://vip.stock.finance.sina.com.cn/quotes_service/api/json_v2.php/Market_Center.getHKStockData")!
            c.queryItems = [
                URLQueryItem(name: "page", value: String(page)),
                URLQueryItem(name: "num", value: String(size)),
                URLQueryItem(name: "sort", value: "amount"),
                URLQueryItem(name: "asc", value: "0"),
                URLQueryItem(name: "node", value: "qbgg_hk"),
                URLQueryItem(name: "_s_r_a", value: "init"),
            ]
        case .us:
            c = URLComponents(string: "https://stock.finance.sina.com.cn/usstock/api/jsonp.php/var%20_USCategory=/US_CategoryService.getList")!
            c.queryItems = [
                URLQueryItem(name: "page", value: String(page)),
                URLQueryItem(name: "num", value: String(size)),
                URLQueryItem(name: "sort", value: "mktcap"),
                URLQueryItem(name: "asc", value: "0"),
                URLQueryItem(name: "CategoryType", value: "0"),
            ]
        }
        return c.url
    }

    /// TradingView scanner 市场段（实测有效：china / hongkong / america）。
    public static func tradingViewMarket(_ market: HeatmapMarket) -> String {
        switch market {
        case .a: return "china"
        case .hk: return "hongkong"
        case .us: return "america"
        }
    }

    /// TradingView scanner 请求（POST，JSON body）。纯函数，供 CoreSmoke 断言。
    /// columns 顺序必须与 TradingViewParser.columns 完全一致。
    public static func tradingViewRequest(_ market: HeatmapMarket, top: Int) -> URLRequest? {
        guard let url = URL(string: "https://scanner.tradingview.com/\(tradingViewMarket(market))/scan") else {
            return nil
        }
        let body: [String: Any] = [
            "filter": [],
            "options": ["lang": "zh_CN"],
            "columns": TradingViewParser.columns,
            "sort": ["sortBy": "market_cap_basic", "sortOrder": "desc"],
            "range": [0, max(1, top)],
        ]
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        req.timeoutInterval = 12
        return req
    }

    /// 东财 clist 接口 URL（备源）。fid=f20 按总市值降序，po=1 降序，pz=100（服务端上限）。
    public static func pageURL(_ market: HeatmapMarket, page: Int, pageSize: Int = 100) -> URL? {
        var c = URLComponents(string: "https://push2.eastmoney.com/api/qt/clist/get")!
        c.queryItems = [
            URLQueryItem(name: "pn", value: String(page)),
            URLQueryItem(name: "pz", value: String(min(pageSize, 100))),
            URLQueryItem(name: "po", value: "1"),
            URLQueryItem(name: "np", value: "1"),
            URLQueryItem(name: "fltt", value: "2"),
            URLQueryItem(name: "invt", value: "2"),
            URLQueryItem(name: "fid", value: "f20"),
            URLQueryItem(name: "fs", value: market.fs),
            URLQueryItem(name: "fields", value: "f12,f14,f3,f20,f100"),
        ]
        return c.url
    }

    private static func delayURL(_ market: HeatmapMarket, page: Int) -> URL? {
        guard let u = pageURL(market, page: page),
              var c = URLComponents(url: u, resolvingAgainstBaseURL: false) else { return nil }
        c.host = "push2delay.eastmoney.com"
        return c.url
    }

    // MARK: - 单页请求（同步等待，运行在 queue 并发组内）

    /// 返回 (stocks, reportedTotal)。失败返回 nil。
    /// source=.sina 走新浪；source=.eastmoney 走东财（含 push2delay 双端点）。
    private func fetchPage(_ market: HeatmapMarket, page: Int,
                           source: Source, useDelay: Bool) -> ([HeatmapStock], Int)? {
        // TradingView 是单次 POST（非分页），单独处理
        if source == .tradingview {
            guard let request = Self.tradingViewRequest(market, top: page) else { return nil }
            let sem = DispatchSemaphore(value: 0)
            var result: ([HeatmapStock], Int)?
            session.dataTask(with: request) { data, resp, err in
                defer { sem.signal() }
                guard err == nil,
                      let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                      let data else { return }
                let stocks = TradingViewParser.parse(data)
                guard !stocks.isEmpty else { return }
                var total = stocks.count
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    total = (obj["totalCount"] as? NSNumber)?.intValue ?? stocks.count
                }
                result = (stocks, total)
            }.resume()
            _ = sem.wait(timeout: .now() + 14)
            return result
        }

        let urls: [URL]
        switch source {
        case .sina:
            urls = Self.sinaURL(market, page: page).map { [$0] } ?? []
        case .eastmoney:
            urls = useDelay
                ? [Self.delayURL(market, page: page), Self.pageURL(market, page: page)].compactMap { $0 }
                : [Self.pageURL(market, page: page), Self.delayURL(market, page: page)].compactMap { $0 }
        case .tradingview:
            return nil
        }
        for url in urls {
            let sem = DispatchSemaphore(value: 0)
            var result: ([HeatmapStock], Int)?
            var request: URLRequest = URLRequest(url: url)
            request.setValue(source == .sina ? "https://finance.sina.com.cn" : "https://data.eastmoney.com/",
                             forHTTPHeaderField: "Referer")
            session.dataTask(with: request) { data, resp, err in
                defer { sem.signal() }
                guard err == nil,
                      let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                      let data else { return }
                let stocks: [HeatmapStock]
                var total = 0
                switch source {
                case .sina:
                    stocks = market == .us ? SinaParser.parseUSJSONP(data) : SinaParser.parse(data, market: market)
                    total = stocks.count
                case .eastmoney:
                    stocks = HeatmapParser.parse(data)
                    if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let d = obj["data"] as? [String: Any] {
                        total = (d["total"] as? NSNumber)?.intValue ?? 0
                    }
                case .tradingview:
                    stocks = []
                }
                guard !stocks.isEmpty else { return }
                result = (stocks, total)
            }.resume()
            _ = sem.wait(timeout: .now() + 12)
            if let r = result { return r }
        }
        return nil
    }

    // MARK: - 并发拉取 + 丢页重试补齐

    /// 同步加载指定市场的前 top 只（按面积权重降序）。
    /// - Parameter preferred: 首选数据源；失败后按 fallbackOrder 依次降级。nil 时用默认源(TV)。
    public func loadSync(_ market: HeatmapMarket, top: Int? = nil,
                         preferred source: Source? = nil) -> HeatmapSnapshot? {
        let n = top ?? Self.displayTop(market)
        let order = (source ?? Self.defaultSource).fallbackOrder
        for src in order {
            let snap: HeatmapSnapshot?
            switch src {
            case .tradingview: snap = loadFromTradingView(market, top: n)
            case .sina, .eastmoney: snap = loadFrom(market, top: n, source: src)
            }
            if let snap { return snap }
        }
        return nil
    }

    /// TradingView 单次请求（无分页），按市值降序取 top，复用同一缓存格式。
    private func loadFromTradingView(_ market: HeatmapMarket, top: Int) -> HeatmapSnapshot? {
        guard let first = fetchPage(market, page: top, source: .tradingview, useDelay: false) else { return nil }
        // 中文化：A股/港股用中文名覆盖 TV 英文名、行业英译中、港股双柜台去重。
        // 新股/更名股不在静态底表 → 联网按代码反查中文名并持久化（自学习，仅后台线程）。
        let lookupInput = market == .hk
            ? HeatmapChineseNames.filterDualCounter(first.0) : first.0
        _ = HeatmapNameLearner.ensureNames(for: lookupInput, market: market)
        // 中文化 → 同公司多类别股归并 → 按 code 去重，最后按市值排序取 top。
        let localized = HeatmapChineseNames.localize(first.0, market: market)
        let oneCompany = HeatmapCompanyDeduper.dedupe(localized, market: market)
        let uniq = Self.dedupe(oneCompany).sorted { $0.marketCap > $1.marketCap }
        let final = Array(uniq.prefix(top))
        guard !final.isEmpty else { return nil }
        let snap = HeatmapSnapshot(market: market.rawValue, stocks: final,
                                   updatedAt: Date().timeIntervalSince1970,
                                   reportedTotal: first.1, source: Source.tradingview.rawValue)
        writeCache(snap, source: .tradingview)
        return snap
    }

    /// 单一数据源的分页拉取。
    private func loadFrom(_ market: HeatmapMarket, top: Int, source: Source) -> HeatmapSnapshot? {
        let pageSize = source == .sina ? market.sinaPageSize : 100
        let neededPages = max(1, (top + pageSize - 1) / pageSize)

        // 第一页：拿 total 决定实际页数。
        // 新浪接口不返回 total（fetchPage 报的 total=当页条数），故对新浪直接按 neededPages 拉满；
        // 东财接口返回真实 total，按其计算。
        guard let first = fetchPage(market, page: 1, source: source, useDelay: false) else { return nil }
        let total = first.1
        let pages: Int
        if source == .sina {
            pages = neededPages          // 新浪：直接拉满 Top N 所需页数
        } else {
            pages = total > 0 ? min(neededPages, max(1, (total + pageSize - 1) / pageSize)) : neededPages
        }

        var pagesData = [Int: [HeatmapStock]]()
        pagesData[1] = first.0

        // 低并发拉剩余页（并发 4，用户要求调低以降低限流风险）
        // 注意：total 异常（如 0）时 pages 可能为 1，此时 2...pages 是非法 Range 会崩溃，
        // 必须用 stride/条件构造，绝不能用闭区间字面量。
        let rest = pages >= 2 ? Array(2...pages) : []
        let lock = NSLock()
        let group = DispatchGroup()
        let limiter = DispatchSemaphore(value: Self.maxConcurrency)
        for p in rest {
            group.enter()
            queue.async {
                defer { group.leave() }
                limiter.wait()
                defer { limiter.signal() }
                if let r = self.fetchPage(market, page: p, source: source, useDelay: false) {
                    lock.lock(); pagesData[p] = r.0; lock.unlock()
                }
            }
        }
        group.wait()

        // 丢页重试补齐：最多 3 轮，串行（降低并发以提高成功率）
        for attempt in 1...3 {
            let missing = (1...pages).filter { pagesData[$0] == nil }
            if missing.isEmpty { break }
            for p in missing {
                if let r = self.fetchPage(market, page: p, source: source, useDelay: attempt % 2 == 0) {
                    lock.lock(); pagesData[p] = r.0; lock.unlock()
                }
            }
        }

        // 合并 → 按面积权重降序 → 取 top
        let all = pagesData.keys.sorted().flatMap { pagesData[$0] ?? [] }
        let oneCompany = HeatmapCompanyDeduper.dedupe(all, market: market)
        let uniq = Self.dedupe(oneCompany).sorted { $0.marketCap > $1.marketCap }
        let final = Array(uniq.prefix(top))
        guard !final.isEmpty else { return nil }
        let snap = HeatmapSnapshot(market: market.rawValue, stocks: final,
                                   updatedAt: Date().timeIntervalSince1970,
                                   reportedTotal: source == .sina ? final.count : total,
                                   source: source.rawValue)
        writeCache(snap, source: source)
        return snap
    }

    /// 异步刷新（不阻塞 UI）：后台拉，成功写缓存并回调；失败回调 nil（UI 保留旧数据）。
    public func refresh(_ market: HeatmapMarket, top: Int? = nil,
                        preferred source: Source? = nil,
                        completion: @escaping (HeatmapSnapshot?) -> Void) {
        queue.async {
            let snap = self.loadSync(market, top: top, preferred: source)
            DispatchQueue.main.async { completion(snap) }
        }
    }

    /// 去重复（按 code，保留市值大的）。
    public static func dedupe(_ stocks: [HeatmapStock]) -> [HeatmapStock] {
        var best: [String: HeatmapStock] = [:]
        for s in stocks {
            if let cur = best[s.code], cur.marketCap >= s.marketCap { continue }
            best[s.code] = s
        }
        return Array(best.values)
    }
}
