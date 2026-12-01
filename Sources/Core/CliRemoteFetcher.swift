import Foundation

/// 东财 F10 数据抓取器：财务/股东/机构。
/// 解析逻辑做成纯函数（可离线单测），网络层用 URLSession。
public enum CliRemoteFetcher {

    // MARK: - 代码映射（纯函数）
    /// 内部码 → 东财 SECUCODE。
    /// A股 sh/sz → 600036.SH / 000001.SZ；港股 hk + 5位 → 00700.HK。
    /// 港股股东权益走东财港股 F10（RPT_HKF10_EQUITYCHG_HOLDER），与其他 F10 报表分开。
    public static func secucode(_ internalCode: String) -> String? {
        let c = internalCode.lowercased()
        if c.hasPrefix("sh") {
            let n = String(c.dropFirst(2))
            return n.count == 6 ? "\(n).SH" : nil
        }
        if c.hasPrefix("sz") {
            let n = String(c.dropFirst(2))
            return n.count == 6 ? "\(n).SZ" : nil
        }
        if c.hasPrefix("hk") {
            let n = String(c.dropFirst(2))
            return n.count == 5 ? "\(n).HK" : nil
        }
        return nil
    }

    /// 内部码 → 美股 ticker（大写）。usaapl→AAPL、uscoin→COIN；非美股返回 nil。
    public static func usTicker(_ internalCode: String) -> String? {
        let c = internalCode.lowercased()
        if c.hasPrefix("us"), c.count > 2 {
            let t = String(c.dropFirst(2))
            return t.allSatisfy({ $0.isLetter || $0.isNumber }) ? t.uppercased() : nil
        }
        return nil
    }

    // MARK: - 纯解析函数
    /// 从东财 F10 主要指标 JSON 提取财务要点。
    public static func parseFundamentals(_ data: Data) -> Fundamentals? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = obj["result"] as? [String: Any],
              let arr = result["data"] as? [[String: Any]],
              let row = arr.first else { return nil }
        func d(_ k: String) -> Double? {
            if let v = row[k] as? NSNumber { return v.doubleValue }
            if let v = row[k] as? String { return Double(v) }
            return nil
        }
        return Fundamentals(
            period: row["REPORT_DATE_NAME"] as? String ?? "—",
            roe: d("ROEJQ"), grossMargin: d("XSMLL"), debtRatio: d("ZCFZL"),
            revenueGrowth: d("TOTALOPERATEREVETZ"), profitGrowth: d("PARENTNETPROFITTZ"),
            eps: d("EPSJB"), bps: d("BPS"),
            revenue: d("TOTALOPERATEREVE"), netProfit: d("PARENTNETPROFIT"),
            netMargin: d("XSJLL")
        )
    }

    /// 港股主要财务指标（东财港股 F10 RPT_HKF10_FN_MAININDICATOR）→ 统一 Fundamentals。
    /// ROE_AVG 是平均净资产收益率（与 A股 ROEJQ 加权口径最接近）；
    /// ROE_YEARLY 为年化值，波动更大，这里以 ROE_AVG 作为主口径。
    public static func parseHkFundamentals(_ data: Data) -> Fundamentals? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = obj["result"] as? [String: Any],
              let arr = result["data"] as? [[String: Any]],
              let row = arr.first else { return nil }
        func d(_ k: String) -> Double? { num(row[k]) }
        let period = row["REPORT_TYPE"] as? String ?? String((row["REPORT_DATE"] as? String ?? "").prefix(10))
        return Fundamentals(
            period: period.isEmpty ? "—" : period,
            roe: d("ROE_AVG"), grossMargin: d("GROSS_PROFIT_RATIO"), debtRatio: d("DEBT_ASSET_RATIO"),
            revenueGrowth: d("OPERATE_INCOME_YOY"), profitGrowth: d("HOLDER_PROFIT_YOY"),
            eps: d("BASIC_EPS"), bps: d("BPS"),
            revenue: d("OPERATE_INCOME"), netProfit: d("HOLDER_PROFIT"),
            netMargin: d("NET_PROFIT_RATIO"))
    }

    /// 解析 Nasdaq financials JSON（年度 frequency=1）为统一 Fundamentals（纯函数，可离线单测）。
    /// 从四张表取：Financial Ratios（毛利率/净利率/ROE）、Balance Sheet（负债率）、
    /// Income Statement（营收两期算增速、净利两期算增速）。
    public static func parseUsFundamentals(_ data: Data) -> Fundamentals? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let d = obj["data"] as? [String: Any] else { return nil }
        func table(_ k: String) -> [String: Any] { d[k] as? [String: Any] ?? [:] }
        func rows(_ k: String) -> [[String: Any]] { table(k)["rows"] as? [[String: Any]] ?? [] }
        func map(_ k: String) -> [String: String] {
            var m: [String: String] = [:]
            for r in rows(k) {
                if let name = r["value1"] as? String { m[name] = r["value2"] as? String ?? "" }
            }
            return m
        }
        // 数值清洗："$478,834,000" → 478834000；"48.78559%" → 48.78559；"-$321,000" → -321000
        func numVal(_ s: String?) -> Double? {
            guard var t = s else { return nil }
            let neg = t.hasPrefix("-")
            if neg { t.removeFirst() }
            t = t.replacingOccurrences(of: "$", with: "").replacingOccurrences(of: "%", with: "")
                .replacingOccurrences(of: ",", with: "")
            guard let v = Double(t.trimmingCharacters(in: .whitespaces)) else { return nil }
            return neg ? -v : v
        }
        let ratios = map("financialRatiosTable")
        let income = map("incomeStatementTable")
        let balance = map("balanceSheetTable")
        let period = (table("incomeStatementTable")["headers"] as? [String: Any])?["value2"] as? String ?? "—"
        let roe = numVal(ratios["After Tax ROE"])
        let gross = numVal(ratios["Gross Margin"])
        let netMargin = numVal(ratios["Profit Margin"])
        let totalLiab = numVal(balance["Total Liabilities"])
        let totalAssets = numVal(balance["Total Assets"])
        let debt = (totalLiab != nil && totalAssets != nil && totalAssets! != 0)
            ? totalLiab! / totalAssets! * 100 : nil
        // 营收/净利同比：用 value2（本期）与 value3（上年同期）
        func growth(_ key: String) -> Double? {
            guard let arr = table("incomeStatementTable")["rows"] as? [[String: Any]] else { return nil }
            for r in arr where (r["value1"] as? String) == key {
                let cur = numVal(r["value2"] as? String), prev = numVal(r["value3"] as? String)
                if let c = cur, let p = prev, p != 0 { return (c - p) / abs(p) * 100 }
            }
            return nil
        }
        return Fundamentals(
            period: "年度 " + period,
            roe: roe, grossMargin: gross, debtRatio: debt,
            revenueGrowth: growth("Total Revenue"), profitGrowth: growth("Net Income"),
            eps: nil, bps: nil,
            revenue: numVal(income["Total Revenue"]), netProfit: numVal(income["Net Income"]),
            netMargin: netMargin)
    }

    // MARK: - ROCE（投入资本回报率，纯函数）
    /// ROCE = EBIT / (总资产 − 流动负债)，源自免费财报接口，非 GuruFocus 专有口径。
    /// ebit 与 capitalEmployed 均为报告期原始值，roce 由二者计算（nil 表示缺字段）。
    public struct RoceResult: Equatable {
        public let period: String
        public let ebit: Double?
        public let totalAssets: Double?
        public let currentLiabilities: Double?
        public let capitalEmployed: Double?
        public let roce: Double?
        public let note: String
        public init(period: String, ebit: Double?, totalAssets: Double?, currentLiabilities: Double?,
                    capitalEmployed: Double?, roce: Double?, note: String) {
            self.period = period; self.ebit = ebit; self.totalAssets = totalAssets
            self.currentLiabilities = currentLiabilities; self.capitalEmployed = capitalEmployed
            self.roce = roce; self.note = note
        }
    }

    /// 统一公式：ROCE = EBIT / (总资产 − 流动负债)。纯函数，便于离线单测。
    public static func computeRoce(ebit: Double?, totalAssets: Double?, currentLiabilities: Double?) -> Double? {
        guard let e = ebit, let a = totalAssets, let l = currentLiabilities else { return nil }
        let capital = a - l
        guard capital > 0 else { return nil }
        return e / capital * 100
    }

    /// A股：营业利润来自利润表 RPT_F10_FINANCE_GINCOME 的 OPERATE_PROFIT（≈EBIT），
    /// 总资产/流动负债来自资产负债表 RPT_F10_FINANCE_GBALANCE。
    public static func parseARoce(income: Data, balance: Data) -> RoceResult? {
        guard let io = try? JSONSerialization.jsonObject(with: income) as? [String: Any],
              let irows = (io["result"] as? [String: Any])?["data"] as? [[String: Any]],
              let irow = irows.first,
              let bo = try? JSONSerialization.jsonObject(with: balance) as? [String: Any],
              let brows = (bo["result"] as? [String: Any])?["data"] as? [[String: Any]],
              let brow = brows.first else { return nil }
        // 两期对齐：优先取与利润表同报告期的资产负债表行
        let period = String((irow["REPORT_DATE"] as? String ?? "").prefix(10))
        let matched = brows.first { String(($0["REPORT_DATE"] as? String ?? "").prefix(10)) == period } ?? brow
        let ebit = num(irow["OPERATE_PROFIT"])
        let assets = num(matched["TOTAL_ASSETS"])
        let liab = num(matched["TOTAL_CURRENT_LIAB"])
        let capital = (assets != nil && liab != nil) ? assets! - liab! : nil
        return RoceResult(period: period, ebit: ebit, totalAssets: assets, currentLiabilities: liab,
                          capitalEmployed: capital, roce: computeRoce(ebit: ebit, totalAssets: assets, currentLiabilities: liab),
                          note: "营业利润(OPERATE_PROFIT) 近似 EBIT；投入资本=总资产−流动负债")
    }

    /// 港股：东财港股 F10 主指标已含 OPERATE_PROFIT / TOTAL_ASSETS，
    /// 流动负债不在主指标里，用总负债×流动负债占比近似（CURRENTDEBT_DEBT 为流动负债率%）。
    public static func parseHkRoce(_ data: Data) -> RoceResult? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let arr = (obj["result"] as? [String: Any])?["data"] as? [[String: Any]],
              let row = arr.first else { return nil }
        let period = String((row["REPORT_DATE"] as? String ?? "").prefix(10))
        let ebit = num(row["OPERATE_PROFIT"])
        let assets = num(row["TOTAL_ASSETS"])
        let totalLiab = num(row["TOTAL_LIABILITIES"])
        let currentRatio = num(row["CURRENTDEBT_DEBT"])   // 流动负债占总负债比例（%）
        let currentLiab = (totalLiab != nil && currentRatio != nil) ? totalLiab! * currentRatio! / 100 : nil
        let capital = (assets != nil && currentLiab != nil) ? assets! - currentLiab! : nil
        return RoceResult(period: period, ebit: ebit, totalAssets: assets, currentLiabilities: currentLiab,
                          capitalEmployed: capital, roce: computeRoce(ebit: ebit, totalAssets: assets, currentLiabilities: currentLiab),
                          note: "港股 F10：流动负债按总负债×流动负债占比估算，口径略粗")
    }

    /// 美股：Nasdaq financials 的 Operating Income = EBIT，Total Assets / Total Current Liabilities 来自资产负债表。
    public static func parseUsRoce(_ data: Data) -> RoceResult? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let d = obj["data"] as? [String: Any] else { return nil }
        func map(_ key: String) -> [String: String] {
            var m: [String: String] = [:]
            for r in (d[key] as? [String: Any])?["rows"] as? [[String: Any]] ?? [] {
                if let name = r["value1"] as? String { m[name] = r["value2"] as? String ?? "" }
            }
            return m
        }
        func clean(_ s: String?) -> Double? {
            guard var t = s else { return nil }
            let neg = t.hasPrefix("-")
            if neg { t.removeFirst() }
            t = t.replacingOccurrences(of: "$", with: "").replacingOccurrences(of: ",", with: "")
                .replacingOccurrences(of: "%", with: "")
            guard let v = Double(t.trimmingCharacters(in: .whitespaces)) else { return nil }
            return neg ? -v : v
        }
        let income = map("incomeStatementTable"), balance = map("balanceSheetTable")
        let ebit = clean(income["Operating Income"])
        let assets = clean(balance["Total Assets"])
        let liab = clean(balance["Total Current Liabilities"])
        let period = ((d["incomeStatementTable"] as? [String: Any])?["headers"] as? [String: Any])?["value2"] as? String ?? "年度"
        let capital = (assets != nil && liab != nil) ? assets! - liab! : nil
        return RoceResult(period: "年度 " + period, ebit: ebit, totalAssets: assets, currentLiabilities: liab,
                          capitalEmployed: capital, roce: computeRoce(ebit: ebit, totalAssets: assets, currentLiabilities: liab),
                          note: "Nasdaq 年报：Operating Income 作 EBIT；投入资本=总资产−流动负债")
    }

    /// 从东财十大流通股东 JSON 提取。
    public static func parseHolders(_ data: Data) -> [HolderRow] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = obj["result"] as? [String: Any],
              let arr = result["data"] as? [[String: Any]] else { return [] }
        // 只取最新报告期（data 已按报告期+排名排序，第一页即最新）
        let endDate = arr.first?["END_DATE"] as? String ?? ""
        let newest = arr.filter { ($0["END_DATE"] as? String ?? "") == endDate }
        return newest.compactMap { row in
            guard let name = row["HOLDER_NAME"] as? String else { return nil }
            let ratio = (row["FREE_HOLDNUM_RATIO"] as? NSNumber)?.doubleValue
                ?? Double(row["FREE_HOLDNUM_RATIO"] as? String ?? "") ?? 0
            let shares = (row["HOLD_NUM"] as? NSNumber)?.doubleValue ?? 0
            return HolderRow(name: name, ratio: ratio, shares: shares, date: String(endDate.prefix(10)))
        }
    }

    /// 从东财港股 F10「主要股东权益」JSON 提取。
    /// 接口：datacenter.eastmoney.com/securities/api/data/v1/get
    /// reportName=RPT_HKF10_EQUITYCHG_HOLDER，字段口径来自港交所权益披露：
    /// TOTAL_SHARES 为权益股数（含间接持股），TOTAL_SHARES_RATIO 为占已发行股本比例。
    public static func parseHkHolders(_ data: Data) -> [HolderRow] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = obj["result"] as? [String: Any],
              let arr = result["data"] as? [[String: Any]] else { return [] }
        let rows: [HolderRow] = arr.compactMap { row in
            guard let name = row["HOLDER_NAME"] as? String, !name.isEmpty else { return nil }
            let date = String((row["REPORT_DATE"] as? String ?? "").prefix(10))
            guard !date.isEmpty else { return nil }
            return HolderRow(
                name: name,
                ratio: num(row["TOTAL_SHARES_RATIO"]) ?? 0,
                shares: num(row["TOTAL_SHARES"]) ?? 0,
                date: date,
                kind: row["EQUITY_TYPE"] as? String,
                identity: row["HOLD_IDENTITY"] as? String)
        }
        // 主要股东优先：持股比例降序，同比例按股数降序。
        return rows.sorted {
            if $0.ratio != $1.ratio { return $0.ratio > $1.ratio }
            return $0.shares > $1.shares
        }
    }

    /// F10 数值字段兼容 NSNumber / String。
    private static func num(_ value: Any?) -> Double? {
        if let v = value as? NSNumber { return v.doubleValue }
        if let v = value as? String { return Double(v) }
        return nil
    }

    /// 从东财机构持仓 JSON 提取每期汇总（用于看变化）。
    public static func parseInstitutions(_ data: Data) -> [InstRow] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = obj["result"] as? [String: Any],
              let arr = result["data"] as? [[String: Any]] else { return [] }
        return arr.compactMap { row in
            let date = String((row["REPORT_DATE"] as? String ?? "").prefix(10))
            guard !date.isEmpty else { return nil }
            let num = (row["TOTAL_ORG_NUM"] as? NSNumber)?.intValue
                ?? Int(row["TOTAL_ORG_NUM"] as? String ?? "") ?? 0
            let ratio = (row["TOTAL_SHARES_RATIO"] as? NSNumber)?.doubleValue
                ?? Double(row["TOTAL_SHARES_RATIO"] as? String ?? "") ?? 0
            return InstRow(date: date, orgCount: num, ratio: ratio)
        }
    }

    /// 解析 Nasdaq institutional-holdings JSON 为美股机构持股结构（纯函数，可离线单测）。
    public static func parseUsHolders(_ data: Data, ticker: String) -> UsHolderSummary? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let d = obj["data"] as? [String: Any] else { return nil }
        let summary = d["ownershipSummary"] as? [String: Any] ?? [:]
        func val(_ key: String) -> String {
            ((summary[key] as? [String: Any])?["value"] as? String) ?? "—"
        }
        func pair(_ section: String, row idx: Int) -> (holders: String, shares: String) {
            let rows = (d[section] as? [String: Any])?["rows"] as? [[String: Any]] ?? []
            guard idx < rows.count else { return ("—", "—") }
            let r = rows[idx]
            return (r["holders"] as? String ?? "—", r["shares"] as? String ?? "—")
        }
        let pct = val("SharesOutstandingPCT")
        guard pct != "—" || !summary.isEmpty else { return nil }
        return UsHolderSummary(
            ticker: ticker,
            institutionalPct: pct,
            totalValue: val("TotalHoldingsValue"),
            totalHolders: pair("activePositions", row: 3).holders,
            increased: pair("activePositions", row: 0),
            decreased: pair("activePositions", row: 1),
            held: pair("activePositions", row: 2),
            newPos: pair("newSoldOutPositions", row: 0),
            soldOut: pair("newSoldOutPositions", row: 1)
        )
    }

    // MARK: - 数据模型
    public struct Fundamentals {
        public let period: String
        public let roe: Double?, grossMargin: Double?, debtRatio: Double?
        public let revenueGrowth: Double?, profitGrowth: Double?
        public let eps: Double?, bps: Double?
        public let revenue: Double?, netProfit: Double?, netMargin: Double?
    }
    public struct HolderRow {
        public let name: String, ratio: Double, shares: Double, date: String
        /// 港股口径：权益类别（股东 / 董事）、权益性质（实益拥有人 / 受控制企业权益…）
        public let kind: String?, identity: String?
        public init(name: String, ratio: Double, shares: Double, date: String,
                    kind: String? = nil, identity: String? = nil) {
            self.name = name; self.ratio = ratio; self.shares = shares; self.date = date
            self.kind = kind; self.identity = identity
        }
    }
    public struct InstRow {
        public let date: String, orgCount: Int, ratio: Double
    }

    /// 美股机构持股结构（Nasdaq 官方汇总口径，与 A/H 股具名股东口径不同）。
    public struct UsHolderSummary {
        public let ticker: String
        public let institutionalPct: String      // 机构持股占比，如 "76.83%"
        public let totalValue: String            // 持仓总市值，如 "$3,824,645"（百万美元）
        public let totalHolders: String          // 机构持仓者数量，如 "6,522"
        public let increased: (holders: String, shares: String)
        public let decreased: (holders: String, shares: String)
        public let held: (holders: String, shares: String)
        public let newPos: (holders: String, shares: String)
        public let soldOut: (holders: String, shares: String)
    }

    // MARK: - 网络层
    private static let base = "https://datacenter.eastmoney.com/securities/api/data/v1/get"
    private static let ua = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36"

    private static func fetch(_ query: String) async -> Data? {
        guard let url = URL(string: base + "?" + query) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("https://emweb.securities.eastmoney.com/", forHTTPHeaderField: "Referer")
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return data
        } catch { return nil }
    }

    /// Nasdaq 官方 API（美股股东/行情）：与东财不同源，独立请求头。
    private static func fetchNasdaq(_ path: String) async -> Data? {
        guard let url = URL(string: "https://api.nasdaq.com/api/" + path) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue(ua + " Chrome/122 Safari/537.36", forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("https://www.nasdaq.com", forHTTPHeaderField: "Origin")
        req.setValue("https://www.nasdaq.com/", forHTTPHeaderField: "Referer")
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return data
        } catch { return nil }
    }

    private static func filter(_ code: String) -> String {
        // secucode 形如 600036.SH：点号必须保留字面量（.alphanumerics 会把它编码成 %2E，
        // 东财接口不认）。这里码点来自内部转换、只含数字/字母/点，直接拼接安全。
        return "filter=(SECUCODE%3D%22\(code)%22)"
    }

    /// A 股十大股东过滤式：只取最新报告期，避免混入多期历史。
    public static func aHolderLatestFilter(_ code: String) -> String {
        "filter=(SECUCODE%3D%22\(code)%22)(IS_MAX_REPORTDATE%3D%221%22)"
    }

    /// 港股 F10 主查询过滤式：只取最新报告期（与东财港股 F10 页面 JS 一致）。
    /// 形如 (SECUCODE="00700.HK")(@REPORT_DATE=max(SECUCODE="00700.HK"))
    public static func hkFilter(_ code: String) -> String {
        let sc = "SECUCODE%3D%22\(code)%22"
        return "filter=(\(sc))(%40REPORT_DATE%3Dmax(\(sc)))"
    }

    public static func fundamentals(_ internalCode: String) async -> Fundamentals? {
        // 美股走 Nasdaq financials（东财 F10 不覆盖美股）。
        if usTicker(internalCode) != nil,
           let data = await fetchNasdaq("company/\(usTicker(internalCode)!)/financials?frequency=1") {
            return parseUsFundamentals(data)
        }
        guard let sc = secucode(internalCode) else { return nil }
        // 港股走港股 F10 主要指标；A股沿用沪深 F10 报表。
        if sc.hasSuffix(".HK") {
            let hk = "reportName=RPT_HKF10_FN_MAININDICATOR&columns=ALL&" + filter(sc)
                + "&pageNumber=1&pageSize=1&sortTypes=-1&sortColumns=REPORT_DATE&source=SECURITIES&client=APP"
            guard let data = await fetch(hk) else { return nil }
            return parseHkFundamentals(data)
        }
        let q = "reportName=RPT_F10_FINANCE_MAINFINADATA&columns=ALL&" + filter(sc)
            + "&pageNumber=1&pageSize=2&sortTypes=-1&sortColumns=REPORT_DATE&source=HSF10&client=PC"
        guard let data = await fetch(q) else { return nil }
        return parseFundamentals(data)
    }

    /// ROCE：按市场分流取数并计算（免费源，无 token 依赖）。
    /// A股需两张报表（利润表 + 资产负债表），港股用主指标，美股用 Nasdaq financials。
    public static func roce(_ internalCode: String) async -> RoceResult? {
        if let ticker = usTicker(internalCode) {
            guard let data = await fetchNasdaq("company/\(ticker)/financials?frequency=1") else { return nil }
            return parseUsRoce(data)
        }
        guard let sc = secucode(internalCode) else { return nil }
        let tail = "&pageNumber=1&pageSize=1&sortTypes=-1&sortColumns=REPORT_DATE&source=HSF10&client=PC"
        if sc.hasSuffix(".HK") {
            let hk = "reportName=RPT_HKF10_FN_MAININDICATOR&columns=ALL&" + filter(sc) + tail
            guard let data = await fetch(hk) else { return nil }
            return parseHkRoce(data)
        }
        let income = "reportName=RPT_F10_FINANCE_GINCOME&columns=ALL&" + filter(sc) + tail
        let balance = "reportName=RPT_F10_FINANCE_GBALANCE&columns=ALL&" + filter(sc) + tail
        async let idata = fetch(income)
        async let bdata = fetch(balance)
        guard let i = await idata, let b = await bdata else { return nil }
        return parseARoce(income: i, balance: b)
    }

    public static func holders(_ internalCode: String) async -> [HolderRow] {
        guard let sc = secucode(internalCode) else { return [] }
        if sc.hasSuffix(".HK") { return await hkHolders(sc) }
        // 只取最新报告期：接口默认会混入多期历史（HOLDER_RANK 全为 1），
        // 限定 IS_MAX_REPORTDATE=1 后返回单一报告期的完整十大股东。
        let maxFilter = CliRemoteFetcher.aHolderLatestFilter(sc)
        let base = "reportName=RPT_F10_EH_FREEHOLDERS&columns=ALL&"
        let tail = "&pageNumber=1&pageSize=10&sortTypes=1&sortColumns=HOLDER_RANK&source=HSF10&client=PC"
        if let data = await fetch(base + maxFilter + tail) {
            let rows = parseHolders(data)
            if !rows.isEmpty { return rows }
        }
        // 兜底：字段变更导致限定式失效时回退到原始查询。
        guard let data = await fetch(base + filter(sc) + tail) else { return [] }
        return parseHolders(data)
    }

    /// 美股机构持股结构（Nasdaq 官方 API）。与 A/H 股具名股东口径不同，独立返回。
    public static func usHolders(_ internalCode: String) async -> UsHolderSummary? {
        guard let ticker = usTicker(internalCode) else { return nil }
        guard let data = await fetchNasdaq("company/\(ticker)/institutional-holdings?limit=10") else { return nil }
        return parseUsHolders(data, ticker: ticker)
    }

    /// 港股股东权益：先用东财港股 F10 的最新报告期表达式；若表达式失效，
    /// 退化为全量按报告期倒序并本地筛最新一期，避免整条命令因接口细节变动而失效。
    private static func hkHolders(_ sc: String) async -> [HolderRow] {
        let cols = "SECURITY_CODE,SECUCODE,ORG_CODE,NOTICE_DATE,REPORT_DATE,HOLDER_NAME,"
            + "TOTAL_SHARES,TOTAL_SHARES_RATIO,DIRECT_SHARES,SHARES_CHG_RATIO,"
            + "SHARES_TYPE,EQUITY_TYPE,HOLD_IDENTITY,IS_ZJ"
        let common = "reportName=RPT_HKF10_EQUITYCHG_HOLDER&columns=\(cols)"
            + "&pageNumber=1&pageSize=100&source=SECURITIES&client=APP"
        let primary = common + "&" + hkFilter(sc)
            + "&sortTypes=-1,-1&sortColumns=EQUITY_TYPE,TOTAL_SHARES"
        if let data = await fetch(primary) {
            let rows = parseHkHolders(data)
            if !rows.isEmpty { return rows }
        }
        let fallback = common + "&" + filter(sc)
            + "&sortTypes=-1&sortColumns=REPORT_DATE"
        guard let data = await fetch(fallback) else { return [] }
        let rows = parseHkHolders(data)
        guard let latest = rows.first?.date else { return [] }
        return rows.filter { $0.date == latest }
    }

    public static func institutions(_ internalCode: String) async -> [InstRow] {
        guard let sc = secucode(internalCode) else { return [] }
        let q = "reportName=RPT_F10_MAIN_ORGHOLD&columns=ALL&" + filter(sc)
            + "&pageNumber=1&pageSize=8&source=HSF10&client=PC"
        guard let data = await fetch(q) else { return [] }
        return parseInstitutions(data)
    }
}

// MARK: - 输出格式化（纯函数，便于测试）
public enum CliRemoteFormat {
    static func pct(_ v: Double?) -> String { v.map { String(format: "%+.2f%%", $0) } ?? "—" }
    static func val(_ v: Double?, _ d: Int = 2) -> String { v.map { String(format: "%.\(d)f", $0) } ?? "—" }

    public static func fundamentals(_ f: CliRemoteFetcher.Fundamentals, name: String, isHK: Bool = false) -> [CliLine] {
        [
            CliLine("\(name)  关键财务 · \(f.period)", .header),
            CliLine("ROE(\(isHK ? "平均" : "加权"))   \(pct(f.roe))", .accent),
            CliLine("毛利率       \(pct(f.grossMargin))", .normal),
            CliLine("净利率       \(pct(f.netMargin))", .normal),
            CliLine("资产负债率   \(pct(f.debtRatio))", .normal),
            CliLine("营收增速     \(pct(f.revenueGrowth))", f.revenueGrowth ?? 0 >= 0 ? .up : .down),
            CliLine("净利增速     \(pct(f.profitGrowth))", f.profitGrowth ?? 0 >= 0 ? .up : .down),
            CliLine("EPS \(val(f.eps))   BPS \(val(f.bps))", .dim),
        ]
    }

    /// ROE 输出；derived 为 PB/PE 推导结果的交叉验证文本（有行情快照时传入）。
    public static func roe(_ f: CliRemoteFetcher.Fundamentals, name: String,
                           derived: String? = nil, isHK: Bool = false,
                           marketNote: String? = nil) -> [CliLine] {
        var lines: [CliLine] = [
            CliLine("\(name)  ROE · \(f.period)", .header),
            CliLine("\(isHK ? "平均" : "加权")净资产收益率  \(pct(f.roe))", .accent),
        ]
        if let derived { lines.append(CliLine("PB/PE 推导交叉验证  \(derived)", .dim)) }
        lines.append(CliLine(marketNote ?? (isHK ? "港股口径 ROE_AVG；推导值仅作交叉参考" : "上证口径 ROEJQ"), .dim))
        return lines
    }

    /// ROCE 输出：主值为计算得到的 ROCE%，同时展示分子分母便于核对。
    public static func roce(_ r: CliRemoteFetcher.RoceResult, name: String) -> [CliLine] {
        guard let v = r.roce else {
            return [CliLine("✗ \(name) ROCE 计算失败：财报字段缺失", .error),
                    CliLine("报告期 \(r.period) · \(r.note)", .dim)]
        }
        func yi(_ x: Double?) -> String {
            guard let x else { return "—" }
            return String(format: "%.2f亿", x / 1e8)
        }
        return [
            CliLine("\(name)  ROCE · \(r.period)", .header),
            CliLine("投入资本回报率  \(pct(v))", .accent),
            CliLine("EBIT \(yi(r.ebit))  /  投入资本 \(yi(r.capitalEmployed))", .normal),
            CliLine("  总资产 \(yi(r.totalAssets)) − 流动负债 \(yi(r.currentLiabilities))", .dim),
            CliLine(r.note, .dim),
        ]
    }

    /// 行情快照 PB/PE 推导 ROE（PB/PE = E/B）。数据源标注由 CliResult.source 统一追加。
    public static func derivedRoe(name: String, pe: Double, pb: Double, time: String?) -> [CliLine] {
        let roe = pb / pe * 100
        var lines: [CliLine] = [
            CliLine("\(name)  ROE（PB/PE 推导）", .header),
            CliLine("ROE ≈ PB / PE = \(val(pb)) / \(val(pe)) = \(String(format: "%.2f%%", roe))", .accent),
            CliLine("推导口径：PB = P/B，PE = P/E，故 PB/PE ≈ E/B（净资产收益率）", .dim),
        ]
        if let time, !time.isEmpty { lines.append(CliLine("行情快照时间  \(time)", .dim)) }
        lines.append(CliLine("推导值受 PE 口径（TTM/静态）影响，年报加权 ROE 以 F10 为准", .dim))
        return lines
    }

    public static func holders(_ rows: [CliRemoteFetcher.HolderRow], name: String, topOnly: Bool) -> [CliLine] {
        guard !rows.isEmpty else { return [CliLine("✗ 未获取到股东数据（A股 F10 / 港股主要股东均不可用）", .error)] }
        // 港股无「十大流通股东」口径：以港交所权益披露的股东权益为准，附权益类别与性质。
        let isHK = rows.first?.kind != nil
        let title = isHK ? "主要股东权益" : (topOnly ? "十大流通股东" : "股东结构")
        var lines: [CliLine] = [CliLine("\(name)  \(title) · \(rows.first?.date ?? "")", .header)]
        for (i, r) in rows.prefix(topOnly ? 10 : 5).enumerated() {
            let shares = r.shares >= 1e8 ? String(format: "%.2f亿股", r.shares / 1e8) : String(format: "%.0f万股", r.shares / 1e4)
            var detail = ""
            var ratioText = String(format: "%.2f%%", r.ratio)
            if isHK {
                let tags = [r.kind, r.identity].compactMap { $0 }.joined(separator: "·")
                if !tags.isEmpty { detail = " 〔\(tags)〕" }
                // 港股董事小权益常低于 0.01%，两位小数会显示成 0.00%，保留四位更可读。
                if r.ratio > 0 && r.ratio < 0.01 { ratioText = String(format: "%.4f%%", r.ratio) }
            }
            lines.append(CliLine(String(format: "%2d. %@  %@  %@%@", i + 1, r.name as NSString,
                                        ratioText as NSString,
                                        shares as NSString, detail as NSString), .normal))
        }
        return lines
    }

    /// 美股机构持股结构格式化（Nasdaq 汇总口径，非具名十大股东）。
    public static func usHolders(_ s: CliRemoteFetcher.UsHolderSummary, name: String) -> [CliLine] {
        let lines: [CliLine] = [
            CliLine("\(name)  机构持股结构 · \(s.ticker)", .header),
            CliLine("机构持股占比   \(s.institutionalPct)", .accent),
            CliLine("机构持股总市值 \(s.totalValue) 百万美元", .normal),
            CliLine("机构持仓者     \(s.totalHolders) 家", .normal),
            CliLine("", .dim),
            CliLine("持仓变化（家数 / 股数）", .header),
            CliLine("  增持  \(s.increased.holders) / \(s.increased.shares)", .up),
            CliLine("  减持  \(s.decreased.holders) / \(s.decreased.shares)", .down),
            CliLine("  维持  \(s.held.holders) / \(s.held.shares)", .normal),
            CliLine("  新建  \(s.newPos.holders) / \(s.newPos.shares)", .normal),
            CliLine("  清仓  \(s.soldOut.holders) / \(s.soldOut.shares)", .normal),
        ]
        return lines
    }

    public static func institutions(_ rows: [CliRemoteFetcher.InstRow], name: String) -> [CliLine] {
        guard !rows.isEmpty else { return [CliLine("✗ 未获取到机构持仓数据", .error)] }
        var lines: [CliLine] = [CliLine("\(name)  机构持仓变化", .header)]
        lines.append(CliLine("  报告期      机构数   持股占比", .dim))
        for r in rows {
            lines.append(CliLine(String(format: "%@  %4d家   %@", r.date as NSString,
                                        r.orgCount, String(format: "%.2f%%", r.ratio) as NSString), .normal))
        }
        if rows.count >= 2 {
            let diff = rows[0].ratio - rows[1].ratio
            lines.append(CliLine("最新期持股占比较上期 \(String(format: "%+.2f", diff))pct", diff >= 0 ? .up : .down))
        }
        return lines
    }

    public static func unsupported(_ name: String) -> [CliLine] {
        [CliLine("✗ 未获取到「\(name)」的该项数据（F10 未覆盖或网络不可用）", .error),
         CliLine("  可试 q/val/pe/mc/kline/ta/news；港股财务若接口失败，ro 会自动用 PB/PE 推导", .dim)]
    }
}
