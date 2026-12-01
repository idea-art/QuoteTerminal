import Foundation

/// 热力图中文化工具（纯 Core，供 Loader 与 CoreSmoke 共用）。
///
/// 背景：TradingView scanner 即使 options.lang="zh_CN"，description 仍返回英文全名、
/// sector 仍返回英文行业。故用新浪公开接口预生成的「代码→中文名」映射（资源文件）
/// 在解析阶段覆盖英文名；A股/港股显示中文，美股保留英文（ TradingView 美股本就用英文）。
///
/// 静态资源是某一时刻的快照，新股/更名股会缺失：查询时先走 `HeatmapNameLearner`
/// 的运行时自学习表（用户覆盖 > 已学习），再回退静态底表；加载器会对缺失项联网补全。
///
/// 同时解决港股「双柜台」重复：同一公司的 8xxxx（人民币柜台）与去掉 8 的港币柜台
/// 在 scanner 里是两个 symbol，会占两个格子。按代码判定丢弃人民币柜台。
public enum HeatmapChineseNames {

    // MARK: - 懒加载映射表

    private static var cache: [String: [String: String]] = {
        var result: [String: [String: String]] = ["a": [:], "hk": [:]]
        // 依次尝试：App 主 bundle（部署版 Contents/Resources）→ Core module bundle（开发/测试）
        // → 工作区源码目录（开发态直跑）。任一命中即加载。
        let candidates = [
            Bundle.main.url(forResource: "heatmap_cn_names", withExtension: "json"),
            Bundle.module.url(forResource: "heatmap_cn_names", withExtension: "json"),
            ProjectPaths.root().map { $0.appendingPathComponent("Sources/Core/Resources/heatmap_cn_names.json") },
        ].compactMap { $0 }
        guard let url = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }),
              let data = try? Data(contentsOf: url),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: [String: String]]
        else { return result }
        result["a"] = obj["a"] ?? [:]
        result["hk"] = obj["hk"] ?? [:]
        return result
    }()

    /// 线程安全的一次性初始化（首次访问触发懒加载）。
    private static let warmUp: Void = { _ = cache }()

    /// 查询某市场代码对应的中文名；无映射时返回 nil（调用方保留原名）。
    /// 优先级：用户覆盖 / 运行时自学习 > 静态底表，保证新股上市后能自动显示中文。
    public static func name(for code: String, market: HeatmapMarket) -> String? {
        _ = warmUp
        if let dynamic = HeatmapNameLearner.name(for: code, market: market) { return dynamic }
        switch market {
        case .a:
            return cache["a"]?[code]
        case .hk:
            if let n = cache["hk"]?[code] { return n }
            // 兼容前导零差异（TV "700" vs 新浪 "00700"）：去前导零再查
            let stripped = String(code.drop(while: { $0 == "0" }))
            if !stripped.isEmpty, let n = cache["hk"]?[stripped] { return n }
            return nil
        case .us:
            return nil   // 美股按要求保留英文
        }
    }

    /// 是否用中文名覆盖：A股/港股用中文，美股保留英文。
    public static func prefersChinese(_ market: HeatmapMarket) -> Bool {
        market != .us
    }

    /// 把解析出的股票数组做中文化 + 港股双柜台去重。
    /// - 名称：A股/港股用映射表覆盖英文名（查不到保留原英文名）。
    /// - 行业：英文行业名翻译为中文（见 translateSector）。
    /// - 去重：港股丢弃 8xxxx 人民币柜台（若去 8 后的港币柜台在同批数据中存在）。
    public static func localize(_ stocks: [HeatmapStock], market: HeatmapMarket) -> [HeatmapStock] {
        _ = warmUp
        let input = market == .hk ? filterDualCounter(stocks) : stocks
        return input.map { s in
            let cnName = prefersChinese(market) ? name(for: s.code, market: market) : nil
            return HeatmapStock(code: s.code,
                                name: cnName ?? s.name,
                                changePct: s.changePct,
                                marketCap: s.marketCap,
                                sector: translateSector(s.sector))
        }
    }

    /// 港股双柜台去重：code 形如 "8xxxx"，且去掉首位 8 后的代码在同批数据里存在 →
    /// 说明该股同时挂了人民币柜台(8开头)和港币柜台，丢弃人民币柜台，避免同一公司占两格。
    public static func filterDualCounter(_ stocks: [HeatmapStock]) -> [HeatmapStock] {
        let codeSet = Set(stocks.map { $0.code })
        return stocks.filter { s in
            guard s.code.count == 5, s.code.hasPrefix("8") else { return true }
            let hkCode = String(s.code.dropFirst())  // 80700 -> 0700
            let normalized = String(hkCode.drop(while: { $0 == "0" }))
            // 港币柜台可能在同批里以 "700"、"0700" 或 "00700" 存在
            return !(codeSet.contains(hkCode) || codeSet.contains(normalized))
        }
    }

    // MARK: - 行业名中文化

    /// TradingView GICS 行业英文 → 中文。未知英文名原样返回（回退）。
    public static func translateSector(_ sector: String) -> String {
        let trimmed = sector.trimmingCharacters(in: .whitespacesAndNewlines)
        if let zh = sectorMap[trimmed] { return zh }
        // 兼容带后缀（如 "Electronic Technology" 之外的长名称）前缀匹配
        for (en, zh) in sectorMap where trimmed.hasPrefix(en) { return zh }
        return trimmed
    }

    /// GICS 行业映射（TradingView scanner sector 字段全集，按缓存统计）。
    public static let sectorMap: [String: String] = [
        "Finance": "金融",
        "Electronic Technology": "电子科技",
        "Technology Services": "科技服务",
        "Producer Manufacturing": "工业制造",
        "Process Industries": "加工工业",
        "Energy Minerals": "能源矿产",
        "Non-Energy Minerals": "非金属矿产",
        "Health Technology": "医疗科技",
        "Health Services": "医疗服务",
        "Utilities": "公用事业",
        "Transportation": "交通运输",
        "Communications": "通信",
        "Consumer Durables": "耐用消费品",
        "Consumer Non-Durables": "非耐用消费品",
        "Consumer Services": "消费者服务",
        "Retail Trade": "零售贸易",
        "Distribution Services": "分销服务",
        "Commercial Services": "商业服务",
        "Industrial Services": "工业服务",
        "Miscellaneous": "综合",
    ]
}
