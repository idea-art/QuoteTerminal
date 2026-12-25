import Core
import SwiftUI

/// 右上角工具按钮组：可拖拽重排，顺序写入 UserDefaults，下次启动按存档恢复。
///
/// 实现选择：保留原生 Button 处理点击，叠加 SwiftUI DragGesture 做
/// 「拖起 → 让位 → 落位」，而不是系统 drag/drop。原生 NSToolbar 的自定义区域
/// 由 SwiftUI 托管，跨 NSHostingView 的 NSDraggingSession 在 toolbar 上不稳定；
/// 并行手势的位置计算完全可控，且不需要把 toolbar 降级成自绘控件。
struct DraggableToolbar: View {
    private let cellWidth: CGFloat = 28
    private let spacing: CGFloat = 4
    private let isActive: (ToolbarTool) -> Bool
    private let action: (ToolbarTool) -> Void
    /// v3.33：标题栏是自绘灰底，SwiftUI 的 Color.primary/secondary 在 NSToolbar 里
    /// 可能解析成与灰底同色而完全不可见，故按 colorScheme 传显式高对比色。
    private let dark: Bool

    @State private var order: [ToolbarTool]
    @State private var dragging: ToolbarTool?
    @State private var dragOffset: CGFloat = 0

    init(isActive: @escaping (ToolbarTool) -> Bool,
         action: @escaping (ToolbarTool) -> Void,
         dark: Bool) {
        self.isActive = isActive
        self.action = action
        self.dark = dark
        _order = State(initialValue: ToolbarOrdering.load())
    }

    var body: some View {
        HStack(spacing: spacing) {
            ForEach(order, id: \.self) { tool in
                button(for: tool)
            }
        }
        .animation(.easeInOut(duration: 0.12), value: targetPosition)
    }

    private func button(for tool: ToolbarTool) -> some View {
        let active = isActive(tool)
        let isDragging = dragging == tool
        // 保留原生 Button 的点击/辅助功能语义；拖拽用 simultaneousGesture 并行识别，
        // minimumDistance 5pt 保证短按只触发 Button action，不会被误判为排序。
        return Button { action(tool) } label: {
            Image(systemName: symbol(tool, active: active))
                .font(.system(size: tool == .help ? 13 : 14, weight: .medium))
                .foregroundStyle(iconColor(tool: tool))
                .frame(width: cellWidth, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(helpText(tool, active: active))
        .opacity(isDragging ? 0.5 : 1)
        .scaleEffect(isDragging ? 1.1 : 1)
        .offset(x: isDragging ? dragOffset : shift(for: tool))
        .zIndex(isDragging ? 10 : 0)
        .overlay(alignment: .leading) {
            if targetTool == tool, !isDragging, targetPosition != dragFromIndex {
                Rectangle()
                    .fill(Color.accentColor)
                    .frame(width: 2, height: 18)
                    .offset(x: -3)
            }
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 5, coordinateSpace: .local)
                .onChanged { value in
                    if dragging == nil { dragging = tool }
                    guard dragging == tool, let from = dragFromIndex else { return }
                    let step = cellWidth + spacing
                    let low = -CGFloat(from) * step
                    let high = CGFloat(order.count - 1 - from) * step
                    dragOffset = min(max(value.translation.width, low), high)
                }
                .onEnded { _ in
                    guard dragging == tool else { return }
                    let from = dragFromIndex ?? 0
                    let to = targetPosition ?? from
                    if from != to {
                        let next = ToolbarOrdering.moving(order, from: from, to: to)
                        order = ToolbarOrdering.save(next)
                    }
                    dragging = nil
                    dragOffset = 0
                }
        )
    }

    private var dragFromIndex: Int? {
        guard let dragging else { return nil }
        return order.firstIndex(of: dragging)
    }

    private var targetPosition: Int? {
        guard let from = dragFromIndex else { return nil }
        let delta = Int((dragOffset / (cellWidth + spacing)).rounded())
        return min(max(from + delta, 0), order.count - 1)
    }

    private var targetTool: ToolbarTool? {
        guard let position = targetPosition else { return nil }
        return order[position]
    }

    /// 让位：源按钮与目标之间的按钮整体平移一格，形成插入通道。
    private func shift(for tool: ToolbarTool) -> CGFloat {
        guard let from = dragFromIndex, let to = targetPosition,
              let index = order.firstIndex(of: tool), index != from else { return 0 }
        let step = cellWidth + spacing
        if from < index && index <= to { return -step }
        if from > index && index >= to { return step }
        return 0
    }

    /// 显式色值，避免 NSToolbar 内 Color.primary/secondary 与自绘灰底同色而隐形。
    private func iconColor(tool: ToolbarTool) -> Color {
        if dark {
            return tool == .help ? Color.white.opacity(0.62) : Color.white.opacity(0.88)
        }
        return tool == .help ? Color.black.opacity(0.45) : Color.black.opacity(0.75)
    }

    private func symbol(_ tool: ToolbarTool, active: Bool) -> String {
        switch tool {
        case .rank: return "list.number"
        case .cli: return active ? "xmark" : "terminal"
        case .marketNews: return active ? "xmark" : "newspaper"
        case .help: return "questionmark.circle"
        }
    }

    /// 悬停提示 = 功能窗口说明 + 快捷键 / 交互方式。
    /// .help() 支持多行，用 \n 分行：首行功能，次行快捷键，末行窗口内交互。
    private func helpText(_ tool: ToolbarTool, active: Bool) -> String {
        switch tool {
        case .rank:
            return L10n.t("市场排行榜 · A股 / 港股 / 美股\n")
                + L10n.t("点击图标打开 · Esc 关闭窗口\n")
                + L10n.t("窗口内：↑↓ 选中 · Enter 打开")
        case .cli:
            return active
                ? L10n.t("关闭命令行，返回 K线行情\n快捷键 T 或 Esc 收起")
                : L10n.t("打开 CLI 命令工作区\n快捷键 T 呼出 · ↑↓ 历史命令\nTab 用悬停自选股的规范代码补全输入行")
        case .marketNews:
            return active
                ? L10n.t("关闭市场新闻，返回 K线行情\n快捷键 N 或 Esc 收起")
                : L10n.t("打开市场新闻 · MSN 财经\n快捷键 N 呼出 · 窗口内 ↑↓ 选中 · Enter 打开正文")
        case .help:
            return L10n.t("快捷键与操作说明\n点击图标打开 · Esc 关闭")
        }
    }
}
