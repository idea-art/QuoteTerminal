import Core
import SwiftUI

/// 图表渲染场景（v2.56）。
///
/// 之前 `ContentView.chartVerts` 是 computed property：SwiftUI 每次 body 求值都会
/// 重建全部 2000 根 K 线的几何顶点（约 3.6 万顶点），悬停十字光标时更是每帧重算。
/// 现把渲染输入整体封装为值类型下传给 `ChartView`，由其 Coordinator 负责差量重算：
/// - 静态几何（K线/均线/成交额/持仓/指标）仅在场景指纹变化时重建；
/// - 十字光标单独叠加（见 `ChartGeometry.cursorOverlay`），交互期只重算十余个顶点。
struct ChartScene {
    enum Mode { case kline, minute }

    var mode: Mode = .kline
    var bars: [Bar] = []
    var minutes: [MinutePoint] = []
    var prevClose: Double = 0
    /// v3.40：分时交易时段（决定 X 轴时间映射与均价量纲）。
    var minuteSession: ChartGeometry.MinuteSession = .aShare
    var viewport: ChartViewport = ChartViewport()
    var layout: PanelLayout = .compute(showVolume: false, showHolding: false, holdingAvailable: false)
    var holdings: [HoldingPoint] = []
    var indicator: IndicatorSeries?
    var palette: ChartPalette = .light
    /// 数据版本戳（桥接 captured_at）：桥接热更新后必变，用于让静态几何失效重算。
    var dataVersion: String = ""

    /// 场景指纹：只取 O(1) 的摘要字段，避免每次比较都遍历全部 K 线。
    /// 覆盖所有影响静态几何的因素：模式、数据规模与首尾值、缩放平移、面板布局、
    /// 持仓与指标规模、配色、数据版本。
    var fingerprint: String {
        let b = bars
        let first = b.first
        let last = b.last
        let m = minutes
        let hold = holdings
        let ind = indicator
        var s = mode == .kline ? "K" : "M"
        s += "|\(b.count)|\(first?.date ?? "-")|\(last?.date ?? "-")|\(Self.fmt(last?.close))"
        s += "|\(m.count)|\(Self.fmt(m.last?.p))"
        s += "|\(minuteSession == .aShare ? "A" : minuteSession == .hk ? "H" : "U")"
        s += "|\(Self.fmt(Double(viewport.zoom)))|\(Self.fmt(Double(viewport.pan)))|\(viewport.baseCount)"
        s += "|\(layoutFingerprint)"
        s += "|\(hold.count)|\(Self.fmt(hold.last?.ratio))"
        s += "|\(ind?.kind.rawValue ?? "-")|\(ind?.count ?? 0)|\(Self.fmt(ind.flatMap { $0.bars.last ?? nil }))"
        s += "|\(paletteKey)|\(dataVersion)"
        return s
    }

    private static func fmt(_ v: Double?) -> String {
        guard let v else { return "-" }
        return String(format: "%.4f", v)
    }

    private var layoutFingerprint: String {
        func f(_ v: Float?) -> String {
            guard let v else { return "-" }
            return String(format: "%.4f", v)
        }
        var s = f(layout.klineTop) + "," + f(layout.klineBottom)
        s += "," + f(layout.volumeTop) + "," + f(layout.volumeBottom)
        s += "," + f(layout.holdingTop) + "," + f(layout.holdingBottom)
        s += "," + f(layout.indicatorTop) + "," + f(layout.indicatorBottom)
        s += layout.volumeExpanded ? ",1" : ",0"
        s += layout.holdingExpanded ? ",1" : ",0"
        s += layout.indicatorExpanded ? ",1" : ",0"
        return s
    }

    private var paletteKey: String {
        let p = palette
        func c(_ v: RGBA) -> String { String(format: "%.3f,%.3f,%.3f", v.0, v.1, v.2) }
        var s = c(p.up) + "," + c(p.down) + "," + c(p.avg) + "," + c(p.grid)
        s += "," + c(p.cursor) + "," + c(p.baseline) + "," + c(p.background)
        return s
    }

    /// 静态几何（不含十字光标）。
    func buildStaticVerts() -> [Vertex] {
        switch mode {
        case .kline:
            var v = ChartGeometry.candles(bars, viewport: viewport, palette: palette,
                                          top: layout.klineTop, bottom: layout.klineBottom,
                                          includeCursor: false)
            if layout.volumeTop != nil {
                v += PanelGeometry.volumeBars(bars, viewport: viewport,
                                              palette: palette, layout: layout,
                                              includeCursor: false)
            }
            if layout.holdingTop != nil {
                let dates = ChartGeometry.visibleSliceDates(bars, viewport: viewport)
                v += PanelGeometry.holdingLine(holdings, visibleDates: dates, viewport: viewport,
                                               palette: palette, layout: layout,
                                               includeCursor: false)
            }
            if layout.indicatorTop != nil, let series = indicator {
                v += PanelGeometry.indicatorVertices(series, viewport: viewport,
                                                    palette: palette, layout: layout,
                                                    includeCursor: false)
            }
            return v
        case .minute:
            return ChartGeometry.minutes(minutes, prevClose: prevClose, viewport: viewport,
                                         palette: palette, includeCursor: false,
                                         session: minuteSession)
        }
    }

    /// 十字光标叠加（主图 + 指标 + 成交额 + 持仓区，四区横向严格联动）。
    /// v2.57 修复：成交额与持仓的光标原先嵌在静态几何里，而静态几何指纹不含 cursor，
    /// 导致悬停时这两区的竖线停在旧位置不动。现全部改走动态叠加层 —— 仍是 O(1) 顶点数。
    func buildCursorVerts() -> [Vertex] {
        guard viewport.cursor != nil else { return [] }
        switch mode {
        case .kline:
            let visible = viewport.window(bars.count).count
            var v = ChartGeometry.cursorOverlay(bars: bars, viewport: viewport, palette: palette,
                                                top: layout.klineTop, bottom: layout.klineBottom)
            if layout.indicatorTop != nil, let series = indicator {
                v += PanelGeometry.indicatorCursor(series, viewport: viewport,
                                                   palette: palette, layout: layout)
            }
            if layout.volumeTop != nil {
                v += PanelGeometry.volumeCursor(viewport: viewport, palette: palette,
                                                layout: layout, visibleCount: visible)
            }
            if layout.holdingTop != nil {
                v += PanelGeometry.holdingCursor(visibleCount: visible, viewport: viewport,
                                                 palette: palette, layout: layout)
            }
            return v
        case .minute:
            return ChartGeometry.minutesCursorOverlay(minutes, prevClose: prevClose,
                                                       viewport: viewport, palette: palette,
                                                       session: minuteSession)
        }
    }
}
