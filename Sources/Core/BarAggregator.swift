import Foundation

/// K线周期：日/周/月/季/年。用于把日K聚合为更长周期。
public enum BarPeriod: String, CaseIterable, Identifiable {
    case day = "日K"
    case week = "周K"
    case month = "月K"
    case quarter = "季K"
    case year = "年K"
    public var id: String { rawValue }
}

/// 纯函数式日K聚合器，无副作用、可独立测试。
public enum BarAggregator {
    /// 从 date 字符串(yyyy-MM-dd)提取分组键。
    private static func groupKey(_ date: String, period: BarPeriod) -> String {
        switch period {
        case .day:
            return date
        case .week:
            // ISO 8601 周：用年+周序号，保证跨年周归属正确
            let parts = date.split(separator: "-").compactMap { Int($0) }
            guard parts.count == 3,
                  let y = parts[safe: 0], let m = parts[safe: 1], let d = parts[safe: 2],
                  let iso = isoWeekYear(y: y, m: m, d: d) else { return date }
            return String(format: "%04d-W%02d", iso.year, iso.week)
        case .month:
            return String(date.prefix(7))            // 2026-11
        case .quarter:
            let parts = date.split(separator: "-").compactMap { Int($0) }
            guard let y = parts[safe: 0], let m = parts[safe: 1] else { return date }
            return String(format: "%04d-Q%d", y, (m - 1) / 3 + 1)
        case .year:
            return String(date.prefix(4))            // 2026
        }
    }

    /// 计算 ISO 8601 周所在的年与周序号。
    private static func isoWeekYear(y: Int, m: Int, d: Int) -> (year: Int, week: Int)? {
        var cal = Calendar(identifier: .gregorian)
        cal.firstWeekday = 2  // 周一
        cal.minimumDaysInFirstWeek = 4
        guard let date = cal.date(from: DateComponents(year: y, month: m, day: d)) else { return nil }
        let week = cal.component(.weekOfYear, from: date)
        let weekYear = cal.component(.yearForWeekOfYear, from: date)
        return (weekYear, week)
    }

    /// 把日K数组聚合为指定周期。输入可按日期任意顺序，输出按日期升序。
    /// 聚合规则：开=组内首根开、高=组内最高、低=组内最低、收=组内末根收、量=求和。
    public static func aggregate(_ bars: [Bar], period: BarPeriod) -> [Bar] {
        guard period != .day, !bars.isEmpty else {
            return bars.sorted { $0.date < $1.date }
        }
        let ascending = bars.sorted { $0.date < $1.date }
        var result: [Bar] = []
        var currentKey = ""
        var group: [Bar] = []

        func flush() {
            guard let first = group.first, let last = group.last else { return }
            // 成交额与成交量同为区间累加量：任一根有值则求和，全无则 nil。
            let amountSum = group.reduce(0.0) { $0 + ($1.amount ?? 0) }
            let hasAmount = group.contains { $0.amount != nil }
            result.append(Bar(
                date: first.date,                       // 用组内首日作为标签（升序）
                open: first.open,
                close: last.close,
                high: group.map(\.high).max() ?? first.high,
                low: group.map(\.low).min() ?? first.low,
                volume: group.reduce(0) { $0 + $1.volume },
                amount: hasAmount ? amountSum : nil
            ))
        }

        for b in ascending {
            let key = groupKey(b.date, period: period)
            if key != currentKey {
                flush()
                group = []
                currentKey = key
            }
            group.append(b)
        }
        flush()
        return result
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
