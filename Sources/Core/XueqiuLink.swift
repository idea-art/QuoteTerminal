import Foundation

/// 自选标的 → 雪球个股页链接映射（默认浏览器打开，不经过内置 WebView）。
///
/// 实测规则（2026-11-27）：
/// - 沪市 `sh601318`  → https://xueqiu.com/S/SH601318
/// - 深市 `sz000001`  → https://xueqiu.com/S/SZ000001
/// - 北交所 `bj430047` → https://xueqiu.com/S/BJ430047
/// - 港股 `hk00700`   → https://xueqiu.com/S/00700（5 位纯数字，不加 HK 前缀）
/// - 美股 `usAAPL`    → https://xueqiu.com/S/AAPL（大写 ticker，点号保留，如 BRK.B）
/// - 指数 `hkHSCEI`   → https://xueqiu.com/S/HKHSCEI；`sh000001` → https://xueqiu.com/S/SH000001
/// - 美股指数 `usIXIC` → https://xueqiu.com/S/.IXIC
///
/// 反例（已实测）：`/S/HK00700` 是 404；`/S/BTC` 打开的是 Grayscale Bitcoin Mini Trust ETF，
/// 并不是内部码 `cmbtc` 所指的比特币现货，因此大宗 `cm…` 一律返回 nil、菜单不显示。
public enum XueqiuLink {
    public static let base = "https://xueqiu.com/S/"

    /// 内部代码 → 雪球 symbol；不支持或未实测的标的返回 nil。
    public static func symbol(for code: String) -> String? {
        let s = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !s.isEmpty else { return nil }

        if s.hasPrefix("hk") {
            let raw = String(s.dropFirst(2))
            // 港股个股：雪球用 5 位零填充代码；内部短码（hk700）也补齐后再拼。
            if !raw.isEmpty, raw.count <= 5, raw.allSatisfy(\.isNumber) {
                return String(repeating: "0", count: 5 - raw.count) + raw
            }
            // 港股指数：雪球用 HK + 英文缩写（HKHSI / HKHSCEI 等），白名单避免拼出无效页。
            let upper = raw.uppercased()
            if Self.hkIndexSymbols.contains(upper) { return "HK" + upper }
            return nil
        }

        if s.hasPrefix("us") {
            let raw = String(s.dropFirst(2))
            guard !raw.isEmpty,
                  raw.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }) else { return nil }
            let upper = raw.uppercased()
            // 美股指数在雪球以点号开头（.IXIC / .DJI / .INX）。
            if Self.usIndexSymbols.contains(upper) { return "." + upper }
            return upper
        }

        if s.hasPrefix("sh") || s.hasPrefix("sz") || s.hasPrefix("bj") {
            let raw = String(s.dropFirst(2))
            guard raw.count == 6, raw.allSatisfy(\.isNumber) else { return nil }
            return String(s.prefix(2)).uppercased() + raw
        }

        return nil
    }

    /// 内部代码 → 雪球个股页 URL；不支持的标的返回 nil。
    public static func url(for code: String) -> URL? {
        guard let symbol = symbol(for: code) else { return nil }
        return URL(string: base + symbol)
    }

    private static let hkIndexSymbols: Set<String> = ["HSI", "HSCEI", "HSTECH", "HSCCI", "HSAHP"]
    private static let usIndexSymbols: Set<String> = ["IXIC", "DJI", "INX"]
}
