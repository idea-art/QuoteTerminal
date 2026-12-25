import Foundation

/// 自选标的按类别分组（左侧列表 Section 用）。
///
/// 判定只看内部代码前缀，指数按代码自然归入对应地区：
/// - cm          → 大宗（商品/外汇/利率/指数，见 BulkCatalog；★必须最先判定，
///                  否则 cmUSDCNY 会命中 us 前缀被误归美股）
/// - sh / sz / bj → 中国A股（含上证指数 sh000001、深证成指 sz399001 等指数）
/// - hk          → 港股（含国企指数 hkHSCEI、恒生指数 hkHSI 等指数）
/// - us          → 美股（含纳斯达克 usIXIC 等指数）
/// - 其它        → 其他
///
/// 纯函数、只依赖 Foundation，供 UI 与 CoreSmoke 共用。
public enum WatchGroup: String, CaseIterable, Identifiable {
    case aShare = "中国A股"
    case hk = "港股"
    case us = "美股"
    case bulk = "大宗"
    case other = "其他"

    public var id: String { rawValue }
    /// 按当前界面语言显示的分组名（rawValue 保持稳定的中文键）
    public var label: String { L10n.t(rawValue) }

    /// 分组显示顺序（A股 → 港股 → 美股 → 大宗 → 其他）。
    public static let ordered: [WatchGroup] = [.aShare, .hk, .us, .bulk, .other]

    /// 根据内部代码判定类别分组。大小写不敏感。
    public static func forCode(_ code: String) -> WatchGroup {
        let s = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.hasPrefix("cm") { return .bulk }
        if s.hasPrefix("sh") || s.hasPrefix("sz") || s.hasPrefix("bj") { return .aShare }
        if s.hasPrefix("hk") { return .hk }
        if s.hasPrefix("us") { return .us }
        return .other
    }

    /// 把自选列表按地区分组，只返回非空分组，组内保持原始顺序。
    public static func grouped(_ items: [WatchItem]) -> [(group: WatchGroup, items: [WatchItem])] {
        var buckets: [WatchGroup: [WatchItem]] = [:]
        for item in items {
            let g = forCode(item.code)
            buckets[g, default: []].append(item)
        }
        return ordered.compactMap { g in
            guard let list = buckets[g], !list.isEmpty else { return nil }
            return (g, list)
        }
    }
}
