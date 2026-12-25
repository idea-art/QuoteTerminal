import Foundation

/// 美股热力图「同公司多类别股」归并（v3.45）。
///
/// TradingView scanner 会把同一家公司的不同 share class / 存托凭证 / 优先股当作
/// 独立 symbol 返回，且每个都带**公司整体市值**（如 GOOGL / GOOG / GOOGM / GOOGN
/// 都是 ~3.47 万亿美元）。若不过滤，热力图上同一家公司占 3~4 格、总市值被重复放大。
///
/// 策略（纯函数，可离线断言）：
/// 1) 从公司名里切掉 `Class A/B/C`、`Depository Shs`、`Conv Pfd` 等证券后缀，
///    得到公司根名；根名相同且组内至少一条带证券后缀 → 判定为同一家公司。
/// 2) 已知多类别股代码族（Alphabet / Berkshire / Fox 等）强制同组，避免名称变体漏网。
/// 3) 每组只保留一个代表（普通股优先 → 市值大 → 代码短），市值取组内最大值，
///    **不求和**；显示名用公司根名。
/// 4) 仅对美股启用，A股/港股不受影响（港股双柜台已有独立去重规则）。
public enum HeatmapCompanyDeduper {

    /// 证券后缀切分标记。都带前/后空格或左括号，避免误伤公司名里的普通单词。
    private static let markers: [String] = [
        " class ", "(class ", " cl. ",
        " depository shs", " depository shares",
        " depositary shs", " depositary shares",
        " american depositary", " american depository",
        // 放在通用 " adr " 之前也无害：cut 取最小下标，更早切掉才能
        // 让 "Atlas Copco AB Sponsored ADR Class A" 与 "Atlas Copco AB Class A" 同组。
        " sponsored adr", " unsponsored adr", " sponsored ads", " unsponsored ads",
        " adr ", " ads ", "(adr)", "(ads)",
        " preferred ", " pfd", " conv pfd",
        " registered shs", " repr ",
    ]

    private static let depositaryMarkers: [String] = [
        " depository", " depositary", " adr ", " ads ", "(adr)", "(ads)",
        " preferred ", " pfd", " conv pfd", " registered shs", " repr ",
    ]

    /// 已知同公司多代码族：即便名称翻译/写法不同也合并。
    private static let codeFamilies: [[String]] = [
        ["GOOGL", "GOOG", "GOOGM", "GOOGN"],
        ["BRK.A", "BRK.B", "BRKA", "BRKB"],
        ["FOXA", "FOX", "FOXCF"],
        ["NWSA", "NWS"],
        ["DISCA", "DISCK", "DISCB"],
    ]

    private static let familyByCode: [String: String] = {
        var out: [String: String] = [:]
        for family in codeFamilies {
            guard let head = family.first else { continue }
            for code in family { out[code.uppercased()] = "code:" + head }
        }
        return out
    }()

    private struct RootInfo {
        let key: String
        let display: String
        let flagged: Bool
        let preferredScore: Int
    }

    /// 供 CoreSmoke 使用的公司根名（纯函数）。
    public static func companyRootName(_ name: String) -> String {
        rootInfo(name).display
    }

    private static func rootInfo(_ rawName: String) -> RootInfo {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = name.lowercased()
        var cut: Int?
        var flagged = false
        for marker in markers {
            if let r = lower.range(of: marker) {
                let idx = lower.distance(from: lower.startIndex, to: r.lowerBound)
                if let c = cut { cut = min(c, idx) } else { cut = idx }
                flagged = true
            }
        }
        let display: String
        if let c = cut, c > 0, c <= name.count {
            let idx = name.index(name.startIndex, offsetBy: c)
            display = String(name[..<idx]).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            display = name
        }
        let key = display.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .joined()
        let score: Int
        if !flagged {
            score = 4                          // 纯公司名（无证券后缀）
        } else if lower.contains(" class ") || lower.contains("(class ") {
            score = 3                          // 普通股 Class A/B/C
        } else if depositaryMarkers.contains(where: { lower.contains($0) }) {
            score = 1                          // 存托/优先股
        } else {
            score = 2
        }
        return RootInfo(key: key.isEmpty ? name.lowercased() : key,
                        display: display.isEmpty ? name : display,
                        flagged: flagged, preferredScore: score)
    }

    private static func groupKey(code: String, info: RootInfo) -> String {
        familyByCode[code.uppercased()] ?? info.key
    }

    /// 对一批股票做同公司归并；非美股原样返回。
    public static func dedupe(_ stocks: [HeatmapStock], market: HeatmapMarket) -> [HeatmapStock] {
        guard market == .us, stocks.count > 1 else { return stocks }
        struct Entry {
            let stock: HeatmapStock
            let info: RootInfo
            let key: String
            let forced: Bool
        }
        let entries = stocks.map { s -> Entry in
            let info = rootInfo(s.name)
            let key = groupKey(code: s.code, info: info)
            return Entry(stock: s, info: info, key: key,
                         forced: familyByCode[s.code.uppercased()] != nil)
        }
        let groups = Dictionary(grouping: entries, by: { $0.key })
        var out: [HeatmapStock] = []
        for (_, group) in groups {
            let shouldMerge = group.count > 1
                && (group.contains { $0.forced } || group.contains { $0.info.flagged })
            guard shouldMerge else {
                // 单条但带证券后缀（如 "Meta Platforms Inc Class A"）：不改代码/市值，
                // 只把显示名收敛到公司根名，避免热力图上残留 A/B/C 类别字样。
                for e in group where e.info.flagged {
                    out.append(HeatmapStock(code: e.stock.code,
                                            name: e.info.display,
                                            changePct: e.stock.changePct,
                                            marketCap: e.stock.marketCap,
                                            sector: e.stock.sector))
                }
                for e in group where !e.info.flagged { out.append(e.stock) }
                continue
            }
            let best = group.max { a, b in
                if a.info.preferredScore != b.info.preferredScore {
                    return a.info.preferredScore < b.info.preferredScore
                }
                if a.stock.marketCap != b.stock.marketCap {
                    return a.stock.marketCap < b.stock.marketCap
                }
                if a.stock.code.count != b.stock.code.count {
                    return a.stock.code.count > b.stock.code.count
                }
                return a.stock.code > b.stock.code
            }
            guard let rep = best else { continue }
            let cap = group.map { $0.stock.marketCap }.max() ?? rep.stock.marketCap
            out.append(HeatmapStock(code: rep.stock.code,
                                    name: rep.info.display,
                                    changePct: rep.stock.changePct,
                                    marketCap: cap,
                                    sector: rep.stock.sector))
        }
        return out.sorted {
            if $0.marketCap != $1.marketCap { return $0.marketCap > $1.marketCap }
            return $0.code < $1.code
        }
    }
}
