import Foundation

/// 大宗 / 外汇 / 利率 / 指数标的目录（与 Python bridge 共享 `bridge/bulk_catalog.json`）。
///
/// 背景：用户希望在股票之外，把大宗商品（原油/铜/黄金）、汇率（USDCNY 等）、
/// 利率（国债逆回购）、宽基指数也加入自选，并在搜索时按中文名/代码/拼音模糊命中，
/// 统一归入左侧「大宗」分组。
///
/// 数据源按类别分散在多个公开接口（腾讯 hf_ 期货、新浪 fx_ 外汇 / gds_ 贵金属、
/// 东财 UDI 美元指数、腾讯标准 ~ 格式），由 `BulkSource` 标记，Python 抓取端按
/// source 分组批量请求；Swift 侧只负责目录查询与符号映射，不直接发网络请求。
///
/// 纯 Foundation + 资源文件，供 UI 与 CoreSmoke 共用。JSON 单一真相源，避免
/// Swift/Python 两份硬编码漂移。
public enum BulkSource: String, Codable {
    case tencentHF = "tencent_hf"   // qt.gtimg.cn 逗号格式（hf_ 期货）
    case sinaFX = "sina_fx"         // hq.sinajs.cn GB18030（fx_s 外汇）
    case sinaGDS = "sina_gds"       // hq.sinajs.cn GB18030（gds_ 上金所）
    case sinaHF = "sina_hf"         // hq.sinajs.cn GB18030（hf_ 期货，腾讯无对应）
    case eastmoney = "eastmoney"    // push2.eastmoney.com JSON（美元指数 UDI）
    case tencentStd = "tencent_std" // qt.gtimg.cn 标准 ~ 格式（逆回购/指数/白银ETF）

    /// 源站是否自带可用日K线。注意：这只是"源站原生 K线"，不代表标的最终无 K线——
    /// v2.48 起期货/外汇/贵金属/美元指数可由 TradingView 公开数据补足，
    /// 统一以 `BulkInstrument.effectiveHasKline` 判断。
    public var hasKline: Bool { self == .tencentStd }
}

/// 目录中的一条标的（Codable 直接解析共享 JSON）。
public struct BulkInstrument: Codable, Hashable, Identifiable {
    public let code: String       // App 内部码，cm 前缀
    public let name: String       // 中文显示名
    public let category: String   // 能源 / 贵金属 / 外汇 / 利率 …
    public let source: BulkSource
    public let symbol: String     // 行情源站符号
    public let aliases: [String]  // 用户可输入的别名（含截图原始代码）
    /// v2.48：TradingView 日K候选符号（exchange:symbol，按序回退）。仅用于历史K线，
    /// 实时快照仍走各源。缺省/空数组表示该标的不走 TradingView（如国债逆回购）。
    public let tv: [String]

    public var id: String { code }

    /// 兼容 schema1（无 tv 字段）的旧目录文件。
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        code = try c.decode(String.self, forKey: .code)
        name = try c.decode(String.self, forKey: .name)
        category = try c.decode(String.self, forKey: .category)
        source = try c.decode(BulkSource.self, forKey: .source)
        symbol = try c.decode(String.self, forKey: .symbol)
        aliases = try c.decodeIfPresent([String].self, forKey: .aliases) ?? []
        tv = try c.decodeIfPresent([String].self, forKey: .tv) ?? []
    }

    /// 该标的最终是否有可用日K：源站原生，或 TradingView 候选非空。
    public var effectiveHasKline: Bool { source.hasKline || !tv.isEmpty }
}

public enum BulkCatalog {

    /// 加载共享 JSON：App bundle（部署版）→ 工作区 bridge/ → 环境变量指定根目录。
    private static let loaded: [BulkInstrument] = {
        let fm = FileManager.default
        var urls: [URL] = []
        if let b = Bundle.main.url(forResource: "bulk_catalog", withExtension: "json") { urls.append(b) }
        if let root = ProjectPaths.root() {
            urls.append(root.appendingPathComponent("bridge/bulk_catalog.json"))
        }
        if let env = ProcessInfo.processInfo.environment["QUOTE_TERMINAL_ROOT"] {
            urls.append(URL(fileURLWithPath: env).appendingPathComponent("bridge/bulk_catalog.json"))
        }
        guard let url = urls.first(where: { fm.fileExists(atPath: $0.path) }),
              let data = try? Data(contentsOf: url),
              let obj = (try? JSONDecoder().decode(BulkCatalogFile.self, from: data)) else {
            return []
        }
        return obj.instruments
    }()

    private struct BulkCatalogFile: Codable { let instruments: [BulkInstrument] }

    /// 全部标的（加载失败返回空，UI 自动降级为无大宗候选，不会崩溃）。
    public static var all: [BulkInstrument] { loaded }

    /// 目录是否可用（断言/诊断用）。
    public static var isAvailable: Bool { !loaded.isEmpty }

    /// 内部码 → 行情源站符号（Python fetch_live 用同一份 JSON 做反向映射）。
    public static func symbol(forCode code: String) -> String? {
        instrument(forCode: code)?.symbol
    }

    /// TradingView 日K候选符号（按序回退）。Python fetch_live 用同一份 JSON，
    /// 这里给 Swift/测试侧一个只读镜像，便于断言映射完整性。
    public static func tvSymbols(forCode code: String) -> [String] {
        instrument(forCode: code)?.tv ?? []
    }

    public static func instrument(forCode code: String) -> BulkInstrument? {
        let c = canonicalize(code)
        return loaded.first { $0.code.lowercased() == c }
    }

    /// 判断是否为大宗内部码。
    public static func isBulkCode(_ code: String) -> Bool {
        let c = canonicalize(code)
        return c.hasPrefix("cm") && loaded.contains { $0.code.lowercased() == c }
    }

    /// 把用户输入（别名/截图代码/内部码）规范化为内部码。
    /// - 已是大宗内部码（cm…）→ 原样小写
    /// - 命中别名（大小写不敏感）→ 对应内部码
    /// - 否则 → nil（交给 SymbolSearch.normalize 走股票规则）
    public static func normalize(_ raw: String) -> String? {
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return nil }
        if let hit = loaded.first(where: { $0.code.lowercased() == q }) { return hit.code }
        for inst in loaded {
            if inst.aliases.contains(where: { $0.lowercased() == q }) { return inst.code }
        }
        return nil
    }

    /// 模糊匹配：中文名 / 代码 / 别名 / 拼音 / 首字母（复用 StockUniverse.latinize）。
    /// 返回可直接放入添加候选列表的 StockCandidate。
    public static func match(_ query: String, limit: Int = 5) -> [StockCandidate] {
        let q = query.lowercased().trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return [] }
        struct Scored { let inst: BulkInstrument; let score: Int; let order: Int }
        var scored: [Scored] = []
        for (idx, inst) in loaded.enumerated() {
            let code = inst.code.lowercased()
            let name = inst.name.lowercased()
            let py = StockCandidate.latinize(inst.name)
            let pyNoSpace = py.replacingOccurrences(of: " ", with: "")
            let ini = py.split(separator: " ").compactMap { $0.first }.map { String($0) }.joined()
            let aliasHit = inst.aliases.contains { $0.lowercased().contains(q) || q.contains($0.lowercased()) }

            var score = 0
            if code == q { score = 100 }
            else if code.hasPrefix(q) { score = 90 }
            else if code.contains(q) { score = 70 }
            if name == q { score = max(score, 98) }
            else if name.hasPrefix(q) { score = max(score, 88) }
            else if name.contains(q) { score = max(score, 68) }
            if py.hasPrefix(q) || pyNoSpace.hasPrefix(q) { score = max(score, 85) }
            else if py.contains(q) || pyNoSpace.contains(q) { score = max(score, 60) }
            if ini == q { score = max(score, 95) }
            else if ini.hasPrefix(q) { score = max(score, 84) }
            if aliasHit { score = max(score, 82) }
            if score > 0 { scored.append(Scored(inst: inst, score: score, order: idx)) }
        }
        return scored
            .sorted { $0.score != $1.score ? $0.score > $1.score : $0.order < $1.order }
            .prefix(limit)
            .map { StockCandidate(code: $0.inst.code, name: $0.inst.name, market: "BULK") }
    }

    /// 全量候选（供 StockUniverse.pool 合并，保证本地模糊搜索覆盖大宗）。
    public static var candidates: [StockCandidate] {
        loaded.map { StockCandidate(code: $0.code, name: $0.name, market: "BULK") }
    }

    /// 无 K线源的内部码集合（UI 层据此隐藏/提示 K线区，属展示优化，非必需）。
    /// v2.48：TradingView 候选非空也算有 K线（期货/外汇/贵金属/美元指数已补齐）。
    public static var noKlineCodes: Set<String> {
        Set(loaded.filter { !$0.effectiveHasKline }.map { $0.code.lowercased() })
    }

    private static func canonicalize(_ code: String) -> String {
        code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
