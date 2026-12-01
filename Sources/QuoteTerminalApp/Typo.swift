import SwiftUI

/// 排版层级（v2.56）。
///
/// 全 App 的字号/字重此前散落着 9/10/11/12/13/14/15/17/18/26 等魔法数字，
/// 缺少语义，信息层级只能靠肉眼辨析。这里固化成 7 级语义，
/// 每一级对应明确的角色，保证「重点突出、次要退后」。
///
/// 权重只用 regular/medium/semibold —— 中文在 macOS 上以 600 为上限，
/// 更高的字重会触发合成加粗、字形变宽导致相邻字挤压。
enum Typo {
    /// 主价格（视觉焦点，全局唯一的最大字号）
    case hero
    /// 标的名称（标题级）
    case title
    /// 关键指标数值（涨跌幅、指标值）
    case metric
    /// 正文（列表主文本）
    case body
    /// 次级标签
    case label
    /// 辅助说明（操作提示、状态）
    case caption
    /// 极次要元信息（代码、更新时间）
    case micro

    var size: CGFloat {
        switch self {
        case .hero:    return 26
        case .title:   return 17
        case .metric:  return 15
        case .body:    return 13
        case .label:   return 12
        case .caption: return 11
        case .micro:   return 10
        }
    }

    var weight: Font.Weight {
        switch self {
        case .hero:   return .medium
        case .title:  return .semibold
        case .metric: return .medium
        default:       return .regular
        }
    }

    func font(emphasized: Bool = false) -> Font {
        .system(size: size, weight: emphasized ? .semibold : weight)
    }

    /// 数字等宽（价格、涨跌幅、坐标刻度 —— 必须等宽，否则数字跳动）
    func monoFont(emphasized: Bool = false) -> Font {
        .system(size: size, weight: emphasized ? .semibold : weight, design: .default).monospacedDigit()
    }
}

/// 统一风格的分段控件。
///
/// macOS 原生 `.pickerStyle(.segmented)` 无法表达「可选值 + nil」（指标选择里的「无」），
/// 且三组控件风格不统一。此组件为三组（图表模式 / 周期 / 指标）提供同一套视觉：
/// 圆角容器 + 选中态填充 + 未选中项之间的细分隔线，整体高度 22pt，适配终端的信息密度。
struct SegmentedStrip<Item: Hashable & Identifiable>: View {
    let items: [Item]
    let title: (Item) -> String
    @Binding var selection: Item
    /// 选中时触发的副作用（切周期需重置视口等）
    var onSelect: ((Item) -> Void)? = nil
    /// 每项的最小宽度
    var minWidth: CGFloat = 30
    /// 未选中项的文字色。图表工作区需传入 `WorkTheme.secondary`（不依赖 appearance）。
    var secondaryColor: Color = Color.primary.opacity(0.55)
    /// 未选中轨道底色
    var trackColor: Color = Color.secondary.opacity(0.12)

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                Button {
                    guard selection != item else { return }
                    selection = item
                    onSelect?(item)
                } label: {
                    Text(title(item))
                        .font(.system(size: 11, weight: selection == item ? .semibold : .regular))
                        .foregroundStyle(selection == item ? Color.white : secondaryColor)
                        .frame(minWidth: minWidth)
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .background(selection == item ? Color.accentColor : Color.clear)
                if idx < items.count - 1 && selection != item {
                    // 必须固定宽度：SwiftUI 的 Divider 默认 maxWidth:.infinity，
                    // 放进横向 HStack 时一旦外层给了富余空间就会横向撑开，
                    // 把分段项之间的分隔线变成一大片空白。
                    Divider().frame(width: 1, height: 11)
                }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 5).fill(trackColor)
        )
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .overlay(
            RoundedRectangle(cornerRadius: 5)
                .stroke(secondaryColor.opacity(0.22), lineWidth: 0.5)
        )
    }
}
