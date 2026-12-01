import Foundation

/// v2.77 CLI 基本面输出：优先使用 StockAnalysis 本地缓存的**常用字段**。
///
/// 设计原则：
/// - 只展示日常看盘真正会扫的 7 组字段，不把缓存里的 108 项全倒给终端；
/// - 每个字段的中文短标签来自本地词汇表，CLI 不联网、不翻译；
/// - 纯函数，输入 Snapshot 输出 CliLine，便于 CoreSmoke 离线断言；
/// - 数值按语义着色：52 周涨跌 / 目标价空间遵循红涨绿跌。
public enum CliFundamentalsFormat {

    public static let cacheTag = "StockAnalysis 本地缓存"

    /// 统一来源文案（CLI 面板在末行追加「数据源：…」）。
    public static func source(_ fetchedAt: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        f.locale = Locale(identifier: "zh_CN")
        return "\(cacheTag) · stockanalysis.com/statistics（更新于 \(f.string(from: fetchedAt))）"
    }

    // MARK: - 常用字段分组（顺序即输出顺序）

    private struct Row { let label: String; let ids: [String] }

    private static let rows: [Row] = [
        .init(label: "估值", ids: ["marketcap", "pe", "peForward", "pb", "ps", "evEbitda"]),
        .init(label: "盈利", ids: ["roe", "roce", "roic", "grossMargin", "profitMargin", "operatingMargin"]),
        .init(label: "成长", ids: ["revenue3y", "eps3y"]),
        .init(label: "财务", ids: ["currentRatio", "debtEquity", "interestCoverage", "zScore", "fScore"]),
        .init(label: "回报", ids: ["fcf", "dividendYield", "payoutRatio"]),
        .init(label: "分析师", ids: ["analystRatings", "priceTarget", "priceTargetChange"]),
        .init(label: "股价", ids: ["ch1y"]),
    ]

    /// CLI 短标签（比原生词汇表的全名更适合窄终端）。
    private static let shortLabel: [String: String] = [
        "marketcap": "市值", "pe": "PE", "peForward": "预测PE", "pb": "PB", "ps": "PS",
        "evEbitda": "EV/EBITDA", "evSales": "EV/营收",
        "roe": "ROE", "roce": "ROCE", "roic": "ROIC",
        "grossMargin": "毛利率", "profitMargin": "净利率", "operatingMargin": "营业利润率",
        "revenue3y": "营收增速(3Y预)", "eps3y": "EPS增速(3Y预)",
        "currentRatio": "流动比率", "debtEquity": "负债权益比", "interestCoverage": "利息保障",
        "zScore": "Altman Z", "altmanZ": "Altman Z", "fScore": "Piotroski F", "piotroskiF": "Piotroski F",
        "fcf": "自由现金流", "dividendYield": "股息率", "payoutRatio": "派息率",
        "analystRatings": "评级", "priceTarget": "目标价", "priceTargetChange": "目标空间",
        "ch1y": "52周涨跌",
    ]

    /// 同义字段去重：站点不同版本可能用 zScore/altmanZ、fScore/piotroskiF。
    private static let aliases: [String: [String]] = [
        "zScore": ["zScore", "altmanZ"],
        "fScore": ["fScore", "piotroskiF"],
    ]

    // MARK: - 公开格式化

    /// fa 主输出：7 组常用字段。
    public static func fundamentals(_ snap: FundamentalsData.Snapshot, name: String) -> [CliLine] {
        var lines: [CliLine] = [
            CliLine("\(name)  基本面概览 · \(cacheTag)", .header),
        ]
        for row in rows {
            var parts: [String] = []
            var hasSignedValue = false
            for id in row.ids {
                guard let raw = value(snap, id) else { continue }
                let label = shortLabel[id] ?? FundamentalsData.chinese[id] ?? id
                let shown = (id == "analystRatings") ? FundamentalsData.localizedValue(raw) : raw
                parts.append("\(label) \(shown)")
                if id == "ch1y" || id == "priceTargetChange" { hasSignedValue = true }
            }
            guard !parts.isEmpty else { continue }
            let style: CliLineStyle = hasSignedValue ? signedStyle(parts.last ?? "") : .normal
            lines.append(CliLine("\(pad(row.label, 8))\(parts.joined(separator: "  ·  "))", style))
        }
        lines.append(CliLine("更新于 \(dateText(snap.fetchedAt)) · 共 \(snap.fields.count) 项字段，完整数据见右键「基本面」窗口", .dim))
        return lines
    }

    /// roe 命令的缓存输出：主值直接来自缓存，PB/PE 推导保留为交叉验证。
    public static func roe(_ snap: FundamentalsData.Snapshot, name: String,
                           derived: String? = nil) -> [CliLine] {
        var lines: [CliLine] = [
            CliLine("\(name)  ROE · \(cacheTag)", .header),
        ]
        if let v = value(snap, "roe") {
            lines.append(CliLine("净资产收益率 (ROE)  \(v)", .accent))
        } else {
            lines.append(CliLine("净资产收益率 (ROE)  —（缓存未收录）", .dim))
        }
        if let derived { lines.append(CliLine("PB/PE 推导交叉验证  \(derived)", .dim)) }
        lines.append(CliLine("口径：stockanalysis.com/statistics 直接给出的 ROE，非 PB/PE 推导", .dim))
        lines.append(CliLine("更新于 \(dateText(snap.fetchedAt))", .dim))
        return lines
    }

    /// roce 命令的缓存输出：站点直接给出，不再走财报二表推算。
    public static func roce(_ snap: FundamentalsData.Snapshot, name: String) -> [CliLine] {
        var lines: [CliLine] = [
            CliLine("\(name)  ROCE · \(cacheTag)", .header),
        ]
        if let v = value(snap, "roce") {
            lines.append(CliLine("资本使用回报率 (ROCE)  \(v)", .accent))
        } else {
            lines.append(CliLine("资本使用回报率 (ROCE)  —（缓存未收录）", .dim))
        }
        if let wacc = value(snap, "wacc") {
            lines.append(CliLine("加权平均资本成本 (WACC)  \(wacc)", .normal))
        }
        lines.append(CliLine("口径：stockanalysis.com/statistics 直接给出，未用财报字段推算", .dim))
        lines.append(CliLine("更新于 \(dateText(snap.fetchedAt))", .dim))
        return lines
    }

    /// 缓存是否可用于 fa 主输出：至少要有估值或 ROE 之一。
    public static func isUsable(_ snap: FundamentalsData.Snapshot?) -> Bool {
        guard let snap else { return false }
        return value(snap, "roe") != nil || value(snap, "pe") != nil || value(snap, "marketcap") != nil
    }

    /// 缓存的 ROCE 是否可用（排除 n/a 等占位）。
    public static func hasROCE(_ snap: FundamentalsData.Snapshot?) -> Bool {
        guard let snap, let v = value(snap, "roce") else { return false }
        return !["n/a", "—", "-"].contains(v.lowercased())
    }

    // MARK: - 工具

    private static func value(_ snap: FundamentalsData.Snapshot, _ id: String) -> String? {
        for key in aliases[id] ?? [id] {
            if let v = snap.field(key), !v.isEmpty { return v }
        }
        return nil
    }

    private static func dateText(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        f.locale = Locale(identifier: "zh_CN")
        return f.string(from: date)
    }

    /// 按终端显示宽度补空格（中文算 2 列）。
    private static func pad(_ s: String, _ width: Int) -> String {
        let w = s.unicodeScalars.reduce(0) { $0 + ($1.value > 0x2E80 ? 2 : 1) }
        return s + String(repeating: " ", count: max(1, width - w))
    }

    private static func signedStyle(_ text: String) -> CliLineStyle {
        if let last = text.split(separator: " ").last,
           let v = Double(last.replacingOccurrences(of: "%", with: "")) {
            return v >= 0 ? .up : .down   // 红涨绿跌
        }
        return .normal
    }
}
