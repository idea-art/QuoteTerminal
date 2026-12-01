import Foundation

/// 本地命令执行器：只依赖 BridgeStore 的现成数据，同步返回，零网络。
/// 覆盖 q / pe / mc / val(本地部分) / news / watch / kline / ta。
public enum CliLocalExecutor {

    /// 把用户输入的符号解析为 store 内的标准代码。
    /// 支持：完整代码（hk00700）、裸代码（00700→hk00700）、名称（腾讯→hk00700）。
    public static func resolve(_ symbol: String, store: BridgeStore) -> String? {
        let raw = symbol.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty { return nil }
        let lower = raw.lowercased()

        // 1) 精确匹配 watchlist 代码
        if store.watchlist.contains(where: { $0.code.lowercased() == lower }) {
            return store.watchlist.first { $0.code.lowercased() == lower }?.code
        }
        // 2) 名称模糊匹配（腾讯 / 招行 / 紫金 / 茅台…）
        if let hit = store.watchlist.first(where: {
            $0.name.contains(raw) || raw.contains($0.name)
        }) { return hit.code }

        // 3) 用 SymbolSearch 归一后，尝试补市场前缀
        let norm = SymbolSearch.normalize(raw)
        if store.quote(norm) != nil || store.hasData(norm) { return norm }
        // 裸数字代码（v3.04：支持任意未入自选的标的）——按位数/前缀推断市场：
        // 港股 4/5 位（02015→hk02015、0700→hk00700）、A股 6 位（600036→sh600036、
        // 000001→sz000001）。先找已有数据，找不到也返回推断码供上层登记隐藏缓存组。
        if raw.allSatisfy({ $0.isNumber }) {
            let candidates: [String]
            if raw.count == 4 || raw.count == 5 {
                candidates = ["hk" + String(repeating: "0", count: max(0, 5 - raw.count)) + raw]
            } else if raw.count == 6 {
                if raw.hasPrefix("6") || raw.hasPrefix("9") {
                    candidates = ["sh" + raw, "sz" + raw]
                } else if raw.hasPrefix("0") || raw.hasPrefix("3") {
                    candidates = ["sz" + raw, "sh" + raw]
                } else {
                    candidates = ["sh" + raw, "sz" + raw, "hk" + raw]
                }
            } else {
                candidates = ["sh" + raw, "sz" + raw, "hk" + raw]
            }
            for c in candidates {
                if store.isKnownCode(c) || store.quote(c) != nil || store.hasData(c) { return c }
            }
            return candidates.first ?? norm
        }
        // v3.15 防线：中文名（如「小鹏」）在名称匹配失败后会被 SymbolSearch.normalize
        // 原样返回，若当代码登记进隐藏缓存组，Python 刷新器构造 URL 时 ASCII 编码失败，
        // 整轮刷新中断、全部行情停在昨天。合法内部码恒为 ASCII 小写字母/数字，
        // 这里直接拒绝非规范码，让上层走「未找到」分支而非写入污染。
        guard Self.isPlausibleCode(norm) else { return nil }
        return norm  // 交给上层：可能仍无数据，但至少是规范码
    }

    /// 合法 App 内部代码：仅含 ASCII 小写字母 / 数字（hk00700 / usant / cmau9999 等）。
    /// 中文名、带空格或其它符号一律视为非法，禁止进入代码通道。
    public static func isPlausibleCode(_ s: String) -> Bool {
        guard !s.isEmpty else { return false }
        return s.unicodeScalars.allSatisfy {
            ($0.value >= 97 && $0.value <= 122) || ($0.value >= 48 && $0.value <= 57)
        }
    }

    // MARK: - 格式化助手
    static func num(_ v: Double, _ digits: Int = 2) -> String {
        String(format: "%.\(digits)f", v)
    }
    static func capText(_ v: Double) -> String {
        // market_cap 单位：A股为亿元，港股也为亿（港元），这里按原值展示
        if v >= 10000 { return num(v / 10000, 2) + "万亿" }
        return num(v, 2) + "亿"
    }
    static func volumeText(_ v: Double?) -> String {
        guard let v else { return "-" }
        if v >= 1e8 { return num(v / 1e8, 2) + "亿" }
        if v >= 1e4 { return num(v / 1e4, 2) + "万" }
        return num(v, 0)
    }

    static func noData(_ code: String) -> CliResult {
        CliResult(lines: [CliLine("✗ 未找到「\(code)」的行情数据，请先加入自选或检查代码", .error)], command: code)
    }

    // MARK: - 命令实现

    public static func quote(_ symbol: String, store: BridgeStore) -> CliResult {
        guard let code = resolve(symbol, store: store),
              let q = store.quote(code) ?? store.displayQuote(code)?.quote else {
            return noData(symbol)
        }
        let chg = q.change ?? (q.price - q.prev_close)
        let sign = chg >= 0 ? "+" : ""
        let style: CliLineStyle = chg >= 0 ? .up : .down
        return CliResult(lines: [
            CliLine("\(q.name)  \(code.uppercased())", .header),
            CliLine("现价   \(num(q.price))    \(sign + num(chg))  \(sign + num(q.change_percent))%", style),
            CliLine("今开 \(num(q.open))  昨收 \(num(q.prev_close))  最高 \(num(q.high))  最低 \(num(q.low))", .dim),
            CliLine("成交  量 \(volumeText(q.volume))  额 \(volumeText(q.amount))  换手 \(num(q.turnover_rate))%", .dim),
            CliLine("估值  PE \(num(q.pe_ratio))  PB \(num(q.pb_ratio))  市值 \(capText(q.market_cap))", .accent),
            CliLine(q.time.map { "时间  \($0)" } ?? "", .dim),
        ].filter { !$0.text.isEmpty }, command: symbol, source: CliSource.quote)
    }

    public static func pe(_ symbol: String, mode: CliCommand.PeMode, store: BridgeStore) -> CliResult {
        guard let code = resolve(symbol, store: store),
              let q = store.quote(code) ?? store.displayQuote(code)?.quote else {
            return noData(symbol)
        }
        let tag = mode == .ttm ? "（TTM）" : (mode == .static ? "（静态）" : "")
        return CliResult(lines: [
            CliLine("\(q.name)  市盈率\(tag)", .header),
            CliLine("PE  \(num(q.pe_ratio))", .accent),
            CliLine("PB  \(num(q.pb_ratio))   市值 \(capText(q.market_cap))", .dim),
            CliLine("注：本地快照 PE 为行情源口径；--ttm/--static 精确口径见东财 F10（fa 命令）", .dim),
        ], command: symbol, source: CliSource.quote)
    }

    public static func marketCap(_ symbol: String, store: BridgeStore) -> CliResult {
        guard let code = resolve(symbol, store: store),
              let q = store.quote(code) ?? store.displayQuote(code)?.quote else {
            return noData(symbol)
        }
        return CliResult(lines: [
            CliLine("\(q.name)  市值", .header),
            CliLine(capText(q.market_cap) + "（行情源口径）", .accent),
            CliLine("PE \(num(q.pe_ratio))  PB \(num(q.pb_ratio))", .dim),
        ], command: symbol, source: CliSource.quote)
    }

    /// 估值：本地 PE/PB/市值，PS/EV 标注需 F10（由上层远程命令补齐或提示）
    public static func valuation(_ symbol: String, store: BridgeStore) -> CliResult {
        guard let code = resolve(symbol, store: store),
              let q = store.quote(code) ?? store.displayQuote(code)?.quote else {
            return noData(symbol)
        }
        return CliResult(lines: [
            CliLine("\(q.name)  估值快照", .header),
            CliLine("PE      \(num(q.pe_ratio))", .accent),
            CliLine("PB      \(num(q.pb_ratio))", .accent),
            CliLine("市值    \(capText(q.market_cap))", .accent),
            CliLine("PS / EV 按 F10 财务口径计算 → 见 fa（含营收/净债务原始数据）", .dim),
        ], command: symbol, source: CliSource.quote)
    }

    public static func news(_ symbol: String, store: BridgeStore, limit: Int = 8) -> CliResult {
        guard let code = resolve(symbol, store: store) else { return noData(symbol) }
        let items = store.news(code)
        guard !items.isEmpty else {
            return CliResult(lines: [CliLine("✗ 「\(code.uppercased())」暂无新闻", .error)], command: symbol)
        }
        var lines: [CliLine] = [CliLine("\(code.uppercased())  新闻（最近 \(min(limit, items.count)) 条）", .header)]
        for it in items.prefix(limit) {
            // 标题携带 NewsItem，UI 层点击后直接复用 NewsReaderWindowManager。
            lines.append(CliLine("• \(it.title)", .normal, news: it))
            lines.append(CliLine("  \(it.time)  \(it.src)", .dim))
        }
        lines.append(CliLine("点击新闻标题可打开原文窗口", .dim))
        return CliResult(lines: lines, command: symbol, source: CliSource.news)
    }

    public static func watch(store: BridgeStore) -> CliResult {
        let items = store.watchlist
        guard !items.isEmpty else {
            return CliResult(lines: [CliLine("自选列表为空", .dim)], command: "watch")
        }
        var lines: [CliLine] = [CliLine("自选股总览（\(items.count) 只）", .header)]
        for it in items {
            if let q = store.quote(it.code) ?? store.displayQuote(it.code)?.quote {
                let chg = q.change ?? (q.price - q.prev_close)
                let sign = chg >= 0 ? "+" : ""
                lines.append(CliLine(
                    String(format: "%-10@ %9@  %@%@@  %@@",
                           it.code.uppercased() as NSString,
                           num(q.price) as NSString,
                           sign as NSString,
                           num(q.change_percent) as NSString,
                           "%" as NSString,
                           it.name as NSString),
                    chg >= 0 ? .up : .down))
            } else {
                lines.append(CliLine(String(format: "%-10@  —  \(it.name)", it.code.uppercased() as NSString), .dim))
            }
        }
        return CliResult(lines: lines, command: "watch", source: CliSource.quote)
    }

    public static func kline(_ symbol: String, period: String, limit: Int, store: BridgeStore) -> CliResult {
        guard let code = resolve(symbol, store: store) else { return noData(symbol) }
        let bp: BarPeriod
        switch period {
        case "week", "w": bp = .week
        case "month", "m": bp = .month
        case "quarter", "q": bp = .quarter
        case "year", "y": bp = .year
        default: bp = .day
        }
        let all = store.bars(code, period: bp)
        guard !all.isEmpty else { return noData(symbol) }
        let bars = Array(all.suffix(limit))
        var lines: [CliLine] = [CliLine("\(code.uppercased())  \(bp.rawValue)  最近 \(bars.count) 根", .header)]
        lines.append(CliLine("  日期         开盘     收盘     最高     最低      成交量", .dim))
        for b in bars {
            let line = String(format: "%@  %@  %@  %@  %@  %@",
                              b.date as NSString, num(b.open) as NSString, num(b.close) as NSString,
                              num(b.high) as NSString, num(b.low) as NSString,
                              volumeText(Double(b.volume)) as NSString)
            lines.append(CliLine(line, .normal))
        }
        return CliResult(lines: lines, command: symbol, source: CliSource.quote)
    }

    public static func technical(_ symbol: String, store: BridgeStore) -> CliResult {
        guard let code = resolve(symbol, store: store) else { return noData(symbol) }
        let bars = store.bars(code)
        guard bars.count >= 30 else { return noData(symbol) }
        let closes = bars.map { $0.close }
        let last = bars.count - 1
        var lines: [CliLine] = [CliLine("\(code.uppercased())  技术指标（基于 \(bars.count) 根日K）", .header)]

        // MA
        let ma = { (n: Int) -> String in
            guard last >= n - 1 else { return "-" }
            let avg = closes[(last - n + 1)...last].reduce(0, +) / Double(n)
            return num(avg)
        }
        lines.append(CliLine("MA    MA5 \(ma(5))  MA10 \(ma(10))  MA20 \(ma(20))  MA60 \(ma(60))", .accent))

        // MACD
        let macd = Indicators.macd(closes: closes)
        let mv = macd[last]
        let dif = mv?.dif ?? 0, dea = mv?.dea ?? 0, hist = mv?.hist ?? 0
        lines.append(CliLine("MACD  DIF \(num(dif))  DEA \(num(dea))  柱 \(num(hist))  \(hist >= 0 ? "红柱/多头" : "绿柱/空头")", hist >= 0 ? .up : .down))

        // KDJ
        let kdj = Indicators.kdj(highs: bars.map { $0.high }, lows: bars.map { $0.low }, closes: closes)
        let kv = kdj[last]
        lines.append(CliLine("KDJ   K \(num(kv?.k ?? 0))  D \(num(kv?.d ?? 0))  J \(num(kv?.j ?? 0))", .accent))

        // RSI
        let rsi = Indicators.rsi(closes: closes)
        lines.append(CliLine("RSI(14)  \(num(rsi[last] ?? 0))  \(rsiLastText(rsi[last] ?? 0))", .normal))
        return CliResult(lines: lines, command: symbol, source: CliSource.quote)
    }

    /// 港股 ro 的本地兜底：F10 不可用时用行情快照 PB/PE 推导 ROE（零网络）。
    public static func derivedRoe(_ symbol: String, store: BridgeStore) -> CliResult {
        guard let code = resolve(symbol, store: store),
              let q = store.quote(code) ?? store.displayQuote(code)?.quote else {
            return noData(symbol)
        }
        guard q.pe_ratio > 0, q.pb_ratio > 0 else {
            return CliResult(lines: [
                CliLine("✗ 「\(q.name)」行情快照缺少有效 PE/PB，无法推导 ROE", .error),
                CliLine("  可稍后重试或查看 F10 加权 ROE（fa 命令）", .dim),
            ], command: symbol)
        }
        return CliResult(
            lines: CliRemoteFormat.derivedRoe(name: q.name, pe: q.pe_ratio, pb: q.pb_ratio, time: q.time),
            command: symbol, source: CliSource.derivedRoe)
    }

    private static func rsiLastText(_ v: Double) -> String {
        if v >= 70 { return "超买区" }
        if v <= 30 { return "超卖区" }
        return "中性"
    }
}
