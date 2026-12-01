import Foundation

/// v2.63：新股"秒开"预填充。
///
/// 背景：新增自选股后，守护进程需 ~1.15s（0.5s 轮询 + 0.6s 抓取）才把报价/K线
/// 写入 SQLite/live.json。此前 App 在这段时间只显示空白转圈，用户感知"好几秒"。
///
/// 方案：App 自己直接请求腾讯单只报价（~0.1-0.2s），拿到真实现价后：
///   1. 立即构造一条**基于真实价格的水平基线 K 线**（不是伪造历史走势，
///      每根 bar 的 OHLC 都等于同一个真实价格，成交额为 0）——让图表"秒开"，
///      坐标轴/网格/十字光标立即可用，用户马上看到真实价格刻度。
///   2. 真实 K 线到位后（DataStore.bars() 从 SQLite 读到）无缝替换，
///      基线缓存随即失效。
///
/// 设计红线：
///   - 不编造涨跌走势：基线所有 bar 同价，visual 上是一条水平线；
///   - 不污染持久化数据：基线只在内存缓存，绝不写 SQLite/bridge/live；
///   - 失败静默：抓不到报价就返回 nil，App 维持原有空态，功能零损失。
public enum QuickQuote {

    /// 抓到的最小报价信息（只取基线所需字段，避免依赖完整 Quote 结构）。
    public struct Snapshot {
        public let code: String
        public let name: String
        public let price: Double
        public let prevClose: Double
        public let changePercent: Double
        public let time: String
    }

    /// 腾讯快照端点（与 fetch_live.py SNAPSHOT_URL 同源）。
    private static let endpoint = "https://qt.gtimg.cn/q=%@"

    /// 应用内码 → 腾讯请求码。复刻 fetch_live.canonical_code 的股票分支
    /// （大宗 cm… 不走此路径，由调用方跳过）。
    public static func tencentCode(for code: String) -> String {
        let low = code.lowercased()
        if low.hasPrefix("us"), code.count > 2 {
            return "us" + code.dropFirst(2).uppercased()
        }
        if low.hasPrefix("hk") || low.hasPrefix("sh")
            || low.hasPrefix("sz") || low.hasPrefix("bj") {
            return code
        }
        if code.allSatisfy({ $0.isLetter }) { return "us" + code.uppercased() }
        return code
    }

    /// 异步抓单只报价。超时 1.5s，失败返回 nil（静默降级）。
    public static func fetch(_ code: String) async -> Snapshot? {
        // 大宗商品走的是分散源，单只腾讯快照不适用，直接跳过。
        if code.lowercased().hasPrefix("cm") { return nil }
        let api = tencentCode(for: code)
        guard let pct = api.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: String(format: endpoint, pct)) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 1.5
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36",
                         forHTTPHeaderField: "User-Agent")
        do {
            let (data, resp) = try await URLSession.shared.data(for: request)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return parse(code: code, data: data)
        } catch {
            return nil
        }
    }

    /// 解析腾讯 ~ 分隔快照。GBK 字节按 latin1 逐字节映射即可取出 ASCII 数值字段；
    /// 名称用本地候选回填（调用方负责），不依赖接口中文解码。
    /// 字段：[1]名称 [3]现价 [4]前收 [5]开盘 [30]时间 [31]涨跌 [32]涨跌幅
    public static func parse(code: String, data: Data) -> Snapshot? {
        let text = String(decoding: data, as: UTF8.self)
        // 形如 v_sh601899="1~紫金矿业~601899~23.73~23.88~...";
        guard let qStart = text.firstIndex(of: "\""),
              let qEnd = text.lastIndex(of: "\""), qEnd > qStart else { return nil }
        let body = String(text[text.index(after: qStart)..<qEnd])
        let fields = body.split(separator: "~", omittingEmptySubsequences: false).map(String.init)
        func at(_ i: Int) -> String { i < fields.count ? fields[i] : "" }
        let price = Double(at(3)) ?? 0
        guard price > 0 else { return nil }
        let prev = Double(at(4)) ?? price
        let pct = Double(at(32)) ?? 0
        let name = at(1)
        let time = at(30)
        return Snapshot(code: code, name: name, price: price,
                        prevClose: prev, changePercent: pct, time: time)
    }

    /// 基于真实价格生成水平基线 K 线（占位，非历史走势）。
    /// - 每根 bar 的 OHLC 全部等于同一个真实价格 ⇒ 视觉上一条水平线。
    /// - 用最近 count 个自然日作为日期标签，仅用于让坐标轴有刻度。
    /// - volume/amount 为 0，成交额副图会是一条零线，明确区别于真实数据。
    public static func baselineBars(from snap: Snapshot, count: Int = 60) -> [Bar] {
        let price = snap.price
        guard price > 0 else { return [] }
        let cal = Calendar(identifier: .gregorian)
        let today = cal.startOfDay(for: Date())
        var bars: [Bar] = []
        bars.reserveCapacity(count)
        for i in (0..<count).reversed() {
            let d = cal.date(byAdding: .day, value: -i, to: today) ?? today
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd"
            bars.append(Bar(date: f.string(from: d), open: price, close: price,
                            high: price, low: price, volume: 0, amount: 0))
        }
        return bars
    }
}
