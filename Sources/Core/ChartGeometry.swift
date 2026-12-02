import Foundation

/// GPU vertex: NDC position + RGBA. Stride 24 bytes.
public struct Vertex {
    public var x: Float = 0, y: Float = 0
    public var r: Float = 0, g: Float = 0, b: Float = 0, a: Float = 1
    public init() {}
    public init(x: Float, y: Float, r: Float, g: Float, b: Float, a: Float = 1) {
        self.x = x; self.y = y; self.r = r; self.g = g; self.b = b; self.a = a
    }
}

public typealias RGBA = (Float, Float, Float)

/// 图表配色方案。深浅两套，随系统外观切换。
public struct ChartPalette {
    public let up: RGBA        // 涨（红）
    public let down: RGBA      // 跌（绿）
    public let grid: RGBA      // 网格
    public let ma5: RGBA       // 均线（保留兼容）
    public let avg: RGBA       // 分时均价线
    public let line: RGBA      // 分时价格线（保留）
    public let cursor: RGBA    // 十字光标
    public let baseline: RGBA  // 昨收基准线
    public let background: RGBA // 绘图区背景
    /// 6 条均线颜色，索引对应 ChartGeometry.maPeriods（5/10/30/60/240/480）。
    public let maColors: [RGBA]

    public init(up: RGBA, down: RGBA, grid: RGBA, ma5: RGBA, avg: RGBA,
                line: RGBA, cursor: RGBA, baseline: RGBA, background: RGBA,
                maColors: [RGBA]? = nil) {
        self.up = up; self.down = down; self.grid = grid; self.ma5 = ma5
        self.avg = avg; self.line = line; self.cursor = cursor
        self.baseline = baseline; self.background = background
        self.maColors = maColors ?? Array(repeating: ma5, count: 6)
    }

    /// 浅色主题（白底，均色取较深饱和色保证可读）
    public static let light = ChartPalette(
        up: (0.90, 0.24, 0.24), down: (0.13, 0.68, 0.42),
        grid: (0.88, 0.89, 0.91), ma5: (0.98, 0.70, 0.10),
        avg: (0.20, 0.55, 0.90), line: (0.20, 0.42, 0.78),
        cursor: (0.45, 0.45, 0.48), baseline: (0.70, 0.71, 0.73),
        background: (0.985, 0.985, 0.985),
        maColors: [
            (0.85, 0.28, 0.72),  // MA5  品红
            (0.92, 0.52, 0.08),  // MA10 橙
            (0.10, 0.52, 0.78),  // MA30 蓝
            (0.12, 0.62, 0.32),  // MA60 绿
            (0.52, 0.28, 0.80),  // MA240 紫
            (0.78, 0.24, 0.24)   // MA480 红棕
        ]
    )

    /// 深色主题：背景深灰，均线提亮保证对比度
    public static let dark = ChartPalette(
        up: (0.94, 0.32, 0.32), down: (0.20, 0.78, 0.48),
        grid: (0.24, 0.26, 0.30), ma5: (0.98, 0.76, 0.22),
        avg: (0.32, 0.62, 0.95), line: (0.35, 0.58, 0.90),
        cursor: (0.62, 0.64, 0.68), baseline: (0.50, 0.53, 0.58),
        background: (0.11, 0.12, 0.14),
        maColors: [
            (1.00, 0.46, 0.86),  // MA5  亮品红
            (1.00, 0.73, 0.30),  // MA10 亮橙
            (0.32, 0.74, 1.00),  // MA30 亮蓝
            (0.32, 0.90, 0.56),  // MA60 亮绿
            (0.76, 0.52, 1.00),  // MA240 亮紫
            (1.00, 0.52, 0.46)   // MA480 亮红
        ]
    )
}

/// Viewport state driven by SwiftUI gestures.
public struct ChartViewport {
    public var zoom: Float = 1.0        // 1 = 默认窗口（baseCount 根）
    public var pan: Float = 1.0         // -1..1，1 = 最新端（默认显示最近数据）
    public var cursor: Int? = nil       // hovered visible-slot index
    /// v2.54：光标横线的垂直微调量（NDC，正=上）。上下键每次 ±0.02，clamp 到绘图区内。
    /// 0 表示横线吸附在 cursor 对应 K 线的收盘价（鼠标 hover 的默认行为）。
    public var cursorYOffset: Float = 0
    /// 默认可见 K 线根数。各周期统一为 60，使切换周期后 K 线间距密度保持一致；
    /// 拉长历史后日/周/月均有足量数据，季/年受数据跨度限制显示实际可得根数。
    public var baseCount: Int = 60
    public init() {}

    /// v2.54：键盘光标水平移动。返回新 cursor（clamp 到可见槽位）。
    /// 无 cursor 时首次进入取中点；delta=+1 右移一根、-1 左移一根。
    public func moveCursor(_ delta: Int, barCount: Int) -> Int? {
        let count = window(barCount).count
        guard count > 0 else { return nil }
        let base = cursor ?? (count / 2)
        return max(0, min(base + delta, count - 1))
    }

    /// v2.54：键盘缩放。factor>1 放大（可见根数减少），<1 缩小；clamp 到 [0.25, 8]。
    public func zoomed(_ factor: Float) -> Float {
        return max(0.25, min(zoom * factor, 8))
    }

    public func window(_ n: Int) -> (start: Int, count: Int) {
        guard n > 1 else { return (0, max(n, 1)) }
        let target = min(n, max(baseCount, 8))
        // 以固定根数而非全序列 n 为基准：zoom=1 显示 60 根，zoom<1 看更多历史，zoom>1 看细节。
        // 关键：可见根数必须始终落在 [1, n]，否则季/年等小样本(n<8)会返回 count>n，
        // 导致控制栏显示根数虚高、光标槽位越界。
        let visible = min(n, max(1, Int(round(Float(target) / max(zoom, 0.25)))))
        let span = n - visible
        // pan=1 → 最新端；pan=0 → 中间；pan=-1 → 最旧端。
        let s = Int(round((pan + 1) / 2 * Float(span)))
        let start = max(0, min(s, span))
        return (start, visible)
    }
}

/// v2.54：K线键盘导航动作（方向与缩放），由 NSView keyDown 产生、App 层消费。
public enum ChartKeyAction: Equatable {
    case moveCursor(Int)   // ±1 根 K线
    case moveVertical(Int) // ±1 步横线微调
    case zoomIn
    case zoomOut
    case reset             // 恢复默认缩放与光标吸附
}

/// macOS keyCode → 动作（纯函数，便于 CoreSmoke 校验按键映射）。
/// 键位：←123 →124 ↑126 ↓125 Z(6)=放大 X(7)=缩小 0(29/82)=复位。
public enum ChartKeyMap {
    public static func action(forKeyCode code: UInt16) -> ChartKeyAction? {
        switch code {
        case 123: return .moveCursor(-1)
        case 124: return .moveCursor(1)
        case 126: return .moveVertical(1)
        case 125: return .moveVertical(-1)
        case 6:   return .zoomIn     // Z
        case 7:   return .zoomOut    // X
        case 29, 82: return .reset   // 主键盘/小键盘 0
        default:  return nil
        }
    }
}

/// Pure geometry builder — no Metal dependency, unit-testable.
public enum ChartGeometry {

    /// K 线均线周期（日/周/月/季/年 K 线均按当前周期根数计算）。
    public static let maPeriods: [Int] = [5, 10, 30, 60, 240, 480]

    // MARK: - 绘图区边界（NDC）
    // 左/下预留给坐标轴文字，右/上适度内收，避免首尾 K 线贴边。
    public static let plotLeft: Float = -0.82
    public static let plotRight: Float = 0.92
    public static let plotTop: Float = 0.88
    public static let plotBottom: Float = -0.76

    /// 固定 K 线半宽（NDC）。以日线 60 根、绘图区宽 (plotRight-plotLeft) 为基准：
    /// 半宽约为单根间距的 32%，使日/周/月/季/年切换与缩放时粗细完全不变。
    public static let candleHalfWidth: Float = 0.0093

    public static func rect(_ v: inout [Vertex], _ x0: Float, _ y0: Float,
                            _ x1: Float, _ y1: Float, _ c: RGBA) {
        let p0 = Vertex(x: x0, y: y0, r: c.0, g: c.1, b: c.2, a: 1)
        let p1 = Vertex(x: x1, y: y0, r: c.0, g: c.1, b: c.2, a: 1)
        let p2 = Vertex(x: x0, y: y1, r: c.0, g: c.1, b: c.2, a: 1)
        let p3 = Vertex(x: x1, y: y1, r: c.0, g: c.1, b: c.2, a: 1)
        v.append(contentsOf: [p0, p1, p2, p1, p3, p2])
    }

    public static func segment(_ v: inout [Vertex], _ ax: Float, _ ay: Float,
                               _ bx: Float, _ by: Float, _ half: Float, _ c: RGBA) {
        let dx = bx - ax, dy = by - ay
        let len = max(sqrtf(dx * dx + dy * dy), 0.000001)
        let nx = -dy / len * half, ny = dx / len * half
        let p0 = Vertex(x: ax + nx, y: ay + ny, r: c.0, g: c.1, b: c.2, a: 1)
        let p1 = Vertex(x: bx + nx, y: by + ny, r: c.0, g: c.1, b: c.2, a: 1)
        let p2 = Vertex(x: ax - nx, y: ay - ny, r: c.0, g: c.1, b: c.2, a: 1)
        let p3 = Vertex(x: bx - nx, y: by - ny, r: c.0, g: c.1, b: c.2, a: 1)
        v.append(contentsOf: [p0, p1, p2, p1, p3, p2])
    }

    /// 当前视口内的可见 K 线，供几何与坐标刻度共用，保证一一对应。
    /// 返回普通 Array（从 0 起索引）：pan 默认落在最新端时 startIndex 不再是 0，
    /// 若返回 ArraySlice，刻度里的 s[0] 与十字光标的 slice[cursor] 会越界崩溃。
    private static func visibleSlice(_ bars: [Bar], viewport: ChartViewport) -> [Bar] {
        let n = bars.count
        guard n > 1 else { return bars }
        let (start, count) = viewport.window(n)
        let end = min(start + count, n)
        guard start < end else { return bars }
        return Array(bars[start..<end])
    }

    /// 可见窗口内 K 线的日期数组（供副图按时间轴对齐）。
    public static func visibleSliceDates(_ bars: [Bar], viewport: ChartViewport) -> [String] {
        visibleSlice(bars, viewport: viewport).map(\.date)
    }

    /// 可见 K 线的价格区间 (lo, hi)。只按 K 线自身高低点缩放（与主流行情软件一致）：
    /// 长期均线（MA240/480）可能远离现价，若纳入会把 K 线压扁，故不纳入；
    /// 超出绘图区的均线由 candles 裁剪到边界，保证 K 线始终可读。
    public static func visibleRange(_ bars: [Bar], viewport: ChartViewport) -> (lo: Double, hi: Double) {
        let s = visibleSlice(bars, viewport: viewport)
        guard let hi = s.map(\.high).max(), let lo = s.map(\.low).min() else { return (0, 1) }
        return (lo, hi)
    }

    /// 可见窗口的价格档位（含最高/最低，共 5 档，从高到低），供 UI 绘制 Y 轴标签。
    public static func priceLevels(_ bars: [Bar], viewport: ChartViewport) -> [Double] {
        let (lo, hi) = visibleRange(bars, viewport: viewport)
        let span = max(hi - lo, 1e-4)
        return (0...4).reversed().map { lo + span * Double($0) / 4 }
    }

    /// 可见窗口的时间刻度（NDC x + 标签），按周期格式化，供 UI 绘制 X 轴标签。
    public static func timeMarks(_ bars: [Bar], viewport: ChartViewport,
                                 period: BarPeriod) -> [(x: Float, label: String)] {
        let s = visibleSlice(bars, viewport: viewport)
        let m = s.count
        guard m > 0 else { return [] }
        let slots = min(5, m)
        guard slots > 0 else { return [] }
        return (0..<slots).map { k in
            let i = slots == 1 ? 0 : Int(round(Double(k) * Double(m - 1) / Double(slots - 1)))
            let x = plotLeft + (Float(i) / Float(max(m - 1, 1))) * (plotRight - plotLeft)
            return (x, dateLabel(s[i].date, period: period))
        }
    }

    private static func dateLabel(_ raw: String, period: BarPeriod) -> String {
        let d = String(raw.prefix(10))
        switch period {
        case .day, .week:
            return String(d.suffix(5))          // MM-dd
        case .month:
            return String(d.prefix(7))          // yyyy-MM
        case .quarter:
            let p = d.split(separator: "-").compactMap { Int($0) }
            if p.count >= 2 {
                return String(format: "%04d Q%d", p[0], (p[1] - 1) / 3 + 1)
            }
            return d
        case .year:
            return String(d.prefix(4))          // yyyy
        }
    }

    /// Build candlestick vertices with grid + 6 MAs + optional crosshair.
    /// 使用默认全高绘图区（兼容旧调用/CoreSmoke）。
    public static func candles(_ bars: [Bar], viewport: ChartViewport,
                               palette: ChartPalette = .light) -> [Vertex] {
        candles(bars, viewport: viewport, palette: palette,
                top: plotTop, bottom: plotBottom)
    }

    /// 可指定垂直区间的蜡烛构建（供三分区布局使用）。
    /// v2.56：includeCursor=false 时不绘制十字光标，改由 `cursorOverlay` 单独叠加，
    /// 以便交互期只重算光标而不重建全部蜡烛几何。
    public static func candles(_ bars: [Bar], viewport: ChartViewport,
                               palette: ChartPalette = .light,
                               top: Float, bottom: Float,
                               includeCursor: Bool = true) -> [Vertex] {
        var v: [Vertex] = []
        guard bars.count > 1 else { return v }
        let slice = visibleSlice(bars, viewport: viewport)
        let m = slice.count
        guard m > 0 else { return v }
        let (start, _) = viewport.window(bars.count)

        let (lo, hi) = visibleRange(bars, viewport: viewport)
        let span = max(hi - lo, 1e-4)
        let xAt: (Int) -> Float = { plotLeft + (Float($0) / Float(max(m - 1, 1))) * (plotRight - plotLeft) }
        let rawY: (Double) -> Float = { bottom + Float(($0 - lo) / span) * (top - bottom) }
        // 蜡烛用真实 y；均线用裁剪 y（长期均线出界时贴绘图区边界，不侵入坐标轴）。
        let yAt: (Double) -> Float = rawY
        let maY: (Double) -> Float = { min(max(rawY($0), bottom + 0.002), top - 0.002) }

        for k in 1..<4 {
            let y = bottom + Float(k) / 4 * (top - bottom)
            rect(&v, plotLeft, y - 0.0012, plotRight, y + 0.0012, palette.grid)
        }
        // 固定半宽：跨周期、跨缩放保持一致，不再随可见根数变化。
        let halfW = candleHalfWidth
        let wickW = max(halfW * 0.12, 0.0012)

        for (i, b) in slice.enumerated() {
            let cx = xAt(i)
            let c = b.close >= b.open ? palette.up : palette.down
            rect(&v, cx - wickW, yAt(b.low), cx + wickW, yAt(b.high), c)
            rect(&v, cx - halfW, min(yAt(b.open), yAt(b.close)),
                 cx + halfW, max(yAt(b.open), yAt(b.close)), c)
        }

        // 均线：基于完整周期序列计算（窗口首根准确、缩放平移不跳变），只绘制可见段。
        let closes = bars.map(\.close)
        for (idx, p) in maPeriods.enumerated() {
            guard idx < palette.maColors.count else { break }
            let ma = MA.average(closes, period: p)
            let color = palette.maColors[idx]
            var px: Float = 0, py: Float = 0, have = false
            for i in start..<min(start + m, ma.count) {
                guard let val = ma[i] else { continue }
                let x = xAt(i - start), y = maY(val)
                if have { segment(&v, px, py, x, y, 0.0016, color) }
                px = x; py = y; have = true
            }
        }

        if includeCursor, let cur = viewport.cursor, cur >= 0, cur < m {
            let cx = xAt(cur)
            rect(&v, cx - 0.0012, bottom, cx + 0.0012, top, palette.cursor)
            let price = slice[cur].close
            // v2.54：上下键微调横线位置（NDC 偏移），clamp 在绘图区内；0 = 吸附收盘价。
            let baseY = yAt(price)
            let cy = min(max(baseY + viewport.cursorYOffset, bottom + 0.002), top - 0.002)
            rect(&v, plotLeft, cy - 0.0012, plotRight, cy + 0.0012, palette.cursor)
        }
        return v
    }

    /// 十字光标叠加层（独立于主几何）。
    ///
    /// v2.56：悬停时 cursor 会随鼠标移动变化，而主几何（K线/均线）并不随之改变。
    /// 把光标从 `candles` 中拆出后，交互期只需重算这十余个顶点，
    /// 无需重建全部 2000 根 K 线的几何。
    public static func cursorOverlay(bars: [Bar], viewport: ChartViewport,
                                      palette: ChartPalette,
                                      top: Float, bottom: Float) -> [Vertex] {
        var v: [Vertex] = []
        guard let cur = viewport.cursor, cur >= 0 else { return v }
        let slice = visibleSlice(bars, viewport: viewport)
        let m = slice.count
        guard m > 0, cur < m else { return v }
        // 与 `candles` 完全一致的值域与坐标映射，保证光标横线严格吸附在收盘价上。
        let (lo, hi) = visibleRange(bars, viewport: viewport)
        let span = max(hi - lo, 1e-4)
        let xAt: (Int) -> Float = { plotLeft + (Float($0) / Float(max(m - 1, 1))) * (plotRight - plotLeft) }
        let rawY: (Double) -> Float = { bottom + Float(($0 - lo) / span) * (top - bottom) }
        let cx = xAt(cur)
        rect(&v, cx - 0.0012, bottom, cx + 0.0012, top, palette.cursor)
        let baseY = rawY(slice[cur].close)
        let cy = min(max(baseY + viewport.cursorYOffset, bottom + 0.002), top - 0.002)
        rect(&v, plotLeft, cy - 0.0012, plotRight, cy + 0.0012, palette.cursor)
        return v
    }

    /// 分时图的十字光标叠加（独立于主几何）。
    public static func minutesCursorOverlay(_ pts: [MinutePoint], prevClose: Double,
                                            viewport: ChartViewport,
                                            palette: ChartPalette = .light,
                                            session: MinuteSession = .aShare) -> [Vertex] {
        var v: [Vertex] = []
        guard pts.count > 1, prevClose > 0,
              let cur = viewport.cursor, cur >= 0, cur < pts.count else { return v }
        let prices = pts.map(\.p)
        let avg = pts.map { $0.ca / max($0.cv, 1) / session.volumeUnit }
        var hi = max((prices + avg).max() ?? prevClose, prevClose)
        var lo = min((prices + avg).min() ?? prevClose, prevClose)
        let span0 = max(hi - lo, 1e-4)
        hi += span0 * 0.08; lo -= span0 * 0.08
        let span = hi - lo
        let xAt: (Int) -> Float = { plotLeft + session.fraction(pts[$0].t) * (plotRight - plotLeft) }
        let yAt: (Double) -> Float = { plotBottom + Float(($0 - lo) / span) * (plotTop - plotBottom) }
        let cx = xAt(cur)
        rect(&v, cx - 0.0012, plotBottom, cx + 0.0012, plotTop, palette.cursor)
        let baseY = yAt(prices[cur])
        let cy = min(max(baseY + viewport.cursorYOffset, plotBottom + 0.002), plotTop - 0.002)
        rect(&v, plotLeft, cy - 0.0012, plotRight, cy + 0.0012, palette.cursor)
        return v
    }

    // MARK: - 均线数值（供图例显示）

    /// 取各周期均线在指定完整序列索引处的值。index 超出或数据不足时该周期为 nil。
    public static func maValues(_ bars: [Bar], at index: Int) -> [(period: Int, value: Double?)] {
        let closes = bars.map(\.close)
        return maPeriods.map { p in
            let ma = MA.average(closes, period: p)
            return (p, index >= 0 && index < ma.count ? ma[index] : nil)
        }
    }

    // MARK: - 分时坐标轴刻度

    /// 分时交易时段与成交量量纲（v3.40）。
    /// X 轴必须按真实交易时间映射，不能按数据点数均分：盘中只有 30 个点时，
    /// 按点数铺满全宽会让轴标签显示 09:30~09:59 却占满 09:30~15:00 的位置，
    /// 看起来"时间覆盖与当前不一致"；午休 90 分钟也会被错误压缩。
    /// 量纲：腾讯/东财 A 股累计量单位是「手」(100 股)，港美股是「股」，
    /// 均价 = ca / cv / volumeUnit，混用会让 A 股均价放大 100 倍撑爆 Y 轴。
    public enum MinuteSession {
        case aShare   // 09:30-11:30 / 13:00-15:00，共 240 分钟
        case hk       // 09:30-12:00 / 13:00-16:00，共 330 分钟
        case us       // 22:30-05:00（跨午夜），共 390 分钟

        public var volumeUnit: Double {
            switch self { case .aShare: return 100; case .hk, .us: return 1 }
        }

        /// HHMM → 交易时段内的归一化位置 [0,1]，午休折叠到上午末尾。
        public func fraction(_ t: String) -> Float {
            guard t.count == 4, let v = Int(t) else { return 0 }
            let mins = Float(v / 100 * 60 + v % 100)
            switch self {
            case .aShare:
                let open: Float = 9 * 60 + 30, amEnd: Float = 11 * 60 + 30
                let pmStart: Float = 13 * 60, close: Float = 15 * 60
                // 只计两段实际交易时长（120+120=240），不能把午休 90 分钟算进分母。
                let total = (amEnd - open) + (close - pmStart)
                if mins <= open { return 0 }
                if mins <= amEnd { return (mins - open) / total }
                if mins < pmStart { return (amEnd - open) / total }
                if mins <= close { return ((amEnd - open) + (mins - pmStart)) / total }
                return 1
            case .hk:
                let open: Float = 9 * 60 + 30, amEnd: Float = 12 * 60
                let pmStart: Float = 13 * 60, close: Float = 16 * 60
                let total = (amEnd - open) + (close - pmStart)
                if mins <= open { return 0 }
                if mins <= amEnd { return (mins - open) / total }
                if mins < pmStart { return (amEnd - open) / total }
                if mins <= close { return ((amEnd - open) + (mins - pmStart)) / total }
                return 1
            case .us:
                let open: Float = 21 * 60 + 30, close: Float = 29 * 60
                var m = mins
                if m < open { m += 24 * 60 }   // 00:00-04:59 视为次日
                return min(max((m - open) / (close - open), 0), 1)
            }
        }

        /// 固定真实时间刻度（归一化位置 + 标签），与当前已到点数无关。
        public var timeMarks: [(Float, String)] {
            switch self {
            case .aShare:
                return [(0, "09:30"), (0.25, "10:30"), (0.5, "11:30/13:00"),
                        (0.75, "14:00"), (1, "15:00")]
            case .hk:
                let total: Float = 330
                let am: Float = 150
                return [(0, "09:30"), (120 / total, "11:30"),
                        (am / total, "12:00/13:00"),
                        ((am + 60) / total, "14:00"), (1, "16:00")]
            case .us:
                return [(0, "22:30"), (90 / 390, "00:00"), (210 / 390, "02:30"),
                        (330 / 390, "05:00"), (1, "收盘")]
            }
        }
    }

    /// 分时价格档位（含 8% 上下留白，与 minutes 几何一致），从高到低共 5 档。
    public static func minutePriceLevels(_ pts: [MinutePoint], prevClose: Double,
                                         session: MinuteSession = .aShare) -> [Double] {
        guard pts.count > 1, prevClose > 0 else { return [] }
        let prices = pts.map(\.p)
        let avg = pts.map { $0.ca / max($0.cv, 1) / session.volumeUnit }
        var hi = max((prices + avg).max() ?? prevClose, prevClose)
        var lo = min((prices + avg).min() ?? prevClose, prevClose)
        let pad = max(hi - lo, 1e-4) * 0.08
        hi += pad; lo -= pad
        return (0...4).reversed().map { lo + (hi - lo) * Double($0) / 4 }
    }

    /// 分时时间刻度（NDC x + HH:mm）：固定交易时段刻度，不随已到数据点漂移。
    public static func minuteTimeMarks(_ pts: [MinutePoint],
                                       session: MinuteSession = .aShare) -> [(x: Float, label: String)] {
        guard !pts.isEmpty else { return [] }
        return session.timeMarks.map {
            (plotLeft + $0.0 * (plotRight - plotLeft), $0.1)
        }
    }

    /// 均价线数值（供 tooltip / 图例）。
    public static func minuteAverage(_ p: MinutePoint, session: MinuteSession = .aShare) -> Double {
        p.ca / max(p.cv, 1) / session.volumeUnit
    }

    /// Build intraday time-sharing vertices (price line + average line + baseline).
    public static func minutes(_ pts: [MinutePoint], prevClose: Double,
                               viewport: ChartViewport,
                               palette: ChartPalette = .light,
                               includeCursor: Bool = true,
                               session: MinuteSession = .aShare) -> [Vertex] {
        var v: [Vertex] = []
        guard pts.count > 1, prevClose > 0 else { return v }
        let prices = pts.map(\.p)
        let avg = pts.map { $0.ca / max($0.cv, 1) / session.volumeUnit }
        var hi = max((prices + avg).max() ?? prevClose, prevClose)
        var lo = min((prices + avg).min() ?? prevClose, prevClose)
        let span0 = max(hi - lo, 1e-4)
        hi += span0 * 0.08; lo -= span0 * 0.08
        let span = hi - lo
        let n = pts.count
        // v3.40：按真实交易时间映射，盘中 30 个点只占全天 30/240 的宽度，
        // 剩余右侧留白；午休缺口不再被压缩。
        let xAt: (Int) -> Float = { plotLeft + session.fraction(pts[$0].t) * (plotRight - plotLeft) }
        let yAt: (Double) -> Float = { plotBottom + Float(($0 - lo) / span) * (plotTop - plotBottom) }

        let baseY = yAt(prevClose)
        rect(&v, plotLeft, baseY - 0.001, plotRight, baseY + 0.001, palette.baseline)
        for k in 1..<4 {
            let y = plotBottom + Float(k) / 4 * (plotTop - plotBottom)
            rect(&v, plotLeft, y - 0.001, plotRight, y + 0.001, palette.grid)
        }

        for i in 1..<n {
            let pUp = pts[i].p >= prevClose
            let lineC: RGBA = pUp ? palette.up : palette.down
            segment(&v, xAt(i - 1), yAt(prices[i - 1]), xAt(i), yAt(prices[i]), 0.0018, lineC)
            segment(&v, xAt(i - 1), yAt(avg[i - 1]), xAt(i), yAt(avg[i]), 0.0014, palette.avg)
        }

        if includeCursor, let cur = viewport.cursor, cur >= 0, cur < n {
            let cx = xAt(cur)
            rect(&v, cx - 0.0012, plotBottom, cx + 0.0012, plotTop, palette.cursor)
            // v2.54：与 K 线一致，应用上下键垂直微调量。
            let baseY = yAt(prices[cur])
            let cy = min(max(baseY + viewport.cursorYOffset, plotBottom + 0.002), plotTop - 0.002)
            rect(&v, plotLeft, cy - 0.0012, plotRight, cy + 0.0012, palette.cursor)
        }
        return v
    }
}
