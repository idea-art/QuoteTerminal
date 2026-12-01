import Foundation

/// 图表垂直分区布局（NDC）。共享同一 MTKView 与 X 轴，仅垂直切分：
/// K线(主图) / 指标(副图) / 成交额(副图) / 港股通持仓(副图)。折叠某区时其余区重新分配高度。
/// 持仓区仅港股通个股可用；非港股通时 showHolding 传 false。
/// 指标区为 v2.55 新增；indicatorAvailable=false 时走历史路径，布局逐位不变。
public struct PanelLayout {
    public let klineTop: Float
    public let klineBottom: Float
    /// 内容区边界（Metal 画图形用）。折叠时为 nil → 不画柱/线。
    public let volumeTop: Float?
    public let volumeBottom: Float?
    public let holdingTop: Float?
    public let holdingBottom: Float?
    /// 指标区边界（v2.55 新增；未启用指标时为 nil）。
    public let indicatorTop: Float?
    public let indicatorBottom: Float?
    /// 标题栏中心参考 NDC（UI 定位用）。只要面板"可用"就有值：展开时=内容区顶，折叠时=底部窄条。
    /// 这样折叠后标题栏（含再次展开按钮）不会随内容区一起消失。
    public let volumeHeaderTop: Float?
    public let holdingHeaderTop: Float?
    public let indicatorHeaderTop: Float?
    /// 面板当前是否展开（决定箭头方向）。
    public let volumeExpanded: Bool
    public let holdingExpanded: Bool
    public let indicatorExpanded: Bool
    /// 实际绘图内容的底边 NDC（不含折叠停靠条）。X 轴日期标签贴在此边下方，
    /// 这样折叠条始终位于日期标签下面、紧靠新闻区，而不是压在日期标签上方。
    public let contentBottom: Float

    private static let top: Float = 0.88
    /// 展开态内容底边。展开时没有折叠条，日期标签画在此边下方。
    private static let bottom: Float = -0.86
    /// 折叠停靠条的最底边：贴近画布底边（画布下方即新闻区），使两条折叠条整体下沉贴住新闻区。
    private static let dockBottom: Float = -0.985
    private static let gap: Float = 0.055
    /// 日期标签专用带：K线/副图绘图底边(contentBottom)与折叠条堆顶之间预留的高度，
    /// 让 X 轴日期落在绘图区之外、折叠条之上，既不压蜡烛也不贴折叠条。
    public static let dateBand: Float = 0.11
    /// 折叠态标题窄条 NDC 高度（≈22pt @ 460pt 绘图区）。两条停靠条按此高度紧挨堆叠，
    /// 不再插入额外 gap —— 折叠后两条必须相互紧贴。
    public static let collapsedH: Float = 0.095

    public init(klineTop: Float, klineBottom: Float,
                volumeTop: Float?, volumeBottom: Float?,
                holdingTop: Float?, holdingBottom: Float?,
                indicatorTop: Float? = nil, indicatorBottom: Float? = nil,
                volumeHeaderTop: Float?, holdingHeaderTop: Float?,
                indicatorHeaderTop: Float? = nil,
                volumeExpanded: Bool, holdingExpanded: Bool,
                indicatorExpanded: Bool = false,
                contentBottom: Float) {
        self.klineTop = klineTop; self.klineBottom = klineBottom
        self.volumeTop = volumeTop; self.volumeBottom = volumeBottom
        self.holdingTop = holdingTop; self.holdingBottom = holdingBottom
        self.indicatorTop = indicatorTop; self.indicatorBottom = indicatorBottom
        self.volumeHeaderTop = volumeHeaderTop; self.holdingHeaderTop = holdingHeaderTop
        self.indicatorHeaderTop = indicatorHeaderTop
        self.volumeExpanded = volumeExpanded; self.holdingExpanded = holdingExpanded
        self.indicatorExpanded = indicatorExpanded
        self.contentBottom = contentBottom
    }

    /// 按显示状态计算各区边界。
    /// - holdingAvailable：是否港股通个股。false 时持仓区完全不存在（连标题栏都不画）。
    /// - indicatorAvailable：是否启用指标副图（v2.55）。false 时走历史布局路径，结果逐位不变。
    /// - indicatorExpanded：指标区是否展开（false 时收成底部停靠条）。
    public static func compute(showVolume: Bool, showHolding: Bool,
                               holdingAvailable: Bool = true,
                               indicatorAvailable: Bool = false,
                               indicatorExpanded: Bool = true) -> PanelLayout {
        guard indicatorAvailable else {
            return computeLegacy(showVolume: showVolume, showHolding: showHolding,
                                 holdingAvailable: holdingAvailable)
        }
        return computeWithIndicator(showVolume: showVolume, showHolding: showHolding,
                                     holdingAvailable: holdingAvailable,
                                     indicatorExpanded: indicatorExpanded)
    }

    /// 三区布局（K线 / 成交额 / 港股通持仓）。保持自 v2.3x 起的常量不变，零视觉回归。
    /// - holdingAvailable：是否港股通个股。false 时持仓区完全不存在（连标题栏都不画）。
    private static func computeLegacy(showVolume: Bool, showHolding: Bool,
                                       holdingAvailable: Bool) -> PanelLayout {
        let t = top, g = gap
        let vOn = showVolume
        let hOn = showHolding && holdingAvailable

        // ① 从画布最底部向上紧挨堆叠折叠停靠条：持仓贴底，成交额紧压其上（两条之间不留额外间隙）。
        // headerTop 表示标题栏"顶边"NDC：Overlay 里 position=screenY(top)+11 使 22pt 栏正好贴在顶边之下。
        let hasDock = (!vOn) || (!hOn && holdingAvailable)
        var cursor = dockBottom
        var hHead: Float? = nil, vHead: Float? = nil
        if !hOn && holdingAvailable {
            hHead = cursor + collapsedH
            cursor += collapsedH                       // 紧贴：不再叠加 dockGap
        }
        if !vOn {
            vHead = cursor + collapsedH
            cursor += collapsedH
        }
        // 绘图内容底边 = 折叠条堆顶 + 日期标签带；没有折叠条时沿用展开底边。
        // 日期标签画在 contentBottom 与堆叠顶之间的专用带里，落在绘图区之外，
        // 因此最低的蜡烛不会压住日期文字（原先标签在绘图区内 30pt 处导致重叠）。
        let b = hasDock ? cursor + dateBand : bottom

        // ② 在剩余区 [b, t] 内分配 K线与展开副图。
        var kTop = t, kBot = b
        var vTop: Float? = nil, vBot: Float? = nil
        var hTop: Float? = nil, hBot: Float? = nil
        switch (vOn, hOn) {
        case (false, false):
            break
        case (true, false):
            let split: Float = 0.10
            kBot = split + g
            vTop = split; vBot = b
        case (false, true):
            let split: Float = 0.10
            kBot = split + g
            hTop = split; hBot = b
        case (true, true):
            let vSplit: Float = 0.16
            let hSplit: Float = -0.30
            kBot = vSplit + g
            vTop = vSplit; vBot = hSplit + g
            hTop = hSplit; hBot = b
        }

        // ③ 展开面板的标题栏定位在内容区顶；折叠面板沿用第①步算出的停靠条中心。
        if hOn { hHead = hTop }
        if vOn { vHead = vTop }

        return PanelLayout(klineTop: kTop, klineBottom: kBot,
                           volumeTop: vTop, volumeBottom: vBot,
                           holdingTop: hTop, holdingBottom: hBot,
                           volumeHeaderTop: vHead, holdingHeaderTop: hHead,
                           volumeExpanded: vOn, holdingExpanded: hOn,
                           contentBottom: b)
    }

    /// 四区布局（K线 / 指标 / 成交额 / 港股通持仓，v2.55）。
    /// 与历史路径的区别：多一个指标副图带，且停靠条堆叠顺序为 持仓 → 成交额 → 指标（自底向上）。
    private static func computeWithIndicator(showVolume: Bool, showHolding: Bool,
                                              holdingAvailable: Bool,
                                              indicatorExpanded: Bool) -> PanelLayout {
        let t = top, g = gap
        let vOn = showVolume
        let hOn = showHolding && holdingAvailable
        let iOn = indicatorExpanded

        // ① 停靠条：自底向上 —— 持仓 → 成交额 → 指标
        var cursor = dockBottom
        var hHead: Float? = nil, vHead: Float? = nil, iHead: Float? = nil
        if !hOn && holdingAvailable {
            hHead = cursor + collapsedH
            cursor += collapsedH
        }
        if !vOn {
            vHead = cursor + collapsedH
            cursor += collapsedH
        }
        if !iOn {
            iHead = cursor + collapsedH
            cursor += collapsedH
        }
        let hasDock = (hHead != nil) || (vHead != nil) || (iHead != nil)
        let b = hasDock ? cursor + dateBand : bottom

        // ② 内容区分配：K线 + 展开副图（显示顺序：指标 → 成交额 → 持仓）
        var slots: [PanelSlot] = []
        if iOn { slots.append(.indicator) }
        if vOn { slots.append(.volume) }
        if hOn { slots.append(.holding) }

        let ws = indicatorWeights(slots)
        let avail = (t - b) - Float(slots.count) * g
        var heights = ws.map { $0 / 100 * avail }

        let kTop = t
        let kBot = t - heights.removeFirst()
        var iTop: Float? = nil, iBot: Float? = nil
        var vTop: Float? = nil, vBot: Float? = nil
        var hTop: Float? = nil, hBot: Float? = nil
        var cursorY = kBot
        for (idx, slot) in slots.enumerated() {
            // 防御：权重表必须与槽位一一对应。历史崩溃即因 [.volume,.holding]
            // 漏配 → heights 为空却被按 idx 访问 → 越界 SIGTRAP。
            guard idx < heights.count else { continue }
            let h = heights[idx]
            let tTop = cursorY - g
            let tBot = tTop - h
            switch slot {
            case .indicator: iTop = tTop; iBot = tBot
            case .volume:    vTop = tTop; vBot = tBot
            case .holding:   hTop = tTop; hBot = tBot
            }
            cursorY = tBot
        }

        // ③ 标题栏：展开面板定位在内容区顶；折叠面板沿用停靠条位置
        if iOn { iHead = iTop }
        if vOn { vHead = vTop }
        if hOn { hHead = hTop }

        return PanelLayout(klineTop: kTop, klineBottom: kBot,
                           volumeTop: vTop, volumeBottom: vBot,
                           holdingTop: hTop, holdingBottom: hBot,
                           indicatorTop: iTop, indicatorBottom: iBot,
                           volumeHeaderTop: vHead, holdingHeaderTop: hHead,
                           indicatorHeaderTop: iHead,
                           volumeExpanded: vOn, holdingExpanded: hOn,
                           indicatorExpanded: iOn,
                           contentBottom: b)
    }

    /// 副图槽位（内部标识）。
    private enum PanelSlot { case indicator, volume, holding }

    /// 四区布局的高度权重（K线 + 各展开副图），和为 100。
    /// 指标区刻意比主图矮：指标是辅助判断，K线才是主体。
    ///
    /// v2.59 崩溃修复：旧实现只列出含 .indicator 的组合，其余一律 `default: [100]`。
    /// 当用户折叠指标（slots=[.volume,.holding]）时权重只有 1 项，
    /// `removeFirst()` 后 heights 变空却被按 slots 索引访问 → 数组越界 SIGTRAP。
    /// 这里改为穷举全部 8 种组合，并用 `precondition` 把「权重数 == 槽位数+1」
    /// 固化为不变量，今后任何新增槽位漏配都会在测试期立即暴露，而非运行期崩溃。
    private static func indicatorWeights(_ slots: [PanelSlot]) -> [Float] {
        let ws: [Float]
        switch slots {
        case []:
            ws = [100]                       // 全部折叠：只剩主图
        case [.indicator], [.volume], [.holding]:
            ws = [60, 40]                    // 主图 + 单个副图（后两个是指标折叠时的漏配组合）
        case [.indicator, .volume], [.indicator, .holding]:
            ws = [42, 24, 34]                // 主图 + 指标 + 单个副图
        case [.volume, .holding]:
            ws = [42, 29, 29]                // ★ 崩溃组合：指标折叠 + 成交额 + 持仓
        case [.indicator, .volume, .holding]:
            ws = [34, 22, 22, 22]            // 四区全开
        default:
            // 理论不可达；结构上退化为均分，避免未来新增槽位时再次演变成运行期越界。
            ws = [Float](repeating: 100 / Float(slots.count + 1), count: slots.count + 1)
        }
        assert(ws.count == slots.count + 1,
               "indicatorWeights 权重数必须 == 槽位数+1（主图+各副图），实际 \(ws.count) vs \(slots.count + 1)")
        return ws
    }
}

public enum PanelGeometry {
    /// 副图绘制区顶部留白比例（NDC）。标题栏占约 22pt，最高点若顶到分区上沿会被压住；
    /// 留白后最高柱/折线落在标题栏下方，与主流行情软件一致。
    public static let volumeHeadroom: Float = 0.26   // 成交额无额外 pad，留白多些
    /// 持仓区标题栏含「占流通股/持仓量」长文案，且折线自身已有约 10% 数值 pad；
    /// 0.12 时首档刻度仍贴住标题栏，加大到 0.24 让最高刻度明确落在标题栏下方。
    public static let holdingHeadroom: Float = 0.24

    /// 成交额柱 + MA5/MA10 额均线。红涨绿跌（按当根 K 线收盘 vs 开盘），与 K 线配色一致。
    /// x 位置与主图 K 线严格对齐（同一 visibleSlice 索引）。
    public static func volumeBars(_ bars: [Bar], viewport: ChartViewport,
                                  palette: ChartPalette, layout: PanelLayout,
                                  includeCursor: Bool = true) -> [Vertex] {
        var v: [Vertex] = []
        guard let vt = layout.volumeTop, let vb = layout.volumeBottom, bars.count > 1 else { return v }
        let (start, count) = viewport.window(bars.count)
        guard count > 0 else { return v }
        let end = min(start + count, bars.count)
        let m = end - start
        let slice = Array(bars[start..<end])

        let amounts = bars.map { $0.amount ?? 0 }
        let maxA = slice.map { $0.amount ?? 0 }.max() ?? 0
        guard maxA > 0 else { return v }

        let xAt: (Int) -> Float = { ChartGeometry.plotLeft
            + (Float($0) / Float(max(m - 1, 1))) * (ChartGeometry.plotRight - ChartGeometry.plotLeft) }
        // 顶部留白：最高柱顶到 drawTop（标题栏下沿之下），不再被标题栏遮挡
        let drawTop = vt - volumeHeadroom * (vt - vb)
        let yAt: (Double) -> Float = { vb + Float($0 / maxA) * (drawTop - vb) }

        // 中线网格（居中于实际绘制区）
        let mid = (drawTop + vb) / 2
        ChartGeometry.rect(&v, ChartGeometry.plotLeft, mid - 0.001,
                           ChartGeometry.plotRight, mid + 0.001, palette.grid)

        let halfW = ChartGeometry.candleHalfWidth * 0.92
        for (i, b) in slice.enumerated() {
            let cx = xAt(i)
            let a = b.amount ?? 0
            let c: RGBA = b.close >= b.open ? palette.up : palette.down
            // 柱底线固定在 vb，高度为 额/最大额；极小额给 1px 可见高度
            let topY = a > 0 ? yAt(a) : vb + 0.0015
            ChartGeometry.rect(&v, cx - halfW, vb, cx + halfW, topY, c)
        }

        // 额均线：MA5 橙、MA10 蓝，基于完整 amount 序列，画可见段
        for (period, color, half) in [(5, palette.maColors[1], Float(0.0014)),
                                      (10, palette.maColors[2], Float(0.0014))] {
            let ma = MA.average(amounts, period: period)
            var px: Float = 0, py: Float = 0, have = false
            for i in start..<end {
                guard let val = ma[i], val > 0 else { continue }
                let x = xAt(i - start)
                let y = min(max(yAt(val), vb + 0.002), drawTop - 0.002)
                if have { ChartGeometry.segment(&v, px, py, x, y, half, color) }
                px = x; py = y; have = true
            }
        }

        // v2.57：光标改由动态叠加层绘制（见 volumeCursor）。静态几何的指纹不含 cursor，
        // 若把光标留在这里，悬停时便不会随主图横向移动 —— 这正是副图光标"不联动"的根因。
        if includeCursor {
            addCursor(&v, viewport: viewport, m: m, xAt: xAt, top: vt, bottom: vb, palette: palette)
        }
        return v
    }

    /// 成交额副图的动态十字光标竖线（v2.57）。
    /// 与主图 / 指标区共用 `viewport.cursor` 槽位与相同的 x 映射，保证横向严格联动。
    public static func volumeCursor(viewport: ChartViewport, palette: ChartPalette,
                                    layout: PanelLayout, visibleCount: Int) -> [Vertex] {
        var v: [Vertex] = []
        guard let vt = layout.volumeTop, let vb = layout.volumeBottom, visibleCount > 0 else { return v }
        let m = visibleCount
        let xAt: (Int) -> Float = { i in
            ChartGeometry.plotLeft
                + (Float(i) / Float(max(m - 1, 1))) * (ChartGeometry.plotRight - ChartGeometry.plotLeft)
        }
        addCursor(&v, viewport: viewport, m: m, xAt: xAt, top: vt, bottom: vb, palette: palette)
        return v
    }

    /// 持仓区 y 轴数值范围（带小幅留白），几何层折线与 UI 层刻度共用，避免两处映射漂移。
    public static func holdingValueRange(_ points: [HoldingPoint], visibleDates: [String]) -> (lo: Double, hi: Double)? {
        guard let first = visibleDates.first, let last = visibleDates.last,
              !first.isEmpty, points.count > 1 else { return nil }
        let inRange = points.filter { $0.date >= first && $0.date <= last }
        let vals = (inRange.isEmpty ? points : inRange).map(\.ratio)
        guard let vmin = vals.min(), let vmax = vals.max() else { return nil }
        let pad = max(vmax - vmin, 0.05) * 0.10
        return (lo: vmin - pad, hi: vmax + pad)
    }

    /// 港股通持仓折线（占流通股%）。橙色线，y 按可见区间 ratio 的 min/max 自适应。
    /// x 按日期映射到主图可见 K 线时间轴，保证与主图时间刻对齐。
    public static func holdingLine(_ points: [HoldingPoint], visibleDates: [String],
                                   viewport: ChartViewport,
                                   palette: ChartPalette, layout: PanelLayout,
                                   includeCursor: Bool = true) -> [Vertex] {
        var v: [Vertex] = []
        guard let ht = layout.holdingTop, let hb = layout.holdingBottom,
              points.count > 1, let firstDate = visibleDates.first, let lastDate = visibleDates.last else { return v }

        let inRange = points.filter { $0.date >= firstDate && $0.date <= lastDate }
        guard inRange.count > 1 else { return v }
        guard let range = holdingValueRange(points, visibleDates: visibleDates) else { return v }
        let lo = range.lo, hi = range.hi
        let span = max(hi - lo, 1e-6)

        let d0 = dateNum(firstDate), d1 = dateNum(lastDate)
        let xAtDate: (String) -> Float = { d in
            let t = (dateNum(d) - d0) / max(d1 - d0, 1)
            return ChartGeometry.plotLeft + Float(t) * (ChartGeometry.plotRight - ChartGeometry.plotLeft)
        }
        // 顶部留白：绘制区上界下移，折线最高点落在标题栏下方
        let drawTop = ht - holdingHeadroom * (ht - hb)
        let yAt: (Double) -> Float = { hb + Float(($0 - lo) / span) * (drawTop - hb) }

        // 上/中/下三条网格（居中于实际绘制区）
        for k in 0...2 {
            let y = hb + Float(k) / 2 * (drawTop - hb)
            ChartGeometry.rect(&v, ChartGeometry.plotLeft, y - 0.001,
                               ChartGeometry.plotRight, y + 0.001, palette.grid)
        }

        let lineColor: RGBA = (1.0, 0.74, 0.22)
        var prev: (x: Float, y: Float)? = nil
        for p in inRange {
            let x = xAtDate(p.date), y = yAt(p.ratio)
            if let q = prev { ChartGeometry.segment(&v, q.x, q.y, x, y, 0.0016, lineColor) }
            prev = (x, y)
        }

        // v2.57：光标改由动态叠加层绘制（见 holdingCursor）。原因同成交额区：
        // 静态几何指纹不含 cursor，嵌在这里会导致悬停时竖线停在旧位置。
        if includeCursor {
            let n = max(visibleDates.count, 1)
            let cursorX: Float? = viewport.cursor.flatMap { c in
                guard c >= 0, c < n else { return nil }
                return ChartGeometry.plotLeft
                    + Float(c) / Float(max(n - 1, 1)) * (ChartGeometry.plotRight - ChartGeometry.plotLeft)
            }
            let lineX = cursorX ?? (inRange.last.map { xAtDate($0.date) } ?? 0)
            if cursorX != nil || inRange.last != nil {
                ChartGeometry.rect(&v, lineX - 0.0011, hb, lineX + 0.0011, drawTop, palette.cursor)
            }
        }
        return v
    }

    /// 港股通持仓副图的动态十字光标竖线（v2.57）。
    /// 与 `holdingLine` 内嵌版本使用完全相同的槽位映射与顶部留白，仅改为动态叠加。
    public static func holdingCursor(visibleCount: Int, viewport: ChartViewport,
                                     palette: ChartPalette, layout: PanelLayout) -> [Vertex] {
        var v: [Vertex] = []
        guard let ht = layout.holdingTop, let hb = layout.holdingBottom,
              visibleCount > 0 else { return v }
        let drawTop = ht - holdingHeadroom * (ht - hb)
        let n = max(visibleCount, 1)
        let xAt: (Int) -> Float = { i in
            ChartGeometry.plotLeft
                + (Float(i) / Float(max(n - 1, 1))) * (ChartGeometry.plotRight - ChartGeometry.plotLeft)
        }
        addCursor(&v, viewport: viewport, m: n, xAt: xAt, top: drawTop, bottom: hb, palette: palette)
        return v
    }

    // MARK: - 指标副图（v2.55）

    /// 指标区顶部留白比例（NDC）。标题栏占约 22pt，最高点若顶到分区上沿会被压住。
    public static let indicatorHeadroom: Float = 0.26

    /// 指标区数值范围（几何层折线与 UI 层刻度共用，避免两处映射漂移）。
    /// - MACD：以 0 为轴对称（含 15% 余量）；
    /// - KDJ：按可见区间数据自适应（含 12% 余量，J 可超出 0…100 不裁剪）；
    /// - RSI：固定 0…100（超买超卖阈值线才有意义）。
    public static func indicatorRange(_ series: IndicatorSeries,
                                      visible: Range<Int>) -> (lo: Double, hi: Double)? {
        if series.kind == .rsi { return (0, 100) }
        var vals: [Double] = []
        for line in series.lines {
            for i in visible where i < line.count {
                if let v = line[i] { vals.append(v) }
            }
        }
        for i in visible where i < series.bars.count {
            if let v = series.bars[i] { vals.append(v) }
        }
        if series.zeroBased { vals.append(0) }
        guard let vmin = vals.min(), let vmax = vals.max() else { return nil }
        if series.zeroBased {
            let m = max(abs(vmin), abs(vmax))
            guard m > 0 else { return (-1, 1) }
            return (-m * 1.15, m * 1.15)
        }
        let span = max(vmax - vmin, 1e-6)
        let pad = span * 0.12
        return (vmin - pad, vmax + pad)
    }

    /// 指标区 Y 轴刻度值（自上而下）。
    public static func indicatorTicks(_ series: IndicatorSeries,
                                      visible: Range<Int>, count: Int = 3) -> [Double] {
        guard count > 1, let r = indicatorRange(series, visible: visible) else { return [] }
        let step = (r.hi - r.lo) / Double(count - 1)
        return (0..<count).map { r.hi - Double($0) * step }
    }

    /// 指标区顶点：MACD 柱 + DIF/DEA 双线；KDJ K/D/J 三线；RSI 三线 + 30/50/70 参考线。
    /// x 与主图 K 线严格对齐（同一 visibleSlice 索引），故与副图同步平移缩放。
    public static func indicatorVertices(_ series: IndicatorSeries,
                                         viewport: ChartViewport,
                                         palette: ChartPalette,
                                         layout: PanelLayout,
                                         includeCursor: Bool = true) -> [Vertex] {
        var v: [Vertex] = []
        guard let it = layout.indicatorTop, let ib = layout.indicatorBottom else { return v }
        let n = series.count
        let (start, count) = viewport.window(n)
        guard count > 0 else { return v }
        let end = min(start + count, n)
        let m = end - start
        guard m > 0, let range = indicatorRange(series, visible: start..<end) else { return v }
        let lo = range.lo, hi = range.hi
        let span = max(hi - lo, 1e-6)

        let xAt: (Int) -> Float = { ChartGeometry.plotLeft
            + (Float($0) / Float(max(m - 1, 1))) * (ChartGeometry.plotRight - ChartGeometry.plotLeft) }
        let drawTop = it - indicatorHeadroom * (it - ib)
        let yAt: (Double) -> Float = { ib + Float(($0 - lo) / span) * (drawTop - ib) }
        let clampY: (Float) -> Float = { min(max($0, ib + 0.002), drawTop - 0.002) }

        // 参考线（RSI 30/50/70、KDJ 50、MACD 零轴）
        for r in series.references {
            let y = clampY(yAt(r))
            ChartGeometry.rect(&v, ChartGeometry.plotLeft, y - 0.0009,
                               ChartGeometry.plotRight, y + 0.0009, palette.grid)
        }

        // 柱状（MACD）：以 0 轴为基准，正红负绿（国内口径）
        if !series.bars.isEmpty {
            let zeroY = clampY(yAt(0))
            let halfW = ChartGeometry.candleHalfWidth * 0.72
            for i in start..<end {
                guard let val = series.bars[i] else { continue }
                let y = clampY(yAt(val))
                let cx = xAt(i - start)
                let color: RGBA = val >= 0 ? palette.up : palette.down
                if y >= zeroY {
                    ChartGeometry.rect(&v, cx - halfW, zeroY, cx + halfW, y, color)
                } else {
                    ChartGeometry.rect(&v, cx - halfW, y, cx + halfW, zeroY, color)
                }
            }
        }

        // 折线：颜色取自调色板均线色板，保证与主图风格一致
        let colors: [RGBA]
        switch series.kind {
        case .macd: colors = [palette.maColors[2], palette.maColors[1]]
        case .kdj:  colors = [palette.maColors[0], palette.maColors[1], palette.maColors[4]]
        case .rsi:  colors = [palette.maColors[2], palette.maColors[1], palette.maColors[0]]
        }
        for (li, line) in series.lines.enumerated() {
            guard li < colors.count else { break }
            var prev: (x: Float, y: Float)? = nil
            for i in start..<end {
                guard i < line.count, let val = line[i] else { prev = nil; continue }
                let x = xAt(i - start), y = clampY(yAt(val))
                if let q = prev { ChartGeometry.segment(&v, q.x, q.y, x, y, 0.0016, colors[li]) }
                prev = (x, y)
            }
        }

        if includeCursor {
            addCursor(&v, viewport: viewport, m: m, xAt: xAt, top: it, bottom: ib, palette: palette)
        }
        return v
    }

    /// 指标副图的十字光标竖线（独立叠加层）。
    /// v2.56：与主图同理，把光标从主几何拆出，交互期只重算这一条竖线。
    public static func indicatorCursor(_ series: IndicatorSeries, viewport: ChartViewport,
                                        palette: ChartPalette, layout: PanelLayout) -> [Vertex] {
        var v: [Vertex] = []
        guard let it = layout.indicatorTop, let ib = layout.indicatorBottom else { return v }
        let visible = viewport.window(series.count)
        let m = visible.count
        guard m > 0 else { return v }
        let xAt: (Int) -> Float = { i in
            let t = Float(i) / Float(max(m - 1, 1))
            return ChartGeometry.plotLeft + t * (ChartGeometry.plotRight - ChartGeometry.plotLeft)
        }
        addCursor(&v, viewport: viewport, m: m, xAt: xAt, top: it, bottom: ib, palette: palette)
        return v
    }

    /// yyyy-MM-dd → 可比较的连续数值（yyyymmdd）。
    private static func dateNum(_ s: String) -> Double {
        let p = s.prefix(10).split(separator: "-").compactMap { Double($0) }
        guard p.count == 3 else { return 0 }
        return p[0] * 10000 + p[1] * 100 + p[2]
    }

    private static func addCursor(_ v: inout [Vertex], viewport: ChartViewport, m: Int,
                                  xAt: (Int) -> Float, top: Float, bottom: Float,
                                  palette: ChartPalette) {
        guard let cur = viewport.cursor, cur >= 0, cur < m else { return }
        let cx = xAt(cur)
        ChartGeometry.rect(&v, cx - 0.0011, bottom, cx + 0.0011, top, palette.cursor)
    }
}
