import Foundation

/// 热力图代码 → 带市场前缀 symbol 的映射（v3.44 起点击统一走 MSN，腾讯 URL 仅作历史断言保留）。
///
/// 腾讯自选股网页版路由：`https://qqmac.gu.qq.com/#/s/?id=<symbol>`
/// symbol 规则与腾讯行情接口一致：
/// - A股：`sh600519` / `sz000001` / `bj430047`（6/9→sh，0/2/3→sz，4/8→bj）
/// - 港股：`hk00700`（5 位代码，不足左补 0）
/// - 美股：`usAAPL`（只剥离交易所后缀 `.OQ/.N/.O/.OB`，保留 `.B/.A` 这类 share class）
///
/// 放在 Core 层是为了让 CoreSmoke 能离线断言各市场 symbol 正确性，避免 UI 层字符串散落。
public enum HeatmapStockLink {
    /// 腾讯自选股网页版 base URL（含 fragment 前缀，未带 symbol）。
    public static let base = "https://qqmac.gu.qq.com/#/s/?id="

    /// 把热力图代码构造为腾讯自选股 symbol。
    public static func symbol(for code: String, market: HeatmapMarket) -> String {
        switch market {
        case .a:
            let digits = code.filter { $0.isNumber }
            guard let first = digits.first else { return code.lowercased() }
            let prefix: String
            switch first {
            case "6":       prefix = "sh"   // 沪市主板
            case "9":       prefix = digits.hasPrefix("920") ? "bj" : "sh"
                                            // 900xxx=沪B；920xxx=北交所新代码段
            case "0", "2", "3": prefix = "sz" // 深市主板 / 深B / 创业板
            case "4", "8":  prefix = "bj"   // 北交所 43/83/87 开头
            default:        prefix = "sh"
            }
            return prefix + digits
        case .hk:
            var digits = code.filter { $0.isNumber }
            if digits.count > 5 { digits = String(digits.suffix(5)) }
            if digits.count < 5 { digits = String(repeating: "0", count: 5 - digits.count) + digits }
            return "hk" + digits
        case .us:
            let upper = code.uppercased()
            guard let dot = upper.lastIndex(of: ".") else { return "us" + upper }
            let suffix = String(upper[upper.index(after: dot)...])
            // 交易所后缀要去掉（AAPL.OQ → usAAPL）；但 .B/.A 是 share class，
            // 去掉会把伯克希尔 B 股错认成 A 股（BRK.B → usBRK），必须保留。
            let exchangeSuffixes: Set<String> = ["OQ", "N", "O", "OB", "PNK", "OTC"]
            if exchangeSuffixes.contains(suffix) {
                return "us" + String(upper[..<dot])
            }
            return "us" + upper
        }
    }

    /// 完整跳转 URL；symbol 仅含字母数字，直接拼接无需额外转义。
    public static func url(for code: String, market: HeatmapMarket) -> URL? {
        URL(string: base + symbol(for: code, market: market))
    }

    /// MSN 财经 autosuggest 是否覆盖该 symbol。
    /// 实测北交所 43/83/87/92 开头在 MSN 无 ST 结果；且 SymbolSearch.normalize
    /// 不认识 bj 前缀，会把 bj430047 误判成美股 usbj430047 白查一次网络。
    /// 因此这类标的直接跳过 MSN，走腾讯自选股兜底。
    public static func msnSupported(_ symbol: String) -> Bool {
        !symbol.hasPrefix("bj")
    }
}
