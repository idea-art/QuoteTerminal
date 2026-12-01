import Foundation

/// 腾讯搜索联想接口返回的一条候选（与 UI 展示解耦，便于离线单测）。
public struct RemoteSymbol: Hashable, Identifiable {
    /// App 内部代码：usant / hk02020 / sh600519
    public let code: String
    /// 接口原始代码（带交易所后缀，仅展示用）：ant.oq
    public let displayCode: String
    public let name: String
    /// US / HK / A
    public let market: String

    public var id: String { code }

    public init(code: String, displayCode: String, name: String, market: String) {
        self.code = code
        self.displayCode = displayCode
        self.name = name
        self.market = market
    }
}

/// 腾讯 smartbox 联想搜索：https://smartbox.gtimg.cn/s3/?q=<query>&t=all
///
/// 该接口与腾讯自选股 App 搜索框同源，能覆盖**新上市股票**（如 2026-11-19 上市的
/// Anthropic / ANT）——这是内置静态股票池永远做不到的。返回纯 ASCII 文本，中文以
/// `\uXXXX` 转义（不是 GBK 字节），无需 Foundation 字符集转换，解析稳定。
///
/// 格式： `v_hint="us~ant.oq~anthropic~anthropic~GP^hk~02020~\u5b89\u8e0f~atty~GP^..."`
/// 字段：  市场~代码~名称~拼音/缩写~类型，条目之间以 `^` 分隔。
public enum SymbolSearch {

    public static let endpoint = "https://smartbox.gtimg.cn/s3/?q=%@&t=all"

    /// 别名 → 官方代码。腾讯 smartbox 只按「名称开头/拼音缩写」匹配，对**品牌名/中文俗称**
    /// 无能为力（如搜 `louis` 返回的是 Louisiana Pacific，而非 LVMH；搜 `路易威登` 直接 N）。
    /// 这张表补足"用户心智中的名字 → 行情代码"的桥接，可随时扩充。
    /// value 为 (code, 规范显示名, market)。
    public static let aliases: [(keywords: [String], code: String, name: String, market: String)] = [
        (["路易威登", "louis vuitton", "lvmh", "lv", "moet hennessy", "酩悦轩尼诗"],
         "uslvmuy", "LVMH(路易威登)", "US"),
    ]

    /// 别名匹配：查询串命中某别名的任一关键词（子串）即返回对应候选。
    /// 中文用 contains，英文品牌也用 contains，故 "louis" 能匹配 "louis vuitton"。
    public static func matchAliases(_ query: String) -> [RemoteSymbol] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return [] }
        var out: [RemoteSymbol] = []
        for alias in aliases {
            let hit = alias.keywords.contains { kw in
                let k = kw.lowercased()
                return q.contains(k) || k.contains(q)
            }
            if hit {
                out.append(RemoteSymbol(code: normalize(alias.code),
                                        displayCode: alias.code.uppercased(),
                                        name: alias.name, market: alias.market))
            }
        }
        return out
    }

    /// 把用户输入或接口代码规范化为 App 内部代码。
    /// - 纯字母（美股 ticker，可带 .oq/.n/.am 等交易所后缀）→ 补 `us` 前缀：ant → usant
    /// - 已含市场前缀（us/hk/sh/sz）→ 仅转小写并去掉后缀
    /// - 其它（纯数字等）→ 原样小写，交由候选选择处理
    public static func normalize(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !s.isEmpty else { return s }
        // ★ 大宗/外汇/利率/指数优先：其内部码以 cm 开头、别名含 USDCNY/BRNOW 等，
        //   若走下面「纯字母补 us」规则会被误归美股（usdcny / usbrnow）。
        //   必须在截断 `.` 之前判定，避免 cmUSD 等别名被误伤。
        if let bulk = BulkCatalog.normalize(raw) { return bulk }
        if let dot = s.firstIndex(of: ".") { s = String(s[..<dot]) }
        let known = ["us", "hk", "sh", "sz"]
        if known.contains(where: { s.hasPrefix($0) }) { return s }
        let hasLetter = s.unicodeScalars.contains { $0.value >= 97 && $0.value <= 122 }
        let allAlphaNum = s.unicodeScalars.allSatisfy {
            ($0.value >= 97 && $0.value <= 122) || ($0.value >= 48 && $0.value <= 57)
        }
        if hasLetter && allAlphaNum { return "us" + s }
        return s
    }

    /// 解析 smartbox 文本 → 候选。纯函数，便于离线单测。
    public static func parse(_ text: String) -> [RemoteSymbol] {
        var body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let a = body.firstIndex(of: "\""), let b = body.lastIndex(of: "\""), a < b {
            body = String(body[body.index(after: a)..<b])
        }
        guard !body.isEmpty, body != "no match" else { return [] }

        var out: [RemoteSymbol] = []
        for entry in body.split(separator: "^", omittingEmptySubsequences: true) {
            let f = entry.split(separator: "~", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 3 else { continue }
            let mkt = f[0].trimmingCharacters(in: .whitespaces).lowercased()
            let rawCode = f[1].trimmingCharacters(in: .whitespaces)
            let name = decodeUnicodeEscapes(f[2]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !rawCode.isEmpty else { continue }

            let market: String
            let code: String
            switch mkt {
            case "us": market = "US"; code = normalize(rawCode)   // ant.oq → usant
            case "hk": market = "HK"; code = "hk" + rawCode        // 02020 → hk02020
            case "sh", "sz": market = "A"; code = mkt + rawCode    // 600519 → sh600519
            default: continue                                       // 指数/其他类型忽略
            }
            out.append(RemoteSymbol(code: code, displayCode: rawCode, name: name, market: market))
        }
        return out
    }

    /// 解码字面 `\uXXXX` 转义序列（接口返回的中文是转义后的 ASCII）。
    public static func decodeUnicodeEscapes(_ s: String) -> String {
        guard s.contains("\\u") else { return s }
        var result = ""
        result.reserveCapacity(s.count)
        var i = s.startIndex
        while i < s.endIndex {
            if s[i] == "\\",
               let u = s.index(i, offsetBy: 1, limitedBy: s.endIndex), s[u] == "u",
               let hs = s.index(i, offsetBy: 2, limitedBy: s.endIndex),
               let he = s.index(hs, offsetBy: 4, limitedBy: s.endIndex),
               let val = UInt32(String(s[hs..<he]), radix: 16),
               let scalar = UnicodeScalar(val) {
                result.unicodeScalars.append(scalar)
                i = he
                continue
            }
            result.append(s[i])
            i = s.index(after: i)
        }
        return result
    }

    /// 异步联网搜索。网络失败/无匹配返回空数组，调用方降级到本地静态池。
    public static func search(_ query: String) async -> [RemoteSymbol] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty,
              let pct = q.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: String(format: endpoint, pct)) else { return [] }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            let text = String(data: data, encoding: .utf8)
                ?? String(decoding: data, as: UTF8.self)
            return parse(text)
        } catch {
            return []
        }
    }
}
