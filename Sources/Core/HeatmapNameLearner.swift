import Foundation

/// 热力图中文名的「运行时自学习」层。
///
/// 背景：`heatmap_cn_names.json` 是某一时刻的快照，新股上市 / 公司更名后必然缺失，
/// 此时 TradingView 返回的英文全名会直接出现在 A股/港股热力图中。本层解决该问题：
///
/// 1) **查得优先**：用户覆盖文件 > 已学习表 > 静态底表（由 `HeatmapChineseNames` 串联）；
/// 2) **自动补全**：对静态表缺失的代码，用新浪实时行情接口 `hq.sinajs.cn` 批量反查中文名
///    （一次请求可查数十只，GB18030 解码），失败时逐只用腾讯 smartbox 兜底；
/// 3) **持久化**：学到的映射写入 Application Support，下次启动直接命中，不再联网；
/// 4) **人工兜底**：同目录放 `heatmap_names_custom.json` 可覆盖任意映射（优先级最高）。
///
/// 设计约束：只在 TradingView 数据源的加载线程中同步调用，绝不阻塞主线程；
/// 美股按要求保留英文，本层对 `.us` 全部短路。
public enum HeatmapNameLearner {

    // MARK: - 本地存储

    private static let fm = FileManager.default
    private static let dir: URL? = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
        .appendingPathComponent("QuoteTerminal", isDirectory: true)
    private static let learnedFile = "heatmap_names_learned.json"
    private static let customFile = "heatmap_names_custom.json"

    private static let lock = NSLock()
    private static var learned: [String: [String: String]] = readJSON(dir?.appendingPathComponent(learnedFile))
    private static var custom: [String: [String: String]] = readJSON(dir?.appendingPathComponent(customFile))
    private static var dirty = false
    private static let persistQueue = DispatchQueue(label: "quote.heatmap.names", qos: .utility)

    /// 新浪返回中文使用 GB18030；kCFStringEncodingGB_18030_2000 = 1586（Apple 稳定常量），
    /// 经 CoreFoundation 换算为 NSStringEncoding 后才能被 String(data:encoding:) 识别。
    private static let gb18030: String.Encoding = {
        let cf = CFStringEncoding(1586)
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
    }()

    private static func readJSON(_ url: URL?) -> [String: [String: String]] {
        guard let url,
              let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: [String: String]]
        else { return [:] }
        return obj
    }

    // MARK: - 代码规范化（纯函数，供 CoreSmoke 断言）

    /// 任意形态代码 → 稳定 key：A股 6 位数字；港股 5 位补零；美股大写。
    /// 这样 "700" / "0700" / "00700" 都能命中同一条学习记录。
    public static func normalizedKey(_ code: String, market: HeatmapMarket) -> String {
        let digits = code.filter { $0.isNumber }
        switch market {
        case .a:
            return digits.count >= 6 ? String(digits.prefix(6)) : digits
        case .hk:
            guard let n = Int(digits) else { return code.uppercased() }
            return String(format: "%05d", n)
        case .us:
            return code.uppercased()
        }
    }

    /// 新浪行情接口符号：A股 6/9→sh，8/4→bj，其余→sz；港股 hk + 5 位代码。
    public static func sinaSymbol(_ code: String, market: HeatmapMarket) -> String? {
        let key = normalizedKey(code, market: market)
        switch market {
        case .a:
            guard key.count == 6, let first = key.first else { return nil }
            let prefix: String
            switch first {
            case "6", "9": prefix = "sh"
            case "8", "4": prefix = "bj"
            default:       prefix = "sz"
            }
            return prefix + key
        case .hk:
            return "hk" + key
        case .us:
            return nil
        }
    }

    /// 新浪批量行情 URL（一次请求带回全部股票的中文名）。
    public static func sinaBatchURL(symbols: [String]) -> URL? {
        guard !symbols.isEmpty,
              let list = symbols.joined(separator: ",")
                .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)
        else { return nil }
        return URL(string: "https://hq.sinajs.cn/list=\(list)")
    }

    /// 解析 `var hq_str_sh600519="贵州茅台,...";` → ["600519": "贵州茅台"]。
    /// 非 CJK 名称（停牌/指数/异常返回）直接忽略，避免污染学习表。
    public static func parseSinaQuotes(_ text: String, market: HeatmapMarket) -> [String: String] {
        var out: [String: String] = [:]
        let marker = "hq_str_"
        for raw in text.split(whereSeparator: { $0 == ";" || $0 == "\n" }) {
            let chunk = String(raw)
            guard let r = chunk.range(of: marker) else { continue }
            let tail = chunk[r.upperBound...]
            let symbol = String(tail.prefix(while: { $0 != "=" && $0 != "\"" && !$0.isWhitespace }))
            guard let q1 = tail.firstIndex(of: "\""),
                  let q2 = tail.lastIndex(of: "\""), q1 < q2 else { continue }
            let payload = String(tail[tail.index(after: q1)..<q2])
            // 新浪 A股首字段即中文名；港股首字段是英文名（实测 "TENCENT,腾讯控股,341.000,..."）。
            // 统一在前几段中取第一个含汉字的字段，兼容两种格式与后续字段变化。
            var name = ""
            for field in payload.split(separator: ",", maxSplits: 4,
                                       omittingEmptySubsequences: false).prefix(3) {
                let candidate = String(field).trimmingCharacters(in: .whitespacesAndNewlines)
                if containsCJK(candidate) { name = candidate; break }
            }
            guard !name.isEmpty else { continue }
            let digits = symbol.filter { $0.isNumber }
            guard !digits.isEmpty else { continue }
            out[normalizedKey(digits, market: market)] = name
        }
        return out
    }

    /// 是否含中日韩汉字（用于拒绝英文名/占位符）。
    private static func containsCJK(_ s: String) -> Bool {
        for u in s.unicodeScalars {
            let v = u.value
            if (0x3400...0x4DBF).contains(v) || (0x4E00...0x9FFF).contains(v)
                || (0xF900...0xFAFF).contains(v) { return true }
        }
        return false
    }

    // MARK: - 查询（同步，纯内存）

    /// 用户覆盖 > 自动学习。未命中返回 nil，由 HeatmapChineseNames 回退静态底表。
    public static func name(for code: String, market: HeatmapMarket) -> String? {
        let key = normalizedKey(code, market: market)
        lock.lock(); defer { lock.unlock() }
        if let n = custom[market.rawValue]?[key] { return n }
        return learned[market.rawValue]?[key]
    }

    // MARK: - 学习

    /// 记录一条代码→中文名映射。`persist=false` 供离线测试，不写用户目录。
    @discardableResult
    private static func store(key: String, name: String,
                              market: HeatmapMarket, persist: Bool) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, containsCJK(trimmed) else { return false }
        lock.lock()
        var table = learned[market.rawValue] ?? [:]
        if table[key] == trimmed { lock.unlock(); return false }
        table[key] = trimmed
        learned[market.rawValue] = table
        if persist { dirty = true }
        lock.unlock()
        if persist { schedulePersist() }
        return true
    }

    /// 手工学习入口（如 UI / 脚本补映射）。
    public static func learn(code: String, name: String,
                             market: HeatmapMarket, persist: Bool = true) {
        guard market != .us else { return }
        _ = store(key: normalizedKey(code, market: market),
                  name: name, market: market, persist: persist)
    }

    private static func schedulePersist() {
        persistQueue.async {
            Thread.sleep(forTimeInterval: 0.6)   // 批量学习时合并为一次写入
            lock.lock()
            guard dirty else { lock.unlock(); return }
            let snapshot = learned
            dirty = false
            lock.unlock()
            guard let dir,
                  let data = try? JSONSerialization.data(withJSONObject: snapshot,
                                                         options: [.prettyPrinted, .sortedKeys])
            else { return }
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try? data.write(to: dir.appendingPathComponent(learnedFile), options: .atomic)
        }
    }

    // MARK: - 联网补全（仅后台线程调用）

    /// 为静态表缺失的代码自动补全中文名，返回新增条数。
    /// 按市值降序最多处理 `limit` 只，避免极端情况下拖慢刷新。
    @discardableResult
    public static func ensureNames(for stocks: [HeatmapStock],
                                   market: HeatmapMarket, limit: Int = 24) -> Int {
        guard market != .us else { return 0 }
        var unknown: [(code: String, cap: Double)] = []
        var seen = Set<String>()
        for s in stocks {
            guard HeatmapChineseNames.name(for: s.code, market: market) == nil else { continue }
            let key = normalizedKey(s.code, market: market)
            if seen.insert(key).inserted { unknown.append((s.code, s.marketCap)) }
        }
        guard !unknown.isEmpty else { return 0 }
        let targets = Array(unknown.sorted { $0.cap > $1.cap }.prefix(max(0, limit)))
        var learnedCount = 0

        // 1) 新浪批量反查：一次请求覆盖全部未知代码
        let symbols = targets.compactMap { sinaSymbol($0.code, market: market) }
        var hitKeys = Set<String>()
        if let url = sinaBatchURL(symbols: symbols),
           let text = fetch(url, encoding: gb18030, referer: "https://finance.sina.com.cn") {
            for (key, name) in parseSinaQuotes(text, market: market) {
                if store(key: key, name: name, market: market, persist: true) {
                    learnedCount += 1
                    hitKeys.insert(key)
                }
            }
        }

        // 2) 腾讯 smartbox 兜底：仅补新浪未覆盖的前 8 只，控制请求数
        for t in targets.prefix(8) {
            let key = normalizedKey(t.code, market: market)
            if hitKeys.contains(key) { continue }
            guard let pct = t.code.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
                  let url = URL(string: String(format: SymbolSearch.endpoint, pct)),
                  let text = fetch(url, encoding: .utf8, referer: nil) else { continue }
            let hit = SymbolSearch.parse(text).first {
                normalizedKey($0.code, market: market) == key && containsCJK($0.name)
            }
            if let hit, store(key: key, name: hit.name, market: market, persist: true) {
                learnedCount += 1
            }
        }
        return learnedCount
    }

    private static func fetch(_ url: URL, encoding: String.Encoding, referer: String?) -> String? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 5
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36",
                     forHTTPHeaderField: "User-Agent")
        if let referer { req.setValue(referer, forHTTPHeaderField: "Referer") }
        let sem = DispatchSemaphore(value: 0)
        var out: String?
        URLSession.shared.dataTask(with: req) { data, _, _ in
            defer { sem.signal() }
            guard let data else { return }
            out = String(data: data, encoding: encoding)
                ?? String(data: data, encoding: .utf8)
                ?? String(decoding: data, as: UTF8.self)
        }.resume()
        _ = sem.wait(timeout: .now() + 6)
        return out
    }
}
