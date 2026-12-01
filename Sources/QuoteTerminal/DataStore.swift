import Foundation

/// Loads the offline seed captured from the 自选股 channel and runs integrity checks.
/// Integrity checks are the "verifiable" core: they cross-check K-line close against quote snapshot.
struct DataStore {
    let seed: Seed

    init(bundle: Bundle = Bundle.module) throws {
        guard let url = bundle.url(forResource: "seed", withExtension: "json") else {
            throw DataError.seedNotFound
        }
        let data = try Data(contentsOf: url)
        do {
            self.seed = try JSONDecoder().decode(Seed.self, from: data)
        } catch {
            throw DataError.decodeFailed(error.localizedDescription)
        }
    }

    /// Ascending by date (oldest first) for rendering.
    func ascendingBars(_ code: String) -> [Bar] {
        (seed.klines[code] ?? []).sorted { $0.date < $1.date }
    }
}

struct CheckResult {
    let name: String
    let passed: Bool
    let detail: String
}

struct Verifier {
    static func run(on store: DataStore) -> [CheckResult] {
        var out: [CheckResult] = []
        let seed = store.seed

        // 1. channel metadata
        out.append(.init(
            name: "数据通道来源",
            passed: seed.source.contains("westock-mcp") && !seed.captured_at.isEmpty,
            detail: "\(seed.source) @ \(seed.captured_at)"
        ))

        // 2. watchlist present
        out.append(.init(
            name: "自选列表载入",
            passed: seed.watchlist.count >= 10,
            detail: "\(seed.watchlist.count) 只自选"
        ))

        // 3. K-line integrity: OHLC ordering + positive volume
        var badBars = 0
        for (code, bars) in seed.klines {
            for b in bars {
                if b.high < max(b.open, b.close) || b.low > min(b.open, b.close) || b.volume <= 0 {
                    badBars += 1
                }
                _ = code
            }
        }
        let totalBars = seed.klines.values.reduce(0) { $0 + $1.count }
        out.append(.init(
            name: "K线 OHLC 合法性",
            passed: badBars == 0 && totalBars >= 100,
            detail: "\(totalBars) 根K线，异常 \(badBars) 根"
        ))

        // 4. cross-check: latest K-line close == quote price (data channel consistency)
        var mismatches: [String] = []
        for (code, quote) in seed.quotes {
            guard let bars = seed.klines[code], let latest = bars.max(by: { $0.date < $1.date }) else {
                continue
            }
            if abs(latest.close - quote.price) > 0.01 {
                mismatches.append("\(code): kline=\(latest.close) quote=\(quote.price)")
            }
        }
        out.append(.init(
            name: "K线/快照交叉校验",
            passed: mismatches.isEmpty && !seed.quotes.isEmpty,
            detail: mismatches.isEmpty
                ? "\(seed.quotes.count) 只标的收盘价与快照一致"
                : mismatches.joined(separator: "; ")
        ))

        // 5. deterministic indicator check (MA5 monotonic inputs non-empty)
        let bars = store.ascendingBars("hk00700")
        let ma5 = MA.average(bars.map(\.close), period: 5)
        let lastMA: Double = ma5.last.flatMap { $0 } ?? 0
        let validMA = ma5.filter { $0 != nil }.count
        out.append(CheckResult(
            name: "指标计算 MA5",
            passed: validMA == bars.count - 4 && lastMA > 0,
            detail: bars.isEmpty ? "无数据" : String(format: "最新 MA5=%.2f, 有效样本=%d/%d", lastMA, validMA, bars.count)
        ))

        return out
    }
}

enum MA {
    static func average(_ values: [Double], period: Int) -> [Double?] {
        guard period > 0 else { return [] }
        var result = [Double?](repeating: nil, count: values.count)
        guard values.count >= period else { return result }
        var sum = 0.0
        for (i, v) in values.enumerated() {
            sum += v
            if i >= period { sum -= values[i - period] }
            if i >= period - 1 { result[i] = sum / Double(period) }
        }
        return result
    }
}
