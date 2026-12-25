import Foundation

/// 自选行右键菜单的动作标识。SwiftUI contextMenu 与键盘弹出的 AppKit NSMenu
/// 共用同一份命令表，避免两处逻辑漂移（v2.80）。
public enum WatchMenuAction: String, CaseIterable, Sendable {
    case openMSN
    case openXueqiu
    case openStockAnalysis
    case openFundamentals
    case openTradingView
    case openNotes
    case copyCode
    case removeWatch
}

/// 一条右键菜单命令：动作 + 中英文案 + 系统图标名 + 是否破坏性。
public struct WatchMenuCommand: Equatable, Sendable, Identifiable {
    public let action: WatchMenuAction
    public let title: String
    public let icon: String
    public let destructive: Bool
    public var id: WatchMenuAction { action }

    public init(action: WatchMenuAction, title: String, icon: String, destructive: Bool = false) {
        self.action = action
        self.title = title
        self.icon = icon
        self.destructive = destructive
    }
}

/// 自选列表键盘导航（纯函数，供 UI 与 CoreSmoke 共用）。
///
/// - 菜单命令表按代码能力生成，与 ContentView 右键菜单逐项对应；
/// - 上/下键在「分组展平后的代码序列」里逐行移动，越界时钳制在首尾。
public enum WatchlistNav {

    /// 按界面分组顺序展平的代码序列（A股 → 港股 → 美股 → 大宗 → 其他，组内保持原序）。
    public static func flattenedCodes(from items: [WatchItem]) -> [String] {
        WatchGroup.grouped(items).flatMap { $0.items.map { $0.code } }
    }

    /// 在当前代码基础上按 delta 移动一行；current 为 nil 时从首行起算。
    /// 到顶/到底不回绕（钳制），行为可预测。
    public static func move(from current: String?, codes: [String], delta: Int) -> String? {
        guard !codes.isEmpty else { return nil }
        let idx = current.flatMap { codes.firstIndex(of: $0) } ?? (delta > 0 ? -1 : 0)
        let next = max(0, min(codes.count - 1, idx + delta))
        return codes[next]
    }

    /// 键盘逐行移动时的列表滚动窗口决策（v2.88）。
    ///
    /// 语义：焦点 `focusIndex` 到达/越过当前可见窗口底行时，窗口整体下移 `step`（默认 5 行），
    /// 让焦点保持可见并露出后续行；v3.03 起向上导航提前到「距窗口顶部只剩 3 行」就上移 `step`，
    /// 让上方内容尽早露出。若焦点因「从鼠标 hover 行初次启动」而远距离跳出窗口，
    /// 则直接重定位窗口让焦点落在可见区内（底部往上 2 行 / 顶部往下 2 行）。
    ///
    /// - Parameters:
    ///   - focusIndex: 焦点行在展平 codes 中的下标
    ///   - windowTop: 当前窗口顶部行下标
    ///   - visibleCount: 可见行数（由 UI 按视口高度/行高估算）
    ///   - step: 每次滚动行数（默认 5）
    ///   - total: 列表总行数
    /// - Returns: 新的窗口顶部行下标（无需滚动时返回钳制后的原值）
    public static func scrollWindowTop(
        focusIndex: Int, windowTop: Int, visibleCount: Int, step: Int = 5, total: Int
    ) -> Int {
        guard total > 0, visibleCount > 0 else { return 0 }
        let maxTop = max(0, total - visibleCount)
        let top = min(max(0, windowTop), maxTop)
        let lastVisible = top + visibleCount - 1

        // 下键：焦点越过可见末行才整组下移 step（严格 >，滚后焦点落在新窗口第 2 行，不会抖动）。
        if focusIndex > lastVisible {
            if focusIndex - top > visibleCount {
                // 远距离跳跃（首次从鼠标中部启动）：重定位让焦点落在可见区靠下位置
                return min(maxTop, max(0, focusIndex - visibleCount + 2))
            }
            return min(maxTop, top + step)
        }
        // 上键：v3.03 提前触发——焦点距窗口顶部只剩 topEdge（3）行时就上移 step，
        // 让上方内容尽早露出；滚后焦点落在新窗口靠下位置，仍可见且不会立刻反向滚动。
        let topEdge = 3
        if focusIndex <= top + topEdge {
            if top - focusIndex > visibleCount {
                // 远距离向上跳跃（首次从鼠标中部启动）：重定位让焦点落在可见区靠上位置
                return max(0, focusIndex - 2)
            }
            return max(0, top - step)
        }
        return top
    }

    /// 右键菜单命令表：只列出该标的可用的能力。
    /// - MSN：所有标的都给入口（打开逻辑内部会按标的择路，大宗走 TradingView）。
    /// - 雪球：有对应个股 / ETF / 已实测指数页才显示，走系统默认浏览器（v3.31）。
    /// - stockanalysis：有对应个股/ETF 页才显示（v2.78 ETF 分流后 MAGS 有页）。
    /// - 基本面：仅有 statistics 页的股票显示（大宗/指数隐藏，v2.76）。
    /// - TradingView：有品种页才显示（大宗/外汇/贵金属）。
    /// - 复制代码 / 移出自选：恒定显示。
    public static func menuCommands(for code: String) -> [WatchMenuCommand] {
        var out: [WatchMenuCommand] = [
            WatchMenuCommand(action: .openMSN, title: L10n.t("在 MSN 财经打开"), icon: "chart.line.uptrend.xyaxis")
        ]
        if XueqiuLink.url(for: code) != nil {
            out.append(WatchMenuCommand(action: .openXueqiu, title: L10n.t("在浏览器打开雪球个股"), icon: "safari"))
        }
        if StockAnalysisLink.url(for: code) != nil {
            out.append(WatchMenuCommand(action: .openStockAnalysis, title: "stockanalysis.com", icon: "globe"))
        }
        if FundamentalsData.isAvailable(for: code) {
            // v3.36：菜单项标注 Space，与全局快捷键语义一致（仅当前高亮行生效）。
            out.append(WatchMenuCommand(action: .openFundamentals, title: L10n.t("基本面 · ROE/ROCE (Space)"), icon: "book.closed"))
        }
        if TradingViewLink.url(forCode: code) != nil {
            out.append(WatchMenuCommand(action: .openTradingView, title: L10n.t("TradingView 品种页"), icon: "chart.xyaxis.line"))
        }
        // 笔记对所有自选标的开放，纯文本，关闭窗口自动保存（v3.49）。
        out.append(WatchMenuCommand(action: .openNotes, title: L10n.t("笔记"), icon: "note.text"))
        out.append(WatchMenuCommand(action: .copyCode, title: L10n.t("复制代码 %@", String(describing: (code.uppercased()))), icon: "doc.on.doc"))
        out.append(WatchMenuCommand(action: .removeWatch, title: L10n.t("移出自选"), icon: "trash", destructive: true))
        return out
    }
}
