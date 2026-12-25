import Foundation

/// 自选股 → stockanalysis.com 个股页链接映射。
///
/// 站点路径规则（用户确认样例 + 站点实测）：
/// - 港股腾讯 hk00700   → https://stockanalysis.com/quote/hkg/0700/
/// - 港交所   hk00388   → https://stockanalysis.com/quote/hkg/0388/
/// - 港股海底捞 hk06862 → https://stockanalysis.com/quote/hkg/6862/
/// - 美股拼多多 uspdd   → https://stockanalysis.com/stocks/pdd/
/// - 中国平安 sh601318 → https://stockanalysis.com/quote/sha/601318/
/// - 平安银行 sz000001 → https://stockanalysis.com/quote/she/000001/
///
/// 纯函数、只依赖 Foundation，供 UI 与 CoreSmoke 共用；不支持的代码返回 nil
/// （如指数 hkHSCEI），UI 据此禁用右键菜单，避免打开必然 404 的空页。
public enum StockAnalysisLink {
    public static let base = "https://stockanalysis.com"

    /// 已核实的 AH 两地上市镜像：stockanalysis 仅收录 A 股，H 股 statistics / 个股页 404。
    /// 映射后右键外链、基本面网页与 statistics 抓取均直达 A 股，仍保留 App 内原 H 股代码。
    public static let knownAHMirrors: [String: String] = [
        "hk09980": "sh605499", // 东鹏饮料
        "hk00300": "sz000333", // 美的集团
        "hk06030": "sh600030", // 中信证券
        "hk02318": "sh601318", // 中国平安
    ]

    /// 美股 ETF 代码：站点用 `/etf/{ticker}/` 而非 `/stocks/{ticker}/`。
    /// ★ 无效 ticker 的 `/stocks/` 不会 404，而是重定向到无关个股页
    ///   （实测 MAGS → Senstar Technologies SNT），所以 ETF 必须显式分流。
    private static let etfTickers: Set<String> = [
        "MAGS", "SPY", "QQQ", "GLD", "SLV", "IWM", "DIA", "VTI", "VOO",
        "ARKK", "SOXL", "SOXS", "TLT", "HYG", "LQD", "USO", "XLK", "XLF",
        "XLE", "EEM", "EFA", "SCHD", "VGT", "IBIT",
    ]

    public static func isETF(_ code: String) -> Bool {
        guard let t = usTicker(code) else { return false }
        return etfTickers.contains(t)
    }

    private static func usTicker(_ code: String) -> String? {
        let s = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard s.hasPrefix("us") else { return nil }
        let raw = String(s.dropFirst(2))
        guard !raw.isEmpty,
              raw.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }) else { return nil }
        return raw.uppercased()
    }

    public static func url(for code: String) -> URL? {
        if let t = usTicker(code), etfTickers.contains(t) {
            return URL(string: "\(base)/etf/\(t.lowercased())/")
        }
        guard let path = path(for: code) else { return nil }
        return URL(string: base + path)
    }

    /// 基本面 statistics 页：一页给出估值 / ROE / ROCE / ROIC / 财务健康 / 利润表摘要，
    /// 免费无付费墙，用于替代 GuruFocus summary（后者完整分析在付费墙后）。
    /// - 港股 hk00700 → https://stockanalysis.com/quote/hkg/0700/statistics/
    /// - 美股 usAAPL  → https://stockanalysis.com/stocks/aapl/statistics/
    /// - 沪市 sh600519 → https://stockanalysis.com/quote/sha/600519/statistics/
    /// - 深市 sz000001 → https://stockanalysis.com/quote/she/000001/statistics/
    public static func statisticsURL(for code: String) -> URL? {
        // ETF 只有 /etf/{ticker}/ 概览页，没有 /statistics/（实测 404）。
        if isETF(code) { return nil }
        guard let path = path(for: code) else { return nil }
        return URL(string: base + path + "statistics/")
    }

    /// 核对目标页是否真正对应该标的。站点的 `/stocks/{无效ticker}/` 会 302 到
    /// 无关个股页（如 MAGS → SNT），不能只看 HTTP 200 就打开。
    @discardableResult
    public static func verify(_ url: URL, for code: String) async -> Bool {
        guard let expected = StockAnalysisLink.url(for: code)?.path.lowercased() else { return false }
        var req = URLRequest(url: url, timeoutInterval: 12)
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
                     + "(KHTML, like Gecko) Version/17.4 Safari/605.1.15",
                     forHTTPHeaderField: "User-Agent")
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return false }
            let final = (http.url?.path ?? "").lowercased()
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let want = expected.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return final == want || final.hasPrefix(want + "/")
        } catch { return false }
    }

    public static func path(for code: String) -> String? {
        let raw = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let s = knownAHMirrors[raw] ?? raw
        guard !s.isEmpty else { return nil }

        if s.hasPrefix("hk") {
            let raw = String(s.dropFirst(2))
            // 内部代码统一 5 位补零（hk00700 / hk00388 / hk06862）；
            // stockanalysis 的 HKG ticker 是「4 位零填充」（0700 / 0388 / 6862），
            // 因此只去掉为凑 5 位而补的那个 0，不能把所有前导零都吃掉。
            guard !raw.isEmpty, raw.allSatisfy(\.isNumber) else { return nil }
            var num = raw
            if num.count > 4 {
                var toDrop = num.count - 4
                while toDrop > 0, num.hasPrefix("0") {
                    num.removeFirst()
                    toDrop -= 1
                }
            }
            if num.count < 4 {
                num = String(repeating: "0", count: 4 - num.count) + num
            }
            return "/quote/hkg/\(num)/"
        }

        if s.hasPrefix("us") {
            let raw = String(s.dropFirst(2))
            guard !raw.isEmpty,
                  raw.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }) else { return nil }
            return "/stocks/\(raw)/"
        }

        if s.hasPrefix("sh") {
            let raw = String(s.dropFirst(2))
            guard !raw.isEmpty, raw.allSatisfy(\.isNumber) else { return nil }
            return "/quote/sha/\(raw)/"
        }

        if s.hasPrefix("sz") {
            let raw = String(s.dropFirst(2))
            guard !raw.isEmpty, raw.allSatisfy(\.isNumber) else { return nil }
            return "/quote/she/\(raw)/"
        }

        return nil
    }
}
