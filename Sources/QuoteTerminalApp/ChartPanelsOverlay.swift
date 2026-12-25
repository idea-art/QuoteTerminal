import Core
import SwiftUI

/// 三分区标题栏 + 副图 Y 轴刻度。叠加在 Metal 画布上。
/// 标题栏自带折叠按钮（可点击），刻度层不拦截手势。
struct ChartPanelsOverlay: View {
    let layout: PanelLayout
    let bars: [Bar]
    let holdings: [HoldingPoint]
    let viewport: ChartViewport
    let palette: ChartPalette
    let dark: Bool
    /// v2.55 指标副图：类型与计算结果（几何层与 UI 层共用同一份序列）。
    let indicator: IndicatorKind?
    let indicatorSeries: IndicatorSeries?
    @Binding var showVolume: Bool
    @Binding var showHolding: Bool
    @Binding var showIndicator: Bool

    private var tickColor: Color { dark ? Color(white: 0.72) : Color(white: 0.34) }
    private var headerBG: Color { dark ? Color(white: 0.13) : Color(white: 0.95) }

    /// 光标所在的全局 bar 索引；无光标时取可见窗口末根（最新）。与 tooltip 的 s+cursor 口径一致。
    private var focusBarIndex: Int {
        let n = bars.count
        guard n > 0 else { return 0 }
        let (s, _) = viewport.window(n)
        if let c = viewport.cursor {
            return min(max(s + c, 0), n - 1)
        }
        return min(s + max(viewport.window(n).count - 1, 0), n - 1)
    }

    /// 光标所在 bar 的日期；用于把持仓日频数据对齐到当前时间轴位置。
    private var focusDate: String {
        let idx = focusBarIndex
        return idx < bars.count ? bars[idx].date : ""
    }

    var body: some View {
        GeometryReader { g in
            let w = g.size.width, h = g.size.height
            ZStack(alignment: .topLeading) {
                // ---- 指标区（v2.55）：紧贴主图下方，位于成交额区之上 ----
                if let iHead = layout.indicatorHeaderTop, let kind = indicator {
                    let yHead = AxisSpace.screenY(iHead, height: h)
                    PanelHeader(title: kind.label, detail: layout.indicatorExpanded ? indicatorDetail : L10n.t("已折叠 · 点击展开"),
                                dark: dark, bg: headerBG, expanded: layout.indicatorExpanded) {
                        showIndicator.toggle()
                    }
                    .frame(width: w, height: 22)
                    .position(x: w / 2, y: yHead + 11)

                    if let it = layout.indicatorTop, let ib = layout.indicatorBottom,
                       layout.indicatorExpanded, let series = indicatorSeries {
                        let yTop = AxisSpace.screenY(it, height: h)
                        let yBot = AxisSpace.screenY(ib, height: h)
                        IndicatorScale(series: series, bars: bars, viewport: viewport,
                                       tickColor: tickColor)
                            .frame(width: w, height: max(yBot - yTop, 1))
                            .position(x: w / 2, y: (yTop + yBot) / 2)
                    }
                }

                // ---- 成交额区：标题栏常驻（折叠后仍在底部，可再次展开）；刻度仅展开时显示 ----
                if let vHead = layout.volumeHeaderTop {
                    let yHead = AxisSpace.screenY(vHead, height: h)
                    PanelHeader(title: L10n.t("成交额"), detail: layout.volumeExpanded ? volumeDetail : L10n.t("已折叠 · 点击展开"),
                                dark: dark, bg: headerBG, expanded: layout.volumeExpanded) {
                        showVolume.toggle()
                    }
                    .frame(width: w, height: 22)
                    .position(x: w / 2, y: yHead + 11)

                    if let vt = layout.volumeTop, let vb = layout.volumeBottom {
                        let yTop = AxisSpace.screenY(vt, height: h)
                        let yBot = AxisSpace.screenY(vb, height: h)
                        VolumeScale(bars: bars, viewport: viewport, palette: palette,
                                    tickColor: tickColor)
                            .frame(width: w, height: max(yBot - yTop, 1))
                            .position(x: w / 2, y: (yTop + yBot) / 2)
                    }
                }

                // ---- 港股通持仓区：标题栏常驻（仅港股通个股）；刻度仅展开时显示 ----
                if let hHead = layout.holdingHeaderTop {
                    let yHead = AxisSpace.screenY(hHead, height: h)
                    PanelHeader(title: L10n.t("港股通持仓"), detail: layout.holdingExpanded ? holdingDetail : L10n.t("已折叠 · 点击展开"),
                                dark: dark, bg: headerBG, expanded: layout.holdingExpanded) {
                        showHolding.toggle()
                    }
                    .frame(width: w, height: 22)
                    .position(x: w / 2, y: yHead + 11)

                    if let ht = layout.holdingTop, let hb = layout.holdingBottom {
                        let yTop = AxisSpace.screenY(ht, height: h)
                        let yBot = AxisSpace.screenY(hb, height: h)
                        HoldingScale(holdings: holdings, bars: bars, viewport: viewport,
                                     tickColor: tickColor)
                            .frame(width: w, height: max(yBot - yTop, 1))
                            .position(x: w / 2, y: (yTop + yBot) / 2)
                    }
                }
            }
        }
    }

    /// 指标标题：随光标/可见末根刷新的 指标名 + 指标值（取自已缓存序列，不重复计算）。
    private var indicatorDetail: String {
        guard let series = indicatorSeries else { return "" }
        let text = Indicators.summary(series, index: focusBarIndex)
        return text.isEmpty ? (indicator?.params ?? "") : text
    }

    /// 成交额标题：随光标/可见末根刷新的 总金额 + MA5/MA10。
    private var volumeDetail: String {
        let amounts = bars.map { $0.amount ?? 0 }
        guard !amounts.isEmpty else { return "" }
        let idx = focusBarIndex
        let total = amounts[idx]
        let ma5 = (MA.average(amounts, period: 5)[idx] ?? 0)
        let ma10 = (MA.average(amounts, period: 10)[idx] ?? 0)
        return String(format: L10n.t("总金额:%.2f亿   MA5:%.2f亿   MA10:%.2f亿"),
                      total / 1e8, ma5 / 1e8, ma10 / 1e8)
    }

    /// 持仓标题：随光标日期对齐的 占流通股% + 持仓量（亿股）。
    /// 持仓为日频、K线可能为周/月线，取 <= 焦点日期的最近一条。
    private var holdingDetail: String {
        guard !holdings.isEmpty else { return "" }
        let date = focusDate
        let point = (date.isEmpty ? nil : holdings.last { $0.date <= date }) ?? holdings.last
        guard let p = point else { return "" }
        return String(format: L10n.t("占流通股:%.2f%%   持仓量:%.2f亿"), p.ratio, p.shares / 1e8)
    }
}

/// 通用分区标题栏：折叠箭头 + 标题 + 说明 + 右侧齿轮装饰。
private struct PanelHeader: View {
    let title: String
    let detail: String
    let dark: Bool
    let bg: Color
    let expanded: Bool
    let toggle: () -> Void

    var body: some View {
        ZStack(alignment: .leading) {
            // 视觉底与边线都不参与命中测试：
            // 原先 .overlay 里的 VStack/Spacer 会盖在 Button 上方吞掉点击，
            // 不透明的 .background 也会截断 ChartView 的 hover（十字光标闪断/绘图区抖动）。
            bg
                .allowsHitTesting(false)

            VStack(spacing: 0) {
                // 折叠态上下加边线，使停靠条有实体感、不再像悬浮文字
                Rectangle().fill(Color.secondary.opacity(expanded ? 0 : 0.28)).frame(height: expanded ? 0 : 0.6)
                Spacer()
                Rectangle().fill(Color.secondary.opacity(0.22)).frame(height: 0.5)
            }
            .allowsHitTesting(false)

            HStack(spacing: 6) {
                Button(action: toggle) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.up")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(expanded ? .secondary : Color.accentColor)
                        .frame(width: 22, height: 22)   // 明确 22pt 命中区，不再只有约 10pt 字形大小
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L10n.t("折叠/展开 %@", String(describing: (title))))

                Group {
                    Text(title)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text(detail)
                        .font(.system(size: 10))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Image(systemName: "gearshape")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                .allowsHitTesting(false)
            }
            .padding(.horizontal, 8)
        }
    }
}

/// 成交额区 Y 轴：3 档刻度（最大额 / 中 / 0），单位「亿」。
private struct VolumeScale: View {
    let bars: [Bar]
    let viewport: ChartViewport
    let palette: ChartPalette
    let tickColor: Color

    var body: some View {
        GeometryReader { g in
            let h = g.size.height
            let (start, count) = viewport.window(bars.count)
            let end = min(start + count, bars.count)
            let slice = end > start ? Array(bars[start..<end]) : []
            let maxA = slice.map { $0.amount ?? 0 }.max() ?? 0
            // 刻度与绘制区一致：顶部留白后，三档从 headroom*h 分布到 h
            let topInset = CGFloat(PanelGeometry.volumeHeadroom) * h
            let usable = h - topInset
            ZStack {
                ForEach(0...2, id: \.self) { k in
                    let val = maxA * Double(2 - k) / 2
                    Text(String(format: "%.0f", val / 1e8))
                        .font(.system(size: 9)).monospacedDigit()
                        .foregroundColor(tickColor)
                        .position(x: AxisSpace.priceLabelX(width: g.size.width),
                                  y: topInset + usable * CGFloat(k) / 2)
                }
                Text(L10n.t("亿"))
                    .font(.system(size: 9)).foregroundColor(tickColor)
                    .position(x: g.size.width - 12, y: topInset + usable / 2)
            }
        }
        .allowsHitTesting(false)
    }
}

/// 指标区 Y 轴：三档刻度（与 indicatorVertices 同映射，避免几何/刻度漂移）。
private struct IndicatorScale: View {
    let series: IndicatorSeries
    let bars: [Bar]
    let viewport: ChartViewport
    let tickColor: Color

    var body: some View {
        GeometryReader { g in
            let h = g.size.height
            let (start, count) = viewport.window(bars.count)
            let end = min(start + count, bars.count)
            let ticks = PanelGeometry.indicatorTicks(series, visible: start..<max(end, start))
            // 与绘制区一致：顶部留白后三档从 headroom*h 分布到 h
            let topInset = CGFloat(PanelGeometry.indicatorHeadroom) * h
            let usable = h - topInset
            ZStack {
                ForEach(0..<max(ticks.count, 1), id: \.self) { k in
                    let val = ticks.count > 0 ? ticks[k] : 0
                    Text(formatTick(val, kind: series.kind))
                        .font(.system(size: 9)).monospacedDigit()
                        .foregroundColor(tickColor)
                        .position(x: AxisSpace.priceLabelX(width: g.size.width),
                                  y: topInset + usable * CGFloat(k) / 2)
                }
            }
        }
        .allowsHitTesting(false)
    }

    /// 刻度格式：RSI 固定两位小数，MACD 三位，KDJ 两位。
    private func formatTick(_ v: Double, kind: IndicatorKind) -> String {
        switch kind {
        case .macd: return String(format: "%.2f", v)
        case .kdj, .rsi: return String(format: "%.0f", v)
        }
    }
}

/// 持仓区 Y 轴：占流通股% 的 high / mid / low 三档（与 holdingLine 同映射）。
private struct HoldingScale: View {
    let holdings: [HoldingPoint]
    let bars: [Bar]
    let viewport: ChartViewport
    let tickColor: Color

    var body: some View {
        GeometryReader { g in
            let h = g.size.height
            let dates = ChartGeometry.visibleSliceDates(bars, viewport: viewport)
            let range = PanelGeometry.holdingValueRange(holdings, visibleDates: dates)
                ?? (lo: (holdings.map(\.ratio).min() ?? 0), hi: (holdings.map(\.ratio).max() ?? 1))
            let hi = range.hi, lo = range.lo
            // 与折线绘制区一致：顶部留白后三档从 headroom*h 分布到 h
            let topInset = CGFloat(PanelGeometry.holdingHeadroom) * h
            let usable = h - topInset
            ZStack {
                ForEach(0...2, id: \.self) { k in
                    let val = hi - (hi - lo) * Double(k) / 2
                    Text(String(format: "%.2f%%", val))
                        .font(.system(size: 9)).monospacedDigit()
                        .foregroundColor(tickColor)
                        .position(x: AxisSpace.priceLabelX(width: g.size.width),
                                  y: topInset + usable * CGFloat(k) / 2)
                }
            }
        }
        .allowsHitTesting(false)
    }
}
