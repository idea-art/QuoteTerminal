import Foundation

/// 大宗 / 外汇 / 贵金属 / 指数标的 → TradingView 个股（品种）页链接。
///
/// 背景：MSN 财经与 stockanalysis.com 都不覆盖大宗商品（内部码 `cm…`），
/// 双击这类自选股时两条降级链都会落空。工程里已有 TradingView 日K候选符号
/// （`BulkCatalog.tvSymbols(forCode:)`，与 Python `tv_kline.py` 共享同一份 JSON），
/// 本模块只把这些 `EXCHANGE:SYMBOL` 映射成网页 URL，不引入第二份硬编码。
///
/// TradingView 品种页路径规则：`EXCH:SYM` → `/symbols/EXCH-SYM/`
/// - `TVC:UKOIL`   → https://cn.tradingview.com/symbols/TVC-UKOIL/
/// - `NYMEX:CL1!`  → https://cn.tradingview.com/symbols/NYMEX-CL1!/
/// - `OANDA:XAUUSD`→ https://cn.tradingview.com/symbols/OANDA-XAUUSD/
///
/// 域名沿用工程内既有的 `cn.tradingview.com`（热力图入口同域名），保持 URL 白名单一致。
/// 纯函数、只依赖 Foundation，供 UI 与 CoreSmoke 共用。
public enum TradingViewLink {
    public static let base = "https://cn.tradingview.com/symbols"

    /// 候选符号 → 品种页 URL。符号须为 `EXCHANGE:SYMBOL` 形式，
    /// 且仅允许 TradingView 符号常见字符，避免拼出畸形/注入 URL。
    public static func url(forSymbol symbol: String) -> URL? {
        let s = symbol.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let sep = s.firstIndex(of: ":"), sep > s.startIndex else { return nil }
        let exchange = String(s[..<sep]).trimmingCharacters(in: .whitespaces)
        let ticker = String(s[s.index(after: sep)...]).trimmingCharacters(in: .whitespaces)
        guard !exchange.isEmpty, !ticker.isEmpty else { return nil }
        let allowed = CharacterSet.alphanumerics
            .union(CharacterSet(charactersIn: "._-!^="))
        guard exchange.unicodeScalars.allSatisfy({ allowed.contains($0) }),
              ticker.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return URL(string: "\(base)/\(exchange)-\(ticker)/")
    }

    /// App 内部码 → TradingView 品种页 URL。
    /// 按 `bulk_catalog.json` 的 `tv` 候选顺序取第一个可构造的符号
    /// （与 Python `tv_kline.fetch_daily` 的优先级一致）。非大宗码返回 nil。
    public static func url(forCode code: String) -> URL? {
        for symbol in BulkCatalog.tvSymbols(forCode: code) {
            if let url = url(forSymbol: symbol) { return url }
        }
        return nil
    }

    /// 是否为可用 TradingView 兜底的标的。
    public static func isAvailable(forCode code: String) -> Bool {
        url(forCode: code) != nil
    }
}
