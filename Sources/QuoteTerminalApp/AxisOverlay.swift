import Core
import SwiftUI

/// 把 Metal 的 NDC 坐标换算成 SwiftUI 屏幕坐标（MTKView 铺满整个 frame）。
enum AxisSpace {
    static func screenX(_ ndc: Float, width: CGFloat) -> CGFloat {
        CGFloat((ndc + 1) / 2) * width
    }
    static func screenY(_ ndc: Float, height: CGFloat) -> CGFloat {
        CGFloat((1 - ndc) / 2) * height
    }
    /// Y 轴价格标签所在的水平中心：绘图区左边界与视图左缘之间取中点。
    static func priceLabelX(width: CGFloat) -> CGFloat {
        screenX(ChartGeometry.plotLeft, width: width) / 2
    }
}

private func priceText(_ p: Double) -> String {
    if abs(p) >= 10000 { return String(format: "%.0f", p) }
    if abs(p) >= 1 { return String(format: "%.2f", p) }
    return String(format: "%.3f", p)
}

/// K线坐标轴：Y 轴价格（5 档）+ X 轴时间（随周期格式化）+ 均线数值图例。
/// 纯文字层，叠加在 Metal 画布之上，不拦截手势。
struct KLineAxisOverlay: View {
    let bars: [Bar]
    let viewport: ChartViewport
    let period: BarPeriod
    let dark: Bool
    let palette: ChartPalette
    var layout: PanelLayout = .compute(showVolume: false, showHolding: false)

    private var tickColor: Color { dark ? Color(white: 0.70) : Color(white: 0.34) }

    /// 均线图例取值索引：光标在可见段的槽位 → 完整序列索引；无光标取窗口末端（最新可见根）。
    private var legendIndex: Int {
        let n = bars.count
        let (start, count) = viewport.window(n)
        if let c = viewport.cursor, c >= 0, c < count {
            return min(start + c, n - 1)
        }
        return min(start + count - 1, n - 1)
    }

    var body: some View {
        GeometryReader { g in
            let w = g.size.width
            let h = g.size.height
            ZStack {
                // Y 轴：价格档位（索引 0 = 最高价，位于绘图区顶部）
                ForEach(Array(ChartGeometry.priceLevels(bars, viewport: viewport).enumerated()),
                        id: \.offset) { idx, level in
                    let t = 1.0 - Double(idx) / 4.0
                    let ndcY = layout.klineBottom
                        + Float(t) * (layout.klineTop - layout.klineBottom)
                    Text(priceText(level))
                        .font(.system(size: 10))
                        .monospacedDigit()
                        .foregroundColor(tickColor)
                        .position(x: AxisSpace.priceLabelX(width: w),
                                  y: AxisSpace.screenY(ndcY, height: h))
                }
                // X 轴：时间刻度（与可见 K 线中心一一对应）
                ForEach(ChartGeometry.timeMarks(bars, viewport: viewport, period: period),
                        id: \.x) { mark in
                    Text(mark.label)
                        .font(.system(size: 10))
                        .monospacedDigit()
                        .foregroundColor(tickColor)
                        // 日期标签落在绘图底边(contentBottom)之下的专用日期带里：
                        // 之前用 -30 把标签画进绘图区内部，最低的蜡烛会压住日期文字（红圈处 11-20）。
                        // 现在内容底边已为标签预留 dateBand，故改到 contentBottom 下方 13pt。
                        .position(x: AxisSpace.screenX(mark.x, width: w),
                                  y: AxisSpace.screenY(layout.contentBottom, height: h) + 13)
                }
                // 均线图例：左上角绘图区内，色块 + MA周期 + 当前值（跟随光标）
                MALegend(
                    values: ChartGeometry.maValues(bars, at: legendIndex),
                    colors: palette.maColors,
                    dark: dark,
                    backdrop: Color(red: Double(palette.background.0),
                                    green: Double(palette.background.1),
                                    blue: Double(palette.background.2))
                )
                .position(
                    x: AxisSpace.screenX(ChartGeometry.plotLeft, width: w) + legendWidth / 2 + 6,
                    y: AxisSpace.screenY(layout.klineTop, height: h) + 12
                )
            }
        }
        .allowsHitTesting(false)
    }

    /// 图例估算宽度（两行布局，每行 3 项，约 3×94pt）。
    private var legendWidth: CGFloat { 288 }
}

/// 均线数值图例：6 条均线分两行（每行 3 条），每条显示颜色短线 + MA标签 + 数值。
/// v2.56：加半透明底衬 —— 图例浮在 Metal 画布之上，长期均线（近似水平）会横穿文字，
/// 加底衬后无论图形如何穿过都保持可读。
private struct MALegend: View {
    let values: [(period: Int, value: Double?)]
    let colors: [RGBA]
    let dark: Bool
    var backdrop: Color = .clear

    private func color(for i: Int) -> Color {
        guard i < colors.count else { return .gray }
        return Color(red: Double(colors[i].0), green: Double(colors[i].1), blue: Double(colors[i].2))
    }

    private func item(_ i: Int) -> some View {
        HStack(spacing: 3) {
            RoundedRectangle(cornerRadius: 1)
                .fill(color(for: i))
                .frame(width: 11, height: 2.5)
            if i < values.count {
                Text("MA\(values[i].period)")
                    .foregroundColor(color(for: i))
                Text(values[i].value.map { priceText($0) } ?? "--")
                    .foregroundColor(.secondary)
            }
        }
        .font(.system(size: 10))
        .monospacedDigit()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) { item(0); item(1); item(2) }
            HStack(spacing: 8) { item(3); item(4); item(5) }
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(backdrop.opacity(dark ? 0.68 : 0.82))
        )
    }
}

/// 分时坐标轴：Y 轴价格（含昨收基准档）+ X 轴交易时间。
struct MinuteAxisOverlay: View {
    let points: [MinutePoint]
    let prevClose: Double
    let dark: Bool
    /// v3.40：交易时段决定 X 轴真实时间刻度与均价量纲。
    var session: ChartGeometry.MinuteSession = .aShare

    // 分时模式始终全高，与默认 plotTop/plotBottom 一致
    private let layout: PanelLayout = .compute(showVolume: false, showHolding: false)

    private var tickColor: Color { dark ? Color(white: 0.70) : Color(white: 0.34) }

    var body: some View {
        GeometryReader { g in
            let w = g.size.width
            let h = g.size.height
            ZStack {
                ForEach(Array(ChartGeometry.minutePriceLevels(points, prevClose: prevClose,
                                                               session: session).enumerated()),
                        id: \.offset) { idx, level in
                    let t = 1.0 - Double(idx) / 4.0
                    let ndcY = layout.klineBottom
                        + Float(t) * (layout.klineTop - layout.klineBottom)
                    Text(priceText(level))
                        .font(.system(size: 10))
                        .monospacedDigit()
                        .foregroundColor(tickColor)
                        .position(x: AxisSpace.priceLabelX(width: w),
                                  y: AxisSpace.screenY(ndcY, height: h))
                }
                ForEach(ChartGeometry.minuteTimeMarks(points, session: session), id: \.x) { mark in
                    Text(mark.label)
                        .font(.system(size: 10))
                        .monospacedDigit()
                        .foregroundColor(tickColor)
                        .position(x: AxisSpace.screenX(mark.x, width: w), y: h - 10)
                }
            }
        }
        .allowsHitTesting(false)
    }
}
