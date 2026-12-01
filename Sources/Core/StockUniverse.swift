import Foundation

/// 股票候选（用于添加自选股的模糊查询）
public struct StockCandidate: Hashable, Identifiable {
    public let code: String
    public let name: String
    public let market: String
    // 预计算的检索键（不含在 Hashable 里，避免重复计算影响身份）
    public let pinyin: String      // 全拼，空格分隔，如 "teng xun kong gu"
    public let initials: String    // 首字母缩写，如 "txkg"

    public var id: String { code }

    public init(code: String, name: String, market: String) {
        self.code = code
        self.name = name
        self.market = market
        let py = Self.latinize(name)
        self.pinyin = py
        self.initials = py.split(separator: " ")
            .compactMap { $0.first }.map { String($0) }.joined()
    }

    /// 中文→拼音（去声调），非中文原样小写返回。
    public static func latinize(_ s: String) -> String {
        let m = NSMutableString(string: s)
        CFStringTransform(m as CFMutableString, nil, kCFStringTransformMandarinLatin, false)
        CFStringTransform(m as CFMutableString, nil, kCFStringTransformStripDiacritics, false)
        return (m as String).lowercased()
            .replacingOccurrences(of: "-", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    /// 对象身份只按 code 判定（Hashable 手动实现，忽略派生字段）
    public func hash(into hasher: inout Hasher) { hasher.combine(code) }
    public static func == (a: StockCandidate, b: StockCandidate) -> Bool { a.code == b.code }
}

/// 股票池 + 模糊搜索。内置常见 沪深/港股/美股 + 桥接数据动态合并。
public enum StockUniverse {

    /// 内置候选池（常见 A股/港股/美股 + 长期跟踪标的）。可随使用扩充；桥接数据会额外合并。
    /// 覆盖策略：宽基指数、科技龙头、价值蓝筹、中概、黄金矿业、用户长期跟踪标的。
    public static let builtin: [StockCandidate] = [
        // ==================== 美股 ====================
        // 科技巨头
        .init(code: "usAAPL", name: "苹果", market: "US"),          // "苹果"→ping guo→pg；代码含 aapl
        .init(code: "usMSFT", name: "微软", market: "US"),
        .init(code: "usGOOGL", name: "谷歌", market: "US"),
        .init(code: "usAMZN", name: "亚马逊", market: "US"),
        .init(code: "usMETA", name: "Meta", market: "US"),
        .init(code: "usNVDA", name: "英伟达", market: "US"),
        .init(code: "usTSLA", name: "特斯拉", market: "US"),
        .init(code: "usAVGO", name: "博通", market: "US"),
        .init(code: "usTSM", name: "台积电", market: "US"),
        .init(code: "usMU", name: "美光科技", market: "US"),        // 用户跟踪 Micron
        .init(code: "usAMD", name: "超微半导体", market: "US"),
        .init(code: "usINTC", name: "英特尔", market: "US"),
        .init(code: "usCRM", name: "赛富时", market: "US"),
        .init(code: "usADBE", name: "奥多比", market: "US"),
        .init(code: "usORCL", name: "甲骨文", market: "US"),
        .init(code: "usNFLX", name: "奈飞", market: "US"),
        .init(code: "usQCOM", name: "高通", market: "US"),
        .init(code: "usTXN", name: "德州仪器", market: "US"),
        .init(code: "usAMAT", name: "应用材料", market: "US"),
        .init(code: "usLRCX", name: "泛林集团", market: "US"),
        // 中概美股
        .init(code: "usTCOM", name: "携程", market: "US"),          // 用户跟踪
        .init(code: "usNTES", name: "网易", market: "US"),          // 用户跟踪 NetEase
        .init(code: "usBABA", name: "阿里巴巴", market: "US"),
        .init(code: "usJD", name: "京东", market: "US"),
        .init(code: "usPDD", name: "拼多多", market: "US"),
        .init(code: "usBIDU", name: "百度", market: "US"),
        .init(code: "usNIO", name: "蔚来", market: "US"),
        .init(code: "usLI", name: "理想汽车", market: "US"),
        .init(code: "usXPEV", name: "小鹏汽车", market: "US"),
        .init(code: "usBEKE", name: "贝壳", market: "US"),
        // 价值蓝筹 / 消费 / 金融
        .init(code: "usPG", name: "宝洁", market: "US"),
        .init(code: "usKO", name: "可口可乐", market: "US"),
        .init(code: "usPEP", name: "百事", market: "US"),
        .init(code: "usWMT", name: "沃尔玛", market: "US"),
        .init(code: "usCOST", name: "好市多", market: "US"),
        .init(code: "usMCD", name: "麦当劳", market: "US"),
        .init(code: "usNKE", name: "耐克", market: "US"),
        .init(code: "usJPM", name: "摩根大通", market: "US"),
        .init(code: "usBRK.B", name: "伯克希尔B", market: "US"),
        .init(code: "usV", name: "Visa", market: "US"),
        .init(code: "usMA", name: "万事达", market: "US"),
        .init(code: "usDIS", name: "迪士尼", market: "US"),
        .init(code: "usXOM", name: "埃克森美孚", market: "US"),
        // ETF
        .init(code: "usSPY", name: "标普500ETF", market: "US"),
        .init(code: "usQQQ", name: "纳指100ETF", market: "US"),
        .init(code: "usGLD", name: "黄金ETF", market: "US"),
        // 新上市标的（静态兜底；联网搜索即使不命中也能添加）
        .init(code: "usANT", name: "Anthropic", market: "US"),      // 2026-11-19 纳斯达克上市
        .init(code: "usSPCX", name: "SpaceX", market: "US"),        // 2026-06 纳斯达克上市
        .init(code: "usLVMUY", name: "LVMH路易威登", market: "US"), // LVMH 美股ADR；别名 louis/路易威登
        // ==================== 港股 ====================
        .init(code: "hk00700", name: "腾讯控股", market: "HK"),
        .init(code: "hk01810", name: "小米集团-W", market: "HK"),
        .init(code: "hk00388", name: "香港交易所", market: "HK"),
        .init(code: "hk03690", name: "美团-W", market: "HK"),
        .init(code: "hk09618", name: "京东集团-SW", market: "HK"),
        .init(code: "hk06862", name: "海底捞", market: "HK"),
        .init(code: "hk09988", name: "阿里巴巴-W", market: "HK"),
        .init(code: "hk00005", name: "汇丰控股", market: "HK"),
        .init(code: "hk01299", name: "友邦保险", market: "HK"),
        .init(code: "hk00939", name: "建设银行", market: "HK"),
        .init(code: "hk01398", name: "工商银行", market: "HK"),
        .init(code: "hk03988", name: "中国银行", market: "HK"),
        .init(code: "hk02318", name: "中国平安", market: "HK"),
        .init(code: "hk00883", name: "中国海洋石油", market: "HK"),
        .init(code: "hk01088", name: "中国神华", market: "HK"),
        .init(code: "hk02628", name: "中国人寿", market: "HK"),
        .init(code: "hk02313", name: "申洲国际", market: "HK"),   // 用户跟踪
        .init(code: "hk02020", name: "安踏体育", market: "HK"),
        .init(code: "hk09626", name: "哔哩哔哩-W", market: "HK"),
        .init(code: "hk09888", name: "百度集团-SW", market: "HK"),
        .init(code: "hk01024", name: "快手-W", market: "HK"),
        .init(code: "hk02015", name: "理想汽车-W", market: "HK"),
        .init(code: "hk09866", name: "蔚来-SW", market: "HK"),
        .init(code: "hk01211", name: "比亚迪股份", market: "HK"),
        .init(code: "hk00175", name: "吉利汽车", market: "HK"),
        // 港股：用户长期跟踪 / 主题
        .init(code: "hk01818", name: "招金矿业", market: "HK"),   // Dhandho gate 样本
        .init(code: "hk09961", name: "携程集团-S", market: "HK"), // 用户跟踪
        .init(code: "hk09999", name: "网易-S", market: "HK"),     // 用户跟踪
        .init(code: "hk09985", name: "卫龙美味", market: "HK"),   // 用户跟踪
        .init(code: "hk01910", name: "新秀丽", market: "HK"),     // Samsonite
        .init(code: "hk00668", name: "安克创新", market: "HK"),   // AH 溢价跟踪
        .init(code: "hk06181", name: "老铺黄金", market: "HK"),
        .init(code: "hk09992", name: "泡泡玛特", market: "HK"),
        .init(code: "hk00981", name: "中芯国际", market: "HK"),
        .init(code: "hk01347", name: "华虹半导体", market: "HK"),
        .init(code: "hk09633", name: "农夫山泉", market: "HK"),
        .init(code: "hk00291", name: "华润啤酒", market: "HK"),
        .init(code: "hkHSI", name: "恒生指数", market: "HK"),
        .init(code: "hkHSCEI", name: "国企指数", market: "HK"),
        // ==================== 沪深 A股 ====================
        .init(code: "sh601318", name: "中国平安", market: "A"),
        .init(code: "sh600519", name: "贵州茅台", market: "A"),
        .init(code: "sz000858", name: "五粮液", market: "A"),
        .init(code: "sh600489", name: "中金黄金", market: "A"),
        .init(code: "sh601899", name: "紫金矿业", market: "A"),
        .init(code: "sh600036", name: "招商银行", market: "A"),
        .init(code: "sh601012", name: "隆基绿能", market: "A"),
        .init(code: "sz300750", name: "宁德时代", market: "A"),
        .init(code: "sz002594", name: "比亚迪", market: "A"),
        .init(code: "sh688981", name: "中芯国际", market: "A"),
        .init(code: "sh513050", name: "中概互联网ETF易方达", market: "A"),
        .init(code: "sz300866", name: "安克创新", market: "A"),   // 用户跟踪
        // A股：黄金 / 矿业 / 医药 / 制造
        .init(code: "sh600547", name: "山东黄金", market: "A"),
        .init(code: "sh600988", name: "赤峰黄金", market: "A"),
        .init(code: "sh603993", name: "洛阳钼业", market: "A"),
        .init(code: "sh603799", name: "华友钴业", market: "A"),
        .init(code: "sz002475", name: "立讯精密", market: "A"),
        .init(code: "sh601138", name: "工业富联", market: "A"),
        .init(code: "sz300760", name: "迈瑞医疗", market: "A"),
        .init(code: "sh600276", name: "恒瑞医药", market: "A"),
        .init(code: "sh603259", name: "药明康德", market: "A"),
        .init(code: "sz300059", name: "东方财富", market: "A"),
        .init(code: "sh600030", name: "中信证券", market: "A"),
        .init(code: "sz000568", name: "泸州老窖", market: "A"),
        .init(code: "sh600887", name: "伊利股份", market: "A"),
        // 指数 / ETF
        .init(code: "sh000001", name: "上证指数", market: "A"),
        .init(code: "sz399001", name: "深证成指", market: "A"),
        .init(code: "sz399006", name: "创业板指", market: "A"),
        .init(code: "sh510300", name: "沪深300ETF", market: "A"),
    ]

    /// 合并内置池 + 桥接标的（桥接优先覆盖同名代码），按 code 去重。
    public static func pool(bridge: Bridge?) -> [StockCandidate] {
        var map: [String: StockCandidate] = [:]
        // 大宗/外汇/利率/指数标的（来自共享 bulk_catalog.json），与股票同池参与模糊匹配。
        for c in BulkCatalog.candidates { map[c.code] = c }
        for c in builtin { map[c.code] = c }
        if let b = bridge {
            for w in b.watchlist {
                map[w.code] = StockCandidate(code: w.code, name: w.name, market: w.market)
            }
            for (code, q) in b.quotes {
                let market = inferMarket(code)
                map[code] = StockCandidate(code: code, name: q.name.isEmpty ? code : q.name, market: market)
            }
        }
        return map.values.sorted { lhs, rhs in
            // 美股在前、港股次之、A股再次，再按代码
            if lhs.market != rhs.market { return lhs.market < rhs.market }
            return lhs.code < rhs.code
        }
    }

    private static func inferMarket(_ code: String) -> String {
        if code.hasPrefix("cm") { return "BULK" }
        if code.hasPrefix("hk") { return "HK" }
        if code.hasPrefix("sh") || code.hasPrefix("sz") { return "A" }
        if code.hasPrefix("us") { return "US" }
        return "?"
    }

    /// 模糊匹配：查询串同时用于匹配 代码 / 中文名 / 拼音全拼 / 首字母缩写。
    /// 支持前缀优先、包含次之；空查询返回空。最多返回 limit 个。
    public static func search(_ query: String, in pool: [StockCandidate],
                              limit: Int = 5) -> [StockCandidate] {
        let q = query.lowercased().trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return [] }

        struct Scored { let item: StockCandidate; let score: Int; let order: Int }
        var scored: [Scored] = []
        for (idx, c) in pool.enumerated() {
            let code = c.code.lowercased()
            let name = c.name.lowercased()
            let py = c.pinyin            // 已小写
            let ini = c.initials         // 已小写
            let nameNoSpace = name.replacingOccurrences(of: " ", with: "")
            let pyNoSpace = py.replacingOccurrences(of: " ", with: "")

            var score = 0
            if code == q { score = 100 }
            else if code.hasPrefix(q) { score = 90 }
            else if code.contains(q) { score = 70 }

            // 中文名 / 名称去空格
            if name == q { score = max(score, 98) }
            else if name.hasPrefix(q) || nameNoSpace.hasPrefix(q) { score = max(score, 88) }
            else if name.contains(q) { score = max(score, 68) }

            // 拼音全拼（带/不带空格）
            if py.hasPrefix(q) || pyNoSpace.hasPrefix(q) { score = max(score, 85) }
            else if py.contains(q) || pyNoSpace.contains(q) { score = max(score, 60) }

            // 首字母缩写
            if ini == q { score = max(score, 95) }
            else if ini.hasPrefix(q) { score = max(score, 84) }
            else if ini.contains(q) { score = max(score, 58) }

            if score > 0 { scored.append(Scored(item: c, score: score, order: idx)) }
        }
        return scored
            .sorted { $0.score != $1.score ? $0.score > $1.score : $0.order < $1.order }
            .prefix(limit)
            .map { $0.item }
    }
}
