import Foundation

// MARK: - 市场排行榜（v2.55）
//
// 数据源实测结论（2026-11）：
// - A股：新浪 Market_Center.getHQNodeData?node=hs_a，服务端支持
//   sort=changepercent|amount|turnoverratio|mktcap 且 asc 可反向 → 涨幅/跌幅/成交额/换手 四榜直出。
// - 港股：新浪 Market_Center.getHKStockData?node=qbgg_hk，支持 sort=changepercent|amount
//   （换手率字段缺失，故港股不提供换手榜）。
// - 美股：新浪 US_CategoryService.getList（jsonp 包装）服务端支持 sort=chg|mktcap 且 asc 可反向，
//   字段含 price/chg/volume/mktcap/cname；但 num 参数被忽略（恒返回 20 条），且不支持成交额/换手排序。
//   故美股榜取涨幅/跌幅/市值三榜，成交额与换手率列显示「—」。

/// 排行榜市场。
public enum RankMarket: String, CaseIterable, Identifiable, Codable {
    case a = "A股"
    case hk = "港股"
    case us = "美股"
    public var id: String { rawValue }
}

/// 排行榜维度。
public enum RankDimension: String, CaseIterable, Identifiable, Codable {
    case gainers = "涨幅榜"
    case losers = "跌幅榜"
    case amount = "成交额榜"
    case turnover = "换手榜"
    case marketCap = "市值榜"
    public var id: String { rawValue }

    /// 各市场支持的维度（受数据源字段能力限制）。
    public static func supported(for market: RankMarket) -> [RankDimension] {
        switch market {
        case .a:  return [.gainers, .losers, .amount, .turnover]
        case .hk: return [.gainers, .losers, .amount]
        case .us: return [.gainers, .losers, .marketCap]
        }
    }
}

/// 榜单一行。
public struct RankRow: Identifiable, Equatable {
    public let id: String
    /// 展示用代码（A股 6 位 / 港股 5 位 / 美股 ticker）。
    public let code: String
    /// 带市场前缀的规范代码（sz300812 / hk00700 / AAPL），用于加自选与外部跳转。
    public let symbol: String
    public let name: String
    public let price: Double
    public let changePct: Double
    /// 成交额（元）。港股/美股可能为 0。
    public let amount: Double
    /// 换手率（%）。仅 A股有值。
    public let turnover: Double
    /// 市值（元；美股为美元）。
    public let marketCap: Double

    public init(id: String, code: String, symbol: String, name: String, price: Double,
                changePct: Double, amount: Double, turnover: Double, marketCap: Double) {
        self.id = id; self.code = code; self.symbol = symbol; self.name = name; self.price = price
        self.changePct = changePct; self.amount = amount
        self.turnover = turnover; self.marketCap = marketCap
    }
}

public enum MarketRank {

    // MARK: - URL 构造

    /// 新浪榜单 URL。
    /// - A股/港股走 `json_v2.php` 的数组接口；美股走 `usstock/api/jsonp.php` 的 JSONP 接口。
    public static func sinaURL(market: RankMarket, dimension: RankDimension,
                                limit: Int) -> URL? {
        let sortKey: String
        let asc: String
        switch dimension {
        case .gainers:   sortKey = "changepercent"; asc = "0"
        case .losers:    sortKey = "changepercent"; asc = "1"
        case .amount:    sortKey = "amount";       asc = "0"
        case .turnover:  sortKey = "turnoverratio"; asc = "0"
        case .marketCap: sortKey = "mktcap";       asc = "0"
        }
        var c: URLComponents
        switch market {
        case .a:
            c = URLComponents(string: "https://vip.stock.finance.sina.com.cn/quotes_service/api/json_v2.php/Market_Center.getHQNodeData")!
            c.queryItems = [
                URLQueryItem(name: "page", value: "1"),
                URLQueryItem(name: "num", value: String(limit)),
                URLQueryItem(name: "sort", value: sortKey),
                URLQueryItem(name: "asc", value: asc),
                URLQueryItem(name: "node", value: "hs_a"),
            ]
        case .hk:
            c = URLComponents(string: "https://vip.stock.finance.sina.com.cn/quotes_service/api/json_v2.php/Market_Center.getHKStockData")!
            c.queryItems = [
                URLQueryItem(name: "page", value: "1"),
                URLQueryItem(name: "num", value: String(limit)),
                URLQueryItem(name: "sort", value: sortKey),
                URLQueryItem(name: "asc", value: asc),
                URLQueryItem(name: "node", value: "qbgg_hk"),
                URLQueryItem(name: "_s_r_a", value: "init"),
            ]
        case .us:
            // 美股：sort 字段名为 chg（涨跌幅）/ mktcap（市值）；成交额与换手率无对应排序键。
            let usSort: String
            let usAsc: String
            switch dimension {
            case .gainers:   usSort = "chg";   usAsc = "0"
            case .losers:    usSort = "chg";   usAsc = "1"
            case .marketCap: usSort = "mktcap"; usAsc = "0"
            default:         usSort = "";      usAsc = "0"
            }
            c = URLComponents(string: "https://stock.finance.sina.com.cn/usstock/api/jsonp.php/IO.XSRV2.CallbackList/US_CategoryService.getList")!
            c.queryItems = [
                URLQueryItem(name: "page", value: "1"),
                URLQueryItem(name: "num", value: String(min(limit, 20))),   // 服务端忽略 num，固定 20
                URLQueryItem(name: "sort", value: usSort),
                URLQueryItem(name: "asc", value: usAsc),
                URLQueryItem(name: "market", value: ""),
                URLQueryItem(name: "id", value: ""),
            ]
        }
        return c.url
    }

    // MARK: - 解析

    /// 解析新浪榜单 JSON 数组。
    /// - A股 symbol 形如 `sz300812` → 取后 6 位；港股 `00700` → 取后 5 位。
    /// - A股 mktcap 单位为万元，需 ×10000 换算为元（与热力图口径一致）。
    /// - 美股为 JSONP 包装（`CallbackList({...})`），单独走 `parseSinaUS`。
    public static func parseSina(_ data: Data, market: RankMarket, limit: Int) -> [RankRow] {
        if market == .us { return parseSinaUS(data, limit: limit) }
        guard let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        var out: [RankRow] = []
        out.reserveCapacity(min(arr.count, limit))
        for it in arr {
            let rawSymbol = (it["symbol"] as? String) ?? ""
            let raw = (it["code"] as? String) ?? rawSymbol
            let name = (it["name"] as? String) ?? ""
            guard !raw.isEmpty, !name.isEmpty else { continue }
            let code: String
            let symbol: String
            switch market {
            case .a:
                // A股：symbol 形如 sz300812；code 为 6 位
                let pure = rawSymbol.count > 6 ? String(rawSymbol.suffix(6)) : raw
                code = String(pure.prefix(6))
                symbol = rawSymbol.hasPrefix("sh") || rawSymbol.hasPrefix("sz")
                    ? rawSymbol : "sh" + code
            case .hk:
                // 港股：symbol 为 5 位裸码（如 08080）
                let pure = raw.count > 5 ? String(raw.suffix(5)) : raw
                code = String(pure.prefix(5))
                symbol = "hk" + code
            case .us:
                code = raw
                symbol = raw
            }
            guard !code.isEmpty else { continue }
            let capRaw = num(it["mktcap"])
            let cap = (market == .a) ? capRaw * 10_000 : capRaw
            out.append(RankRow(id: code, code: code, symbol: symbol, name: name,
                               price: num(it["trade"] ?? it["lasttrade"]),
                               changePct: num(it["changepercent"]),
                               amount: num(it["amount"]),
                               turnover: num(it["turnoverratio"]),
                               marketCap: cap))
            if out.count >= limit { break }
        }
        return out
    }

    /// 解析美股榜单（JSONP 包装）。
    /// 形如 `IO.XSRV2.CallbackList({"count":"...","data":[{...}]});`
    /// 字段：symbol(ticker) / cname(中文名) / name(英文名) / price / chg(涨跌幅%) / volume(股数) / mktcap(美元)。
    /// 说明：该接口不提供成交额与换手率，故这两列在美股行显示「—」。
    public static func parseSinaUS(_ data: Data, limit: Int) -> [RankRow] {
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        guard let start = text.firstIndex(of: "{"),
              let end = text.lastIndex(of: "}") else { return [] }
        let json = String(text[start...end])
        guard let root = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let arr = root["data"] as? [[String: Any]] else { return [] }
        var out: [RankRow] = []
        out.reserveCapacity(min(arr.count, limit))
        for it in arr {
            let ticker = ((it["symbol"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
            let cname = ((it["cname"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
            let ename = ((it["name"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
            let display = cname.isEmpty ? ename : cname
            guard !ticker.isEmpty, !display.isEmpty else { continue }
            out.append(RankRow(id: ticker, code: ticker, symbol: ticker, name: display,
                               price: num(it["price"]),
                               changePct: num(it["chg"]),
                               amount: 0,                       // 接口无成交额字段
                               turnover: 0,                     // 接口无换手率字段
                               marketCap: num(it["mktcap"])))   // 单位：美元
            if out.count >= limit { break }
        }
        return out
    }

    /// 美股榜兜底：基于热力图快照客户端排序（仅含涨跌幅与市值，无现价）。
    /// 主链路已改用新浪 US_CategoryService；此方法在网络失败时作为降级。
    public static func usRows(dimension: RankDimension, limit: Int,
                               snapshot: HeatmapSnapshot? = nil) -> [RankRow] {
        let snap = snapshot ?? HeatmapLoader.shared.cached(.us)
        guard let snap else { return [] }
        var rows = snap.stocks.map { s in
            RankRow(id: s.code, code: s.code, symbol: s.code, name: s.name, price: 0,
                    changePct: s.changePct, amount: 0, turnover: 0, marketCap: s.marketCap)
        }
        switch dimension {
        case .gainers:   rows.sort { $0.changePct > $1.changePct }
        case .losers:    rows.sort { $0.changePct < $1.changePct }
        case .marketCap: rows.sort { $0.marketCap > $1.marketCap }
        default: break
        }
        return Array(rows.prefix(limit))
    }

    // MARK: - 同步拉取

    /// 同步拉取榜单（阻塞调用；请在后台线程执行）。
    public static func fetch(market: RankMarket, dimension: RankDimension,
                              limit: Int = 30, timeout: TimeInterval = 12) -> [RankRow] {
        guard let url = sinaURL(market: market, dimension: dimension, limit: limit) else {
            return market == .us ? usFallbackRows(dimension: dimension, limit: limit) : []
        }
        var request = URLRequest(url: url)
        request.setValue("https://finance.sina.com.cn", forHTTPHeaderField: "Referer")
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS x86_64) AppleWebKit/537.36",
                         forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = timeout
        let sem = DispatchSemaphore(value: 0)
        var data: Data?
        URLSession.shared.dataTask(with: request) { d, resp, err in
            defer { sem.signal() }
            guard err == nil,
                  let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let d else { return }
            data = d
        }.resume()
        _ = sem.wait(timeout: .now() + timeout + 1)
        guard let data else {
            // 网络失败：美股降级到热力图快照（无现价），其他市场返回空
            return market == .us ? usFallbackRows(dimension: dimension, limit: limit) : []
        }
        let rows = parseSina(data, market: market, limit: limit)
        if rows.isEmpty && market == .us {
            return usFallbackRows(dimension: dimension, limit: limit)
        }
        return rows
    }

    /// 美股降级链路：热力图快照（仅涨跌幅与市值，无现价）。
    private static func usFallbackRows(dimension: RankDimension, limit: Int) -> [RankRow] {
        if let snap = HeatmapLoader.shared.cached(.us) {
            return usRows(dimension: dimension, limit: limit, snapshot: snap)
        }
        if let snap = HeatmapLoader.shared.loadSync(.us) {
            return usRows(dimension: dimension, limit: limit, snapshot: snap)
        }
        return []
    }

    // MARK: - 工具

    private static func num(_ v: Any?) -> Double {
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String {
            return Double(s.replacingOccurrences(of: "%", with: "")) ?? 0
        }
        return 0
    }
}
