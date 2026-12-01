import Foundation

// MARK: - 技术指标引擎（纯函数 · 无 UI / 无网络依赖 · 可离线断言）

/// 副图指标类型。
public enum IndicatorKind: String, CaseIterable, Identifiable, Codable {
    case macd
    case kdj
    case rsi

    public var id: String { rawValue }

    /// UI 显示名（与主流看盘软件一致）。
    public var label: String {
        switch self {
        case .macd: return "MACD"
        case .kdj:  return "KDJ"
        case .rsi:  return "RSI"
        }
    }

    /// 默认参数说明（显示在副图标题栏）。
    public var params: String {
        switch self {
        case .macd: return "12,26,9"
        case .kdj:  return "9,3,3"
        case .rsi:  return "6,12,24"
        }
    }

    /// 启动时可通过环境变量 `QT_DEFAULT_INDICATOR=macd|kdj|rsi` 指定默认打开的指标副图。
    /// 未设置时返回 nil —— 即默认不显示任何指标副图，保持既有观感。
    /// 该入口用于自动化回归验证与演示场景，不影响普通用户的默认体验。
    public static var launchDefault: IndicatorKind? {
        guard let raw = ProcessInfo.processInfo.environment["QT_DEFAULT_INDICATOR"]?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased(), !raw.isEmpty else { return nil }
        return IndicatorKind(rawValue: raw)
    }

    /// 记忆「上次选择的指标副图」的偏好键。
    public static let preferenceKey = "lastIndicator"

    /// 启动时的指标选择：环境变量 > 上次选择（持久化） > 无。
    /// 首次使用（无历史偏好）返回 nil，即默认不显示指标副图。
    public static func initialSelection(defaults: UserDefaults = .standard) -> IndicatorKind? {
        if let forced = launchDefault { return forced }
        guard let raw = defaults.string(forKey: preferenceKey)?.lowercased(), !raw.isEmpty else { return nil }
        return IndicatorKind(rawValue: raw)
    }

    /// 持久化当前选择，便于下次启动延续用户习惯。
    public static func persistSelection(_ kind: IndicatorKind?, defaults: UserDefaults = .standard) {
        defaults.set(kind?.rawValue, forKey: preferenceKey)
    }
}

public struct MACDValue: Equatable {
    public let dif: Double
    public let dea: Double
    public let hist: Double
}

public struct KDJValue: Equatable {
    public let k: Double
    public let d: Double
    public let j: Double
}

/// 指标计算结果：统一的折线 / 柱状 / 参考线表示，供几何层与 UI 层共用，
/// 避免"算出来的值"与"画出来的线"两处口径漂移。
public struct IndicatorSeries {
    public let kind: IndicatorKind
    /// 折线序列（每条等长，nil = 该位置无值）。
    public let lines: [[Double?]]
    /// 柱状序列（MACD 柱），等长，nil = 无值。
    public let bars: [Double?]
    /// 参考水平线（如 RSI 的 30 / 70）。
    public let references: [Double]
    /// 是否包含 0 轴（MACD 柱以 0 为基准）。
    public let zeroBased: Bool

    public var count: Int { lines.first?.count ?? bars.count }
}

public enum Indicators {

    // MARK: EMA

    /// 指数移动平均。index < period-1 无值；index == period-1 为前 period 项 SMA（播种）。
    /// 采用 SMA 播种而非「首值种子」，避免长序列首端漂移，与 TradingView / pandas-ta 口径一致。
    public static func ema(_ values: [Double], period: Int) -> [Double?] {
        guard period > 0, values.count >= period else {
            return [Double?](repeating: nil, count: values.count)
        }
        var out = [Double?](repeating: nil, count: values.count)
        let alpha = 2.0 / Double(period + 1)
        var seed = 0.0
        for i in 0..<period { seed += values[i] }
        var prev = seed / Double(period)
        out[period - 1] = prev
        for i in period..<values.count {
            prev = alpha * values[i] + (1 - alpha) * prev
            out[i] = prev
        }
        return out
    }

    // MARK: MACD

    /// MACD(12,26,9)：DIF = EMA(fast) - EMA(slow)；DEA = EMA(DIF, signal)；柱 = (DIF - DEA) × 2。
    /// 国内平台柱体惯例为 ×2（海外平台为 DIF-DEA），此处与通达信/同花顺保持一致。
    public static func macd(closes: [Double],
                            fast: Int = 12, slow: Int = 26, signal: Int = 9) -> [MACDValue?] {
        guard !closes.isEmpty, fast > 0, slow > fast, signal > 0 else {
            return [MACDValue?](repeating: nil, count: closes.count)
        }
        let ef = ema(closes, period: fast)
        let es = ema(closes, period: slow)
        // DIF 子序列：仅取两端 EMA 均就绪的位置
        var idxs: [Int] = []
        var difs: [Double] = []
        for i in 0..<closes.count {
            if let a = ef[i], let b = es[i] { idxs.append(i); difs.append(a - b) }
        }
        var out = [MACDValue?](repeating: nil, count: closes.count)
        guard difs.count >= signal else { return out }
        let deas = ema(difs, period: signal)
        for (k, idx) in idxs.enumerated() {
            guard let dea = deas[k] else { continue }
            let dif = difs[k]
            out[idx] = MACDValue(dif: dif, dea: dea, hist: 2 * (dif - dea))
        }
        return out
    }

    // MARK: KDJ

    /// KDJ(9,3,3)：RSV = (C - LLV(L,N)) / (HHV(H,N) - LLV(L,N)) × 100；
    /// K = SMA(RSV, kSmooth, 1)，D = SMA(K, dSmooth, 1)，J = 3K - 2D。K/D 以 50 播种。
    public static func kdj(highs: [Double], lows: [Double], closes: [Double],
                            period: Int = 9, kSmooth: Int = 3, dSmooth: Int = 3) -> [KDJValue?] {
        let n = min(highs.count, min(lows.count, closes.count))
        guard n > 0, period > 0, kSmooth > 0, dSmooth > 0 else {
            return [KDJValue?](repeating: nil, count: closes.count)
        }
        var out = [KDJValue?](repeating: nil, count: closes.count)
        var k = 50.0, d = 50.0
        let ka = Double(kSmooth - 1) / Double(kSmooth)
        let da = Double(dSmooth - 1) / Double(dSmooth)
        for i in 0..<n {
            guard i >= period - 1 else { continue }
            var hh = -Double.greatestFiniteMagnitude
            var ll = Double.greatestFiniteMagnitude
            for j in (i - period + 1)...i {
                if highs[j] > hh { hh = highs[j] }
                if lows[j] < ll { ll = lows[j] }
            }
            let denom = hh - ll
            let rsv = denom > 0 ? (closes[i] - ll) / denom * 100.0 : 50.0
            k = ka * k + (1 - ka) * rsv
            d = da * d + (1 - da) * k
            out[i] = KDJValue(k: k, d: d, j: 3 * k - 2 * d)
        }
        return out
    }

    // MARK: RSI

    /// RSI(N)：Wilder 平滑。index < N 无值，index == N 起有值。
    public static func rsi(closes: [Double], period: Int = 14) -> [Double?] {
        guard period > 0, closes.count > period else {
            return [Double?](repeating: nil, count: closes.count)
        }
        var out = [Double?](repeating: nil, count: closes.count)
        var gain = 0.0, loss = 0.0
        for i in 1..<period {
            let d = closes[i] - closes[i - 1]
            if d >= 0 { gain += d } else { loss -= d }
        }
        var avgGain = gain / Double(period)
        var avgLoss = loss / Double(period)
        out[period] = rsiValue(avgGain, avgLoss)
        for i in (period + 1)..<closes.count {
            let d = closes[i] - closes[i - 1]
            let g = d > 0 ? d : 0.0
            let l = d < 0 ? -d : 0.0
            avgGain = (avgGain * Double(period - 1) + g) / Double(period)
            avgLoss = (avgLoss * Double(period - 1) + l) / Double(period)
            out[i] = rsiValue(avgGain, avgLoss)
        }
        return out
    }

    private static func rsiValue(_ avgGain: Double, _ avgLoss: Double) -> Double {
        if avgLoss == 0 { return avgGain == 0 ? 50 : 100 }
        let rs = avgGain / avgLoss
        return 100 - 100 / (1 + rs)
    }

    // MARK: 统一序列构造

    /// 把 K 线序列转成统一的三种指标之一。
    public static func series(_ kind: IndicatorKind, bars: [Bar]) -> IndicatorSeries {
        let closes = bars.map { $0.close }
        switch kind {
        case .macd:
            let m = macd(closes: closes)
            return IndicatorSeries(
                kind: kind,
                lines: [m.map { $0?.dif }, m.map { $0?.dea }],
                bars: m.map { $0?.hist },
                references: [0],
                zeroBased: true)
        case .kdj:
            let k = kdj(highs: bars.map { $0.high }, lows: bars.map { $0.low }, closes: closes)
            return IndicatorSeries(
                kind: kind,
                lines: [k.map { $0?.k }, k.map { $0?.d }, k.map { $0?.j }],
                bars: [],
                references: [50],
                zeroBased: false)
        case .rsi:
            // RSI6 / RSI12 / RSI24 三线，与国内看盘软件默认一致
            let r6 = rsi(closes: closes, period: 6)
            let r12 = rsi(closes: closes, period: 12)
            let r24 = rsi(closes: closes, period: 24)
            return IndicatorSeries(
                kind: kind,
                lines: [r6, r12, r24],
                bars: [],
                references: [30, 50, 70],
                zeroBased: false)
        }
    }

    /// 副图标题栏文案：显示光标所在（或可见末根）的指标值。
    public static func summary(_ kind: IndicatorKind, bars: [Bar], index: Int) -> String {
        guard !bars.isEmpty, index >= 0, index < bars.count else { return "" }
        switch kind {
        case .macd:
            let m = macd(closes: bars.map { $0.close })
            guard let v = m[index] else { return "MACD 数据不足" }
            return String(format: "DIF:%.3f  DEA:%.3f  MACD:%.3f", v.dif, v.dea, v.hist)
        case .kdj:
            let k = kdj(highs: bars.map { $0.high }, lows: bars.map { $0.low }, closes: bars.map { $0.close })
            guard let v = k[index] else { return "KDJ 数据不足" }
            return String(format: "K:%.2f  D:%.2f  J:%.2f", v.k, v.d, v.j)
        case .rsi:
            let closes = bars.map { $0.close }
            guard let r6 = rsi(closes: closes, period: 6)[index],
                  let r12 = rsi(closes: closes, period: 12)[index] else { return "RSI 数据不足" }
            let r24 = rsi(closes: closes, period: 24)[index]
            if let r24 {
                return String(format: "RSI6:%.2f  RSI12:%.2f  RSI24:%.2f", r6, r12, r24)
            }
            return String(format: "RSI6:%.2f  RSI12:%.2f", r6, r12)
        }
    }

    /// 从**已计算**的序列取某根的显示文案（避免标题栏刷新时重复计算 EMA/KDJ）。
    public static func summary(_ series: IndicatorSeries, index: Int) -> String {
        func value(_ line: [Double?], _ i: Int) -> Double? {
            guard i >= 0, i < line.count else { return nil }
            return line[i]
        }
        switch series.kind {
        case .macd:
            guard let dif = value(series.lines.first ?? [], index),
                  let dea = value(series.lines.count > 1 ? series.lines[1] : [], index) else {
                return "MACD 数据不足"
            }
            let hist = (index < series.bars.count ? series.bars[index] : nil) ?? 0
            return String(format: "DIF:%.3f  DEA:%.3f  MACD:%.3f", dif, dea, hist)
        case .kdj:
            guard let k = value(series.lines.first ?? [], index),
                  let d = value(series.lines.count > 1 ? series.lines[1] : [], index),
                  let j = value(series.lines.count > 2 ? series.lines[2] : [], index) else {
                return "KDJ 数据不足"
            }
            return String(format: "K:%.2f  D:%.2f  J:%.2f", k, d, j)
        case .rsi:
            guard let r6 = value(series.lines.first ?? [], index),
                  let r12 = value(series.lines.count > 1 ? series.lines[1] : [], index) else {
                return "RSI 数据不足"
            }
            if let r24 = value(series.lines.count > 2 ? series.lines[2] : [], index) {
                return String(format: "RSI6:%.2f  RSI12:%.2f  RSI24:%.2f", r6, r12, r24)
            }
            return String(format: "RSI6:%.2f  RSI12:%.2f", r6, r12)
        }
    }
}
