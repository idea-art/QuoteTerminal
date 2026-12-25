import Foundation

/// v2.75 个股基本面本地化：StockAnalysis statistics 页字段解析 + 中文词汇表。
///
/// 站点 HTML 内嵌结构化的 JS 对象字面量（非严格 JSON）：
///   {id:"roe",title:"Return on Equity (ROE)",value:"18.89%",hover:"18.886%"}
/// 页面 HTTP 200 可直接抓取（GuruFocus 则全 403），因此在本机解析、缓存、原生窗口展示。
///
/// - 解析结果为扁平 [id: 字段]，展示顺序由 `FundamentalSection.ordered` 决定，
///   不依赖站点的 DOM 顺序，保证窗口分组稳定。
/// - 中文词汇表纯本地，无需联网翻译；未收录字段回退英文标题。
public enum FundamentalsData {

    /// 是否具备个股基本面：大宗（cm… 商品/外汇/利率/指数）没有股票基本面页，
    /// 其余无 statistics 页的标的（如指数）也不提供该项右键菜单。
    public static func isAvailable(for code: String) -> Bool {
        WatchGroup.forCode(code) != .bulk && StockAnalysisLink.statisticsURL(for: code) != nil
    }

    // MARK: - 数据模型

    public struct Field: Codable, Equatable, Sendable {
        public let id: String
        public let titleEN: String
        public let titleCN: String
        public let value: String
        public let precise: String?

        public init(id: String, titleEN: String, titleCN: String, value: String, precise: String?) {
            self.id = id; self.titleEN = titleEN; self.titleCN = titleCN
            self.value = value; self.precise = precise
        }
    }

    public struct Snapshot: Codable, Equatable, Sendable {
        public let code: String
        public let name: String
        public let currency: String
        public let fetchedAt: Date
        public let source: String
        public let fields: [Field]
        /// AH 两地上市时实际抓取的主上市地代码（如 hk09980 → sh605499）；nil 表示本上市地直接命中。
        public let primary: String?

        public var ahMirror: Bool { primary != nil }

        public init(code: String, name: String, currency: String, fetchedAt: Date,
                    source: String, fields: [Field], primary: String? = nil) {
            self.code = code; self.name = name; self.currency = currency
            self.fetchedAt = fetchedAt; self.source = source; self.fields = fields
            self.primary = primary
        }

        public func field(_ id: String) -> String? {
            fields.first { $0.id == id }?.value
        }
    }

    public struct Section: Codable, Equatable, Sendable, Identifiable {
        public let key: String
        public let title: String
        public let fields: [Field]
        public var id: String { key }

        public init(key: String, title: String, fields: [Field]) {
            self.key = key; self.title = title; self.fields = fields
        }
    }

    // MARK: - 解析

    /// 从 statistics 页 HTML 解析出所有非付费字段。纯函数，离线可测。
    public static func parse(html: String, code: String, name: String,
                             currency: String = "", fetchedAt: Date = Date(),
                             primary: String? = nil) -> Snapshot? {
        let pattern = "\\{id:\"([^\"]+)\",title:\"([^\"]+)\",value:(null|\"[^\"]*\"),hover:(null|\"[^\"]*\")"
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = html as NSString
        let matches = re.matches(in: html, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return nil }

        var seen = Set<String>()
        var out: [Field] = []
        for m in matches {
            func capture(_ i: Int) -> String {
                guard m.numberOfRanges > i, let r = Range(m.range(at: i), in: html) else { return "" }
                return String(html[r])
            }
            let id = capture(1)
            guard !id.isEmpty, !seen.contains(id) else { continue }
            seen.insert(id)
            let rawValue = capture(3)
            var value = rawValue
            if value.hasPrefix("\"") && value.hasSuffix("\"") {
                value = String(value.dropFirst().dropLast())
            } else if value == "null" {
                // proOnly 字段（Lynch / Graham 公允价值）免费层无值，跳过。
                continue
            }
            if value.isEmpty { continue }
            var precise = capture(4)
            if precise == "null" { precise = "" }
            else if precise.hasPrefix("\"") && precise.hasSuffix("\"") {
                precise = String(precise.dropFirst().dropLast())
            }
            out.append(Field(id: id,
                             titleEN: capture(2),
                             titleCN: chinese[id] ?? capture(2),
                             value: value,
                             precise: precise.isEmpty ? nil : precise))
        }
        guard !out.isEmpty else { return nil }
        let src = "stockanalysis.com/statistics" + (primary.map { " · AH 对应 \($0)" } ?? "")
        return Snapshot(code: code, name: name, currency: currency,
                        fetchedAt: fetchedAt, source: src, fields: out, primary: primary)
    }

    /// 按固定顺序分组。字段 id 不在组表里则归入「其它」。
    public static func sections(_ snap: Snapshot) -> [Section] {
        let byID = Dictionary(uniqueKeysWithValues: snap.fields.map { ($0.id, $0) })
        var used = Set<String>()
        var result: [Section] = []
        for spec in orderedSections {
            let fields = spec.ids.compactMap { id -> Field? in
                guard let f = byID[id] else { return nil }
                used.insert(id)
                return f
            }
            if !fields.isEmpty { result.append(Section(key: spec.key, title: spec.title, fields: fields)) }
        }
        let rest = snap.fields.filter { !used.contains($0.id) }
        if !rest.isEmpty { result.append(Section(key: "other", title: "其它", fields: rest)) }
        return result
    }

    // MARK: - 分组定义（顺序即展示顺序）

    private struct SectionSpec { let key: String; let title: String; let ids: [String] }

    private static let orderedSections: [SectionSpec] = [
        .init(key: "valuation", title: "估值总览", ids: [
            "marketcap", "enterpriseValue", "pe", "peForward", "ps", "pb", "ptbvRatio",
            "pfcf", "pocf", "pegRatio", "evEarnings", "evSales", "evEbitda", "evEbit", "evFcf"]),
        .init(key: "efficiency", title: "盈利能力", ids: [
            "roe", "roce", "roic", "roa", "wacc", "grossMargin", "operatingMargin",
            "pretaxMargin", "profitMargin", "ebitdaMargin", "ebitMargin", "fcfMargin"]),
        .init(key: "financial", title: "财务健康", ids: [
            "currentRatio", "quickRatio", "debtEquity", "debtEbitda", "debtFcf",
            "interestCoverage", "altmanZ", "piotroskiF"]),
        .init(key: "scores", title: "量化评分", ids: ["zScore", "fScore"]),
        .init(key: "forecast", title: "分析师预期", ids: [
            "priceTarget", "priceTargetChange", "analystRatings", "analystCount", "revenue3y", "eps3y"]),
        .init(key: "income", title: "利润表", ids: [
            "revenue", "gp", "opinc", "pretax", "netinc", "ebitda", "ebit", "eps", "taxexp", "taxrate"]),
        .init(key: "balance", title: "资产负债表", ids: [
            "totalcash", "debt", "netcash", "netcashpershare", "equity", "bvps", "workingcapital"]),
        .init(key: "cashflow", title: "现金流量", ids: [
            "ncfo", "capex", "fcf", "fcfps", "depreciationAmortization", "netBorrowing"]),
        .init(key: "dividends", title: "股息与回报", ids: [
            "dps", "dividendYield", "dividendGrowth", "dividendGrowthYears", "payoutRatio",
            "fcfPayoutRatio", "buybackYield", "totalReturn", "earningsYield", "fcfYield"]),
        .init(key: "price", title: "股价统计", ids: [
            "beta", "ch1y", "sma50", "sma200", "rsi", "averageVolume"]),
        .init(key: "shares", title: "股本结构", ids: [
            "sharesOutClass", "sharesout", "sharesgrowthyoy", "sharesgrowthqoq",
            "sharesInsiders", "sharesInstitutions", "float"]),
        .init(key: "short", title: "做空数据", ids: [
            "shortInterest", "shortPriorMonth", "shortShares", "shortFloat", "shortRatio"]),
        .init(key: "efficiencyExtra", title: "运营效率", ids: [
            "revPerEmployee", "profitPerEmployee", "employees", "assetturnover", "inventoryturnover"]),
        .init(key: "dates", title: "重要日期与拆股", ids: [
            "earningsdate", "exdivdate", "lastSplitDate", "lastSplitType", "splitRatio"]),
    ]

    // MARK: - 本地中文词汇表（按字段 id）

    public static let chinese: [String: String] = [
        "marketcap": "市值", "enterpriseValue": "企业价值",
        "earningsdate": "财报日期", "exdivdate": "除息日",
        "sharesOutClass": "当前股本类别", "sharesout": "流通在外股数",
        "sharesgrowthyoy": "股数同比变动", "sharesgrowthqoq": "股数环比变动",
        "sharesInsiders": "内部人持股", "sharesInstitutions": "机构持股", "float": "自由流通股",
        "pe": "市盈率 (TTM)", "peForward": "预测市盈率", "ps": "市销率", "pb": "市净率",
        "ptbvRatio": "市净率(有形)", "pfcf": "市现率(自由现金流)", "pocf": "市现率(经营现金流)",
        "pegRatio": "PEG", "evEarnings": "EV/盈利", "evSales": "EV/营收",
        "evEbitda": "EV/EBITDA", "evEbit": "EV/EBIT", "evFcf": "EV/自由现金流",
        "currentRatio": "流动比率", "quickRatio": "速动比率", "debtEquity": "负债权益比",
        "debtEbitda": "负债/EBITDA", "debtFcf": "负债/自由现金流", "interestCoverage": "利息保障倍数",
        "roe": "净资产收益率 (ROE)", "roa": "总资产收益率 (ROA)",
        "roic": "投入资本回报率 (ROIC)", "roce": "资本使用回报率 (ROCE)",
        "wacc": "加权平均资本成本 (WACC)",
        "revPerEmployee": "人均营收", "profitPerEmployee": "人均利润", "employees": "员工人数",
        "assetturnover": "总资产周转率", "inventoryturnover": "存货周转率",
        "taxexp": "所得税", "taxrate": "实际税率",
        "beta": "贝塔系数 (5Y)", "ch1y": "52周涨跌幅", "sma50": "50日均线",
        "sma200": "200日均线", "rsi": "相对强弱指数 (RSI)", "averageVolume": "20日均成交量",
        "shortInterest": "空头仓位", "shortPriorMonth": "上月空头仓位",
        "shortShares": "空头占流通股", "shortFloat": "空头占自由流通股", "shortRatio": "回补天数",
        "revenue": "营业收入", "gp": "毛利润", "opinc": "营业利润", "pretax": "税前利润",
        "netinc": "净利润", "ebitda": "EBITDA", "ebit": "EBIT", "eps": "每股收益 (EPS)",
        "totalcash": "现金及等价物", "debt": "总债务", "netcash": "净现金",
        "netcashpershare": "每股净现金", "equity": "股东权益(账面)", "bvps": "每股净资产",
        "workingcapital": "营运资金",
        "ncfo": "经营现金流", "capex": "资本开支", "depreciationAmortization": "折旧摊销",
        "netBorrowing": "净借贷", "fcf": "自由现金流", "fcfps": "每股自由现金流",
        "grossMargin": "毛利率", "operatingMargin": "营业利润率", "pretaxMargin": "税前利润率",
        "profitMargin": "净利率", "ebitdaMargin": "EBITDA率", "ebitMargin": "EBIT率", "fcfMargin": "自由现金流率",
        "dps": "每股股息", "dividendYield": "股息率", "dividendGrowth": "股息同比增长",
        "dividendGrowthYears": "连续增息年数", "payoutRatio": "派息率", "fcfPayoutRatio": "自由现金流派息率",
        "buybackYield": "回购收益率", "totalReturn": "股东总回报率", "earningsYield": "盈利收益率",
        "fcfYield": "自由现金流收益率",
        "priceTarget": "目标价", "priceTargetChange": "目标价空间", "analystRatings": "分析师一致评级",
        "analystCount": "分析师数量", "revenue3y": "营收增速预测(3Y)", "eps3y": "EPS增速预测(3Y)",
        "lastSplitDate": "最近拆股日", "lastSplitType": "拆股类型", "splitRatio": "拆股比例",
        "zScore": "Altman Z Score", "fScore": "Piotroski F Score",
        "altmanZ": "Altman Z Score", "piotroskiF": "Piotroski F Score",
        "lynchFairValue": "林奇合理价", "lynchUpside": "林奇上行空间",
        "grahamNumber": "格雷厄姆数", "grahamUpside": "格雷厄姆上行空间",
        "grahamFormula": "格雷厄姆公式价", "grahamFormulaUpside": "格雷厄姆公式上行空间",
    ]

    /// 一致评级等文本值的中文化（不影响数值字段）。
    public static func localizedValue(_ value: String) -> String {
        switch value.lowercased() {
        case "strong buy": return "强烈买入"
        case "buy": return "买入"
        case "hold": return "持有"
        case "sell": return "卖出"
        case "strong sell": return "强烈卖出"
        case "n/a": return "—"
        default: return value
        }
    }
}
