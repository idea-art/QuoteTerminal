import Foundation

// MARK: - 纯数据模型（无 UI / 无网络依赖，供 CoreSmoke 离线断言）

/// 热力图中的一个个股色块。字段来自东财 clist 接口（AkShare 同款公开接口）。
public struct HeatmapStock: Codable, Equatable {
    public let code: String      // f12
    public let name: String      // f14
    public let changePct: Double // f3  (fltt=2 时已是百分数，如 3.3 = +3.3%)
    public let marketCap: Double // f20 (元)
    public let sector: String    // f100 (行业，空则"其他")
    public init(code: String, name: String, changePct: Double,
                marketCap: Double, sector: String) {
        self.code = code; self.name = name
        self.changePct = changePct; self.marketCap = marketCap
        self.sector = sector.isEmpty ? "其他" : sector
    }
}

/// 市场枚举 + 东财 clist 筛选条件(fs)。
/// fs 用空格分隔（URL 组装时交给 URLComponents 编码为 %20，东财可正常识别）。
public enum HeatmapMarket: String, CaseIterable, Codable {
    case a, hk, us

    public var label: String {
        switch self {
        case .a:  return "中国A股"
        case .hk: return "港股"
        case .us: return "美股"
        }
    }

    public var fs: String {
        switch self {
        case .a:  return "m:0 t:6,m:0 t:80,m:1 t:2,m:1 t:23,m:0 t:81 s:2048"
        case .hk: return "m:128 t:3,m:128 t:4,m:128 t:19,m:128 t:60,m:128 t:61"
        case .us: return "m:105 t:1,m:106 t:1,m:107 t:1"
        }
    }

    /// 新浪数据源每页条数（实测服务端上限：A股100 / 港股60 / 美股60）。
    public var sinaPageSize: Int {
        switch self {
        case .a: return 100
        case .hk: return 60
        case .us: return 60
        }
    }
}

/// 一个色块的最终几何 + 颜色。坐标为归一化 0...1，渲染时乘画布像素。
public struct HeatmapTile {
    public let stock: HeatmapStock
    public let rect: HMRect
    public let color: RGB
    public init(stock: HeatmapStock, rect: HMRect, color: RGB) {
        self.stock = stock; self.rect = rect; self.color = color
    }
}

/// 轻量矩形（避免 CoreSmoke 依赖 CoreGraphics）。
public struct HMRect: Equatable {
    public var x, y, w, h: Double
    public init(x: Double, y: Double, w: Double, h: Double) {
        self.x = x; self.y = y; self.w = w; self.h = h
    }
    public init(_ x: Double, _ y: Double, _ w: Double, _ h: Double) {
        self.init(x: x, y: y, w: w, h: h)
    }
}

public struct RGB: Equatable {
    public var r, g, b: Double
    public init(_ r: Double, _ g: Double, _ b: Double) {
        self.r = r; self.g = g; self.b = b
    }
}

// MARK: - 东财 41 级色阶（从 main.js 提取）

/// `quote.eastmoney.com/stockhotmap` 官方色阶：
/// index 0 = 最强涨(红 #f63538) → index 20 = 平盘(灰紫 #414554) → index 40 = 最强跌(绿 #30cc5a)。
public enum HeatmapPalette {
    public static let eastmoneyHex: [String] = [
        "#f63538", "#ee373a", "#e6393b", "#df3a3d", "#d73c3f",
        "#ce3d41", "#c73e43", "#bf4045", "#b64146", "#ae4248",
        "#a5424a", "#9d434b", "#94444d", "#8b444e", "#824450",
        "#784551", "#6f4552", "#644553", "#5a4554", "#4f4554",
        "#414554",
        "#3f4c53", "#3d5451", "#3b5a50", "#3a614f", "#38694f",
        "#366f4e", "#35764e", "#347d4e", "#32844e", "#31894e",
        "#31904e", "#30974f", "#2f9e4f", "#2fa450", "#2faa51",
        "#2fb152", "#2fb854", "#30be56", "#30c558", "#30cc5a",
    ]

    public static let eastmoney: [RGB] = eastmoneyHex.map { hexToRGB($0) }

    public static func hexToRGB(_ hex: String) -> RGB {
        let s = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard s.count == 6,
              let r = UInt8(s.prefix(2), radix: 16),
              let g = UInt8(s.dropFirst(2).prefix(2), radix: 16),
              let b = UInt8(s.suffix(2), radix: 16) else { return RGB(0.5, 0.5, 0.5) }
        return RGB(Double(r) / 255, Double(g) / 255, Double(b) / 255)
    }

    /// 参照自选股色值构造的备用色阶（涨 #EC5D4E → 中性灰 → 跌 #73DE68），
    /// 与主色阶同为 41 级，可在 UI 里切换（默认东财）。
    public static let watchlist: [RGB] = (0..<41).map { i in
        let t = Double(i) / 40          // 0=涨 1=跌
        let up = RGB(236.0/255, 93.0/255, 78.0/255)
        let down = RGB(115.0/255, 222.0/255, 104.0/255)
        let mid = RGB(0.30, 0.31, 0.33)
        if t <= 0.5 {
            let k = t / 0.5
            return RGB(up.r + (mid.r - up.r) * k,
                       up.g + (mid.g - up.g) * k,
                       up.b + (mid.b - up.b) * k)
        } else {
            let k = (t - 0.5) / 0.5
            return RGB(mid.r + (down.r - mid.r) * k,
                       mid.g + (down.g - mid.g) * k,
                       mid.b + (down.b - mid.b) * k)
        }
    }

    /// 涨跌幅 → 色阶索引。range=满格阈值（默认 ±10%），超出 clamp。
    /// change=+range → 0(红) ; 0 → 20(灰) ; -range → 40(绿)。
    public static func color(for changePct: Double,
                             range: Double = 10,
                             palette: [RGB] = HeatmapPalette.eastmoney) -> RGB {
        guard !palette.isEmpty else { return RGB(0.5, 0.5, 0.5) }
        let n = max(-1, min(1, changePct / max(range, 0.01)))  // +1涨 -1跌
        let pos = (1 - n) / 2 * Double(palette.count - 1)
        let idx = min(max(Int(pos.rounded()), 0), palette.count - 1)
        return palette[idx]
    }
}

// MARK: - Squarified Treemap（纯函数，可离线测试）

/// 一个行业聚类块（供渲染行业名标签 / 分隔条）。
public struct HeatmapGroup {
    public let sector: String
    public let rect: HMRect
    public let totalCap: Double
    public let count: Int
    public init(sector: String, rect: HMRect, totalCap: Double, count: Int) {
        self.sector = sector; self.rect = rect; self.totalCap = totalCap; self.count = count
    }
}

public enum Treemap {
    /// 两层布局：先按行业分组（组面积=组内总市值），组内再按个股市值切分。
    /// 返回顺序与 stocks 一致。坐标为归一化 0...1，y 轴向下。
    public static func layout(_ stocks: [HeatmapStock],
                              palette: [RGB] = HeatmapPalette.eastmoney,
                              range: Double = 10) -> [HeatmapTile] {
        layoutDetailed(stocks, palette: palette, range: range).tiles
    }

    /// 增强版布局：除色块外，返回行业聚类块（供绘制行业名 / 聚类分隔）。
    /// 行业块按组内总市值降序排列（大行业优先占据左上），参考 TradingView grouping=sector。
    public static func layoutDetailed(_ stocks: [HeatmapStock],
                              palette: [RGB] = HeatmapPalette.eastmoney,
                              range: Double = 10) -> (tiles: [HeatmapTile], groups: [HeatmapGroup]) {
        let canvas = HMRect(0, 0, 1, 1)
        guard !stocks.isEmpty else { return ([], []) }

        // 1) 按行业分组，保持行业首次出现顺序（稳定）
        var groupOrder: [String] = []
        var groups: [String: [HeatmapStock]] = [:]
        for s in stocks {
            if groups[s.sector] == nil { groupOrder.append(s.sector) }
            groups[s.sector, default: []].append(s)
        }
        var orderedGroups = groupOrder.compactMap { groups[$0] }
        // 大行业优先（按组内总市值降序），与 TradingView「大板块占主位」一致
        orderedGroups.sort { a, b in
            let ca = a.reduce(0) { $0 + max($1.marketCap, 1) }
            let cb = b.reduce(0) { $0 + max($1.marketCap, 1) }
            return ca > cb
        }

        // 2) 组间 squarify（面积=组内总市值）
        let groupValues = orderedGroups.map { $0.reduce(0) { $0 + max($1.marketCap, 1) } }
        let groupRects = squarify(groupValues, in: canvas)

        // 3) 组内 squarify，映射到全局坐标
        var tiles: [HeatmapTile] = []
        tiles.reserveCapacity(stocks.count)
        var outGroups: [HeatmapGroup] = []
        for (gi, group) in orderedGroups.enumerated() {
            let gr = groupRects[gi]
            outGroups.append(HeatmapGroup(sector: group.first?.sector ?? "其他",
                                          rect: gr, totalCap: groupValues[gi], count: group.count))
            let vals = group.map { max($0.marketCap, 1) }
            let sub = squarify(vals, in: gr)
            for (si, stock) in group.enumerated() {
                let r = sub[si]
                tiles.append(HeatmapTile(stock: stock, rect: r,
                                         color: HeatmapPalette.color(for: stock.changePct,
                                                                     range: range, palette: palette)))
            }
        }
        return (tiles, outGroups)
    }

    /// Squarify：把 values 按面积比例铺满 rect，返回与 values 等长的矩形。
    public static func squarify(_ values: [Double], in rect: HMRect) -> [HMRect] {
        guard !values.isEmpty, rect.w > 0, rect.h > 0 else {
            return Array(repeating: HMRect(0, 0, 0, 0), count: values.count)
        }
        let total = values.reduce(0) { $0 + max($1, 0) }
        guard total > 0 else {
            return Array(repeating: rect, count: values.count).map { HMRect($0.x, $0.y, 0, 0) }
        }
        let areas = values.map { max($0, 0) / total * rect.w * rect.h }
        var result = [HMRect?](repeating: nil, count: values.count)
        var remaining = rect
        let order = areas.indices.sorted { areas[$0] > areas[$1] }  // 大块优先
        var i = 0

        while i < order.count {
            let side = min(remaining.w, remaining.h)
            guard side > 0 else { break }
            var row: [Int] = []
            var rowArea = 0.0
            var best = Double.infinity
            while i < order.count {
                let idx = order[i]
                let a = areas[idx]
                if a <= 0 { i += 1; continue }
                let thickness = (rowArea + a) / side
                let ratio = worstAspect(row.map { areas[$0] } + [a], thickness: thickness)
                if row.isEmpty || ratio <= best {
                    row.append(idx); rowArea += a; best = ratio; i += 1
                } else { break }
            }
            if row.isEmpty, i < order.count {           // 保底：至少放一个
                let idx = order[i]; row = [idx]; rowArea = areas[idx]; i += 1
            }
            guard !row.isEmpty else { break }
            let thickness = rowArea / side
            if remaining.w >= remaining.h {
                // 竖向长条：宽度=thickness，沿 y 排列
                var yy = remaining.y
                for idx in row {
                    let hh = thickness > 0 ? areas[idx] / thickness : 0
                    result[idx] = HMRect(remaining.x, yy, thickness, hh)
                    yy += hh
                }
                remaining.x += thickness; remaining.w -= thickness
            } else {
                // 横向长条：高度=thickness，沿 x 排列
                var xx = remaining.x
                for idx in row {
                    let ww = thickness > 0 ? areas[idx] / thickness : 0
                    result[idx] = HMRect(xx, remaining.y, ww, thickness)
                    xx += ww
                }
                remaining.y += thickness; remaining.h -= thickness
            }
        }
        return result.map { $0 ?? HMRect(0, 0, 0, 0) }
    }

    private static func worstAspect(_ areas: [Double], thickness: Double) -> Double {
        guard thickness > 0 else { return .infinity }
        var worst = 1.0
        for a in areas {
            let other = a / thickness
            let lo = max(min(thickness, other), 1e-9)
            worst = max(worst, max(thickness, other) / lo)
        }
        return worst
    }

    /// 命中测试：返回鼠标归一化坐标落在哪个色块（面积最小者优先，避免行业容器遮挡）。
    public static func hitTest(_ tiles: [HeatmapTile], at p: (x: Double, y: Double)) -> HeatmapTile? {
        var best: HeatmapTile?
        var bestArea = Double.infinity
        for t in tiles {
            let r = t.rect
            guard p.x >= r.x, p.x <= r.x + r.w, p.y >= r.y, p.y <= r.y + r.h else { continue }
            let a = r.w * r.h
            if a < bestArea { bestArea = a; best = t }
        }
        return best
    }
}

// MARK: - clist 响应解析（纯函数，可离线测试）

public enum HeatmapParser {
    /// 解析 push2.eastmoney.com/api/qt/clist/get 的 JSON。
    /// fltt=2 时 f3 已是百分数；"-"(停牌/无数据) 与市值<=0 过滤。
    public static func parse(_ data: Data) -> [HeatmapStock] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let d = obj["data"] as? [String: Any],
              let diff = d["diff"] as? [[String: Any]] else { return [] }
        var out: [HeatmapStock] = []
        out.reserveCapacity(diff.count)
        for it in diff {
            guard let code = it["f12"] as? String,
                  let name = it["f14"] as? String else { continue }
            let chg = number(it["f3"])
            let cap = number(it["f20"])
            guard cap > 0 else { continue }        // 无市值不参与 treemap
            let sector = it["f100"] as? String ?? ""
            out.append(HeatmapStock(code: code, name: name,
                                    changePct: chg, marketCap: cap, sector: sector))
        }
        return out
    }

    private static func number(_ v: Any?) -> Double {
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String { return Double(s) ?? 0 }
        return 0
    }
}

// MARK: - 新浪财经响应解析（备用数据源，纯函数，可离线测试）
//
// 东财 clist 实测失效后的主数据源。三个市场接口各异，字段与单位都不同：
// - A股 getHQNodeData(node=hs_a)：changepercent / mktcap(万元)，无行业 → 代码前缀兜底分组
// - 港股 getHKStockData(node=qbgg_hk)：changepercent / amount(成交额)，market_value 恒为 0
// - 美股 US_CategoryService.getList：chg / mktcap(美元) / cname(中文名) / category(行业)
// 统一把「面积权重」折算为可比较的正数（各自单位内有序即可，不跨市场比较）。
public enum SinaParser {
    /// 解析 A股 / 港股 getHQNodeData / getHKStockData 的 JSON 数组。
    /// - Parameters:
    ///   - market: 决定字段映射（A股 mktcap 万元 / 港股用 amount）
    public static func parse(_ data: Data, market: HeatmapMarket) -> [HeatmapStock] {
        guard let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        var out: [HeatmapStock] = []
        out.reserveCapacity(arr.count)
        for it in arr {
            let code = (it["code"] as? String) ?? (it["symbol"] as? String) ?? ""
            let name = it["name"] as? String ?? ""
            let pureCode = code.isEmpty ? "" : String(code.suffix(code.count > 6 ? 6 : code.count))
            let cleanCode: String
            switch market {
            case .a:  cleanCode = String(pureCode.prefix(6))
            case .hk: cleanCode = String(pureCode.prefix(5))
            case .us: cleanCode = code
            }
            guard !cleanCode.isEmpty, !name.isEmpty else { continue }
            let chg = num(it["changepercent"] ?? it["chg"])
            let weight: Double
            let sector: String
            switch market {
            case .a:
                weight = num(it["mktcap"]) * 10_000        // 万元 → 元
                sector = aShareSector(cleanCode)
            case .hk:
                weight = num(it["amount"])                  // 成交额作面积（市值恒 0）
                sector = "港股主板"
            case .us:
                weight = num(it["mktcap"])                  // 美元市值
                sector = (it["category"] as? String ?? "").isEmpty ? "美股" : it["category"] as! String
            }
            guard weight > 0 else { continue }
            out.append(HeatmapStock(code: cleanCode, name: name,
                                    changePct: chg, marketCap: weight, sector: sector))
        }
        return out
    }

    /// 解析美股 JSONP（形如 `var _USCategory=(...);`），返回股票数组。
    public static func parseUSJSONP(_ data: Data) -> [HeatmapStock] {
        guard var s = String(data: data, encoding: .utf8) else { return [] }
        // 去掉可能的 /*...*/ 注释与 `var xxx=` 前缀，截取第一个 ( ...) 内的 JSON
        if let open = s.firstIndex(of: "("), let close = s.lastIndex(of: ")") {
            s = String(s[s.index(after: open)..<close])
        }
        guard let obj = try? JSONSerialization.jsonObject(with: s.data(using: .utf8)!) as? [String: Any],
              let arr = obj["data"] as? [[String: Any]] else { return [] }
        var out: [HeatmapStock] = []
        out.reserveCapacity(arr.count)
        for it in arr {
            let code = it["symbol"] as? String ?? ""
            let cname = it["cname"] as? String ?? ""
            let enName = it["name"] as? String ?? ""
            let name = cname.isEmpty ? enName : cname
            let weight = num(it["mktcap"])
            guard !code.isEmpty, weight > 0 else { continue }
            let chg = num(it["chg"])
            let cat = it["category"] as? String ?? ""
            out.append(HeatmapStock(code: code, name: name, changePct: chg,
                                    marketCap: weight, sector: cat.isEmpty ? "美股" : cat))
        }
        return out
    }

    /// A股无行业字段时用代码前缀做兜底分组（比全塞「其他」更接近 treemap 的行业块效果）。
    public static func aShareSector(_ code: String) -> String {
        guard let first = code.first else { return "其他" }
        switch first {
        case "6": return "沪市主板"
        case "0": return "深市主板"
        case "3": return "创业板"
        case "8", "4": return "北交所"
        default:  return "其他"
        }
    }

    private static func num(_ v: Any?) -> Double {
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String {
            // 新浪部分字段可能带 %，如 amplitude "3.27%"
            return Double(s.replacingOccurrences(of: "%", with: "")) ?? 0
        }
        return 0
    }
}

// MARK: - TradingView Scanner 数据源（备用源，纯函数，可离线测试）
//
// 实测公开端点：POST https://scanner.tradingview.com/{market}/scan
// 无认证 / 无 Cookie / 列式返回：
//   { totalCount: N, data: [ { s: "NASDAQ:AAPL", d: [col0, col1, ...] } ] }
// d 与请求 columns 一一对应。我们用：
//   ["name","description","change","market_cap_basic","sector","industry"]
// 其中 options.lang="zh_CN" 时 description/sector/industry 返回中文，
// 正好满足「按公司业务类型聚类 + hover 显示业务类型」。
public enum TradingViewParser {
    /// 请求列顺序（解析按此下标取值，必须与 Loader 的 columns 一致）。
    public static let columns = ["name", "description", "change", "market_cap_basic", "sector", "industry"]

    /// 解析 scanner 响应。description(全名) 优先作为中文名，缺失回退 name(ticker)。
    public static func parse(_ data: Data) -> [HeatmapStock] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let arr = obj["data"] as? [[String: Any]] else { return [] }
        var out: [HeatmapStock] = []
        out.reserveCapacity(arr.count)
        for row in arr {
            guard let symbol = row["s"] as? String,
                  let d = row["d"] as? [Any], d.count >= 6 else { continue }
            let code = String(symbol.split(separator: ":").last ?? Substring(symbol))
            let ticker = str(d[0])            // name（ticker）
            let full = str(d[1])              // description（公司全名，zh_CN 下中文）
            let name = full.isEmpty ? ticker : full
            let chg = num(d[2])
            let cap = num(d[3])
            guard !code.isEmpty, cap > 0 else { continue }
            let sector = str(d[4])            // sector（业务大类，中文）
            let industry = str(d[5])          // industry（细分业务，中文）
            let group = [sector, industry].first { !$0.isEmpty } ?? "其他"
            out.append(HeatmapStock(code: code, name: name,
                                    changePct: chg, marketCap: cap, sector: group))
        }
        return out
    }

    private static func str(_ v: Any?) -> String {
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return ""
    }
    private static func num(_ v: Any?) -> Double {
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String { return Double(s) ?? 0 }
        return 0
    }
}
