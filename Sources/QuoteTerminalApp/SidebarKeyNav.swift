import AppKit
import Core
import Combine
import Foundation
import SwiftUI

/// 侧栏键盘导航控制器（v2.80，v2.89 重构菜单为自绘浮层）。
///
/// 需求：鼠标悬停在左侧自选股区域时——
/// - 上/下键：逐行移动焦点高亮；
/// - 右键：在当前焦点行呼出菜单；左键：收起菜单；
/// - 菜单内用方向键选择、回车确认、Esc 取消。
///
/// 实现要点：用本地 NSEvent 监听器捕获所有按键。菜单不再用 `NSMenu.popUp`——
/// 后者会进入模态键盘跟踪循环，本地 monitor 在此期间收不到事件，导致「左键收起」
/// 只能靠 CGEventTap（app 无辅助功能权限时创建失败）。改为自绘菜单浮层 + 键盘
/// 状态机（menuOpen/menuSelection）后，菜单生命周期完全由本地 monitor 掌控，无需任何权限。
@MainActor
final class SidebarKeyNav: NSObject, ObservableObject {

    /// 当前焦点行代码（驱动大字覆盖层）。发布以触发 SwiftUI 重绘。
    @Published var focusedCode: String? = nil
    /// 鼠标是否在侧栏区域（由 ContentView 的 onHover 维护）。
    @Published var isPointerInSidebar = false
    /// 侧栏是否由键盘激活（v3.00：`[` 锁定导航，不再依赖鼠标悬停）。
    @Published var isSidebarKeyboardActive = false
    /// 菜单是否打开（驱动 ContentView 绘制自绘菜单浮层）。
    @Published var menuOpen = false
    /// 菜单当前选中项索引（驱动高亮）。
    @Published var menuSelection = 0
    /// 菜单要显示的命令（打开时由 provider 注入）。
    @Published var menuCommands: [WatchMenuCommand] = []

    /// 取当前展平的代码序列（由 ContentView 注入，读到最新 watchlist）。
    var codesProvider: () -> [String] = { [] }
    /// 当前鼠标 hover 的代码（由 ContentView 注入，v2.88：作为上下键导航起点）。
    var hoveredCodeProvider: () -> String? = { nil }
    /// 焦点变化时回调（更新 selected + 大字覆盖层）。
    var onFocusChanged: (String) -> Void = { _ in }
    /// 取某行右键菜单命令表（由 ContentView 注入，复用右键同一份命令）。
    var menuCommandsProvider: (String) -> [WatchMenuCommand] = { _ in [] }
    /// 选中菜单命令后的执行体（由 ContentView 注入，复用 performMenuAction）。
    var onMenuAction: (WatchMenuAction) -> Void = { _ in }
    /// T 键：呼出 CLI 工作区（等价于点工具栏 CLI 按钮，输入框自动聚焦）。
    /// v2.82：Tab 被系统焦点导航吞掉不响应，改绑字母 T（键码 17）。
    var onOpenCLI: () -> Void = {}
    /// N 键：切换市场新闻工作区（v2.91，等价于点工具栏市场新闻按钮）。
    var onOpenMarketNews: () -> Void = {}
    /// M 键：打开当前高亮自选股所属市场组的热力图窗口（v2.98，键码 46）。
    var onOpenHeatmap: () -> Void = {}
    /// `[` 键：激活侧栏键盘导航（v3.00，键码 33）。
    var onActivateSidebar: () -> Void = {}
    /// `]` 键：激活 K 线区域键盘操作（v3.00，键码 30）。
    var onActivateChart: () -> Void = {}
    /// `=` 键：呼出添加自选股窗口（v3.01，键码 24）。
    var onAddWatch: () -> Void = {}
    /// S 键：呼出当前个股的基本面窗口（v3.02，键码 1）。
    var onOpenFundamentals: () -> Void = {}
    /// 空格键：等价于右键「基本面」，仅对当前高亮自选股生效；无高亮行静默忽略（v3.35 F10，v3.36 改空格）。
    var onOpenFundamentalsForHighlighted: () -> Void = {}
    /// R 键：刷新实时行情（等价于点控制栏刷新按钮，v3.47）。
    var onRefreshQuotes: () -> Void = {}
    /// Esc 键：在 CLI 工作区时关闭 CLI 回到 K 线（v2.84）。
    var onCloseCLI: () -> Void = {}
    /// 当前是否在 CLI 工作区（由 ContentView 注入，避免 SidebarKeyNav 依赖 UI 状态）。
    var isCLIActive: () -> Bool = { false }
    /// CLI 输入区上/下键历史回滚：delta = -1（上键，翻更早）/ +1（下键，翻更新）。
    /// 由 CliPanel 在 onAppear 注册、onDisappear 清空（v2.87）。
    var onCLIHistory: ((Int) -> Void)? = nil
    /// CLI 输入区 Tab 补全：把悬停代码暂存区的规范代码填入命令行（v3.32）。
    /// 由 CliPanel 在 onAppear 注册、onDisappear 清空。
    var onCLITabComplete: (() -> Void)? = nil
    /// 当前是否在市场新闻工作区（由 ContentView 注入，v2.93）。
    var isMarketNewsActive: () -> Bool = { false }
    /// 市场新闻上/下键移动高亮：delta = -1（上）/ +1（下）。
    /// 由 MarketNewsPanel 在 onAppear 注册、onDisappear 清空（v2.93）。
    var onMarketNewsMove: ((Int) -> Void)? = nil
    /// 市场新闻回车打开当前高亮项正文（v2.93）。
    var onMarketNewsOpen: (() -> Void)? = nil
    /// 市场新闻 Esc 关闭页面回到 K 线（v2.97）。
    var onMarketNewsClose: (() -> Void)? = nil
    /// 排行榜窗口是否为当前 key window（由 RankWindowManager 注入，v2.94）。
    /// 独立窗口非主工作区标签，需单独判断，避免方向键/T/N 误触发主窗口逻辑。
    var isRankWindowActive: () -> Bool = { false }
    /// 排行榜上/下键移动高亮：delta = -1（上）/ +1（下）。
    var onRankMove: ((Int) -> Void)? = nil
    /// 排行榜回车打开当前高亮行的行情网页（v2.94）。
    var onRankOpen: (() -> Void)? = nil
    /// 排行榜 Esc 关闭窗口（v2.95）。
    var onRankClose: (() -> Void)? = nil
    /// 新闻内容窗口是否为当前 key window（由 NewsReaderWindowManager 注入，v2.96）。
    var isNewsReaderActive: () -> Bool = { false }
    /// 新闻内容窗口 Esc 关闭（v2.96）。
    var onNewsReaderClose: (() -> Void)? = nil
    /// 热力图窗口是否为当前 key window（由 HeatmapWindowManager 注入，v2.98）。
    var isHeatmapWindowActive: () -> Bool = { false }
    /// 热力图窗口 Esc 关闭（v2.98）。
    var onHeatmapClose: (() -> Void)? = nil
    /// 个股基本面窗口是否为当前 key window（由 FundamentalsWindowManager 注入，v2.99）。
    var isFundamentalsWindowActive: () -> Bool = { false }
    /// 个股基本面窗口 Esc 关闭（v2.99）。
    var onFundamentalsClose: (() -> Void)? = nil
    /// 个股笔记窗口是否为当前 key window（由 StockNotesWindowManager 注入，v3.49）。
    var isNotesWindowActive: () -> Bool = { false }
    /// 个股笔记窗口 Esc 关闭（v3.49）。
    var onNotesClose: (() -> Void)? = nil

    private var monitor: Any?

    /// 键码（macOS 虚拟键码，与键盘布局无关）。
    private enum KeyCode {
        static let up: UInt16 = 126
        static let down: UInt16 = 125
        static let left: UInt16 = 123
        static let right: UInt16 = 124
        static let returnKey: UInt16 = 36
        /// 字母 T（v2.82 取代 Tab=48；Tab 被系统焦点导航吞掉不触发）。
        static let t: UInt16 = 17
        /// 字母 N（v2.91：切换市场新闻工作区）。
        static let n: UInt16 = 45
        /// 字母 M（v2.98：热力图）。
        static let m: UInt16 = 46
        /// `[` / `]`（v3.00：激活侧栏 / K 线区域）。
        static let bracketLeft: UInt16 = 33
        static let bracketRight: UInt16 = 30
        /// `=`（v3.01：呼出添加自选股窗口）。
        static let equal: UInt16 = 24
        /// 字母 S（v3.02：当前个股基本面窗口）。
        static let s: UInt16 = 1
        /// 字母 R（v3.47：刷新实时行情）。
        static let r: UInt16 = 15
        /// Space（v3.36：右键「基本面」快捷键；v3.35 曾用 F10=109，因冲突改键）。
        static let space: UInt16 = 49
        /// Esc（v2.84：CLI 界面按 Esc 回 K 线）。
        static let escape: UInt16 = 53
        /// Tab（v3.32：CLI 输入行代码补全；键码 48 曾用于呼出 CLI，后被系统焦点导航吞噬，
        /// 本次仅在「输入框持有焦点」时拦截，不让其改变焦点）。
        static let tab: UInt16 = 48
    }

    func install() {
        guard monitor == nil else { return }
        diagnosticLog("installed monitor")
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return MainActor.assumeIsolated {
                self.handle(event)
            }
        }
    }

    /// 诊断日志：记录每次 keyDown 与守卫状态，追加到 /tmp/qt_keynav_debug.log（32KB 截断）。
    private func diagnosticLog(_ msg: String) {
        let first = NSApp.keyWindow?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        let ts = ISO8601DateFormatter().string(from: Date())
        let line = "\(ts) \(msg) sidebar=\(isPointerInSidebar) menu=\(menuOpen) first=\(first)\n"
        sidebarAppendLog(line)
    }

    func uninstall() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        closeMenu()
    }

    deinit {
        // deinit 非隔离上下文：monitor 是普通对象，直接移除即可。
        if let monitor { NSEvent.removeMonitor(monitor) }
    }

    // MARK: - 菜单状态机

    private func openMenu() {
        let codes = codesProvider()
        guard let code = focusedCode ?? codes.first else { return }
        menuCommands = menuCommandsProvider(code)
        guard !menuCommands.isEmpty else { return }
        menuSelection = 0
        menuOpen = true
        diagnosticLog("menu open for \(code) items=\(menuCommands.count)")
    }

    private func closeMenu() {
        guard menuOpen else { return }
        menuOpen = false
        diagnosticLog("menu close")
    }

    private func moveMenu(_ delta: Int) {
        guard menuOpen, !menuCommands.isEmpty else { return }
        let next = max(0, min(menuCommands.count - 1, menuSelection + delta))
        menuSelection = next
        diagnosticLog("menu select \(menuCommands[next].title)")
    }

    private func confirmMenu() {
        guard menuOpen, menuSelection < menuCommands.count else { return }
        let cmd = menuCommands[menuSelection]
        closeMenu()
        diagnosticLog("menu confirm \(cmd.title)")
        onMenuAction(cmd.action)
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let code = event.keyCode

        // v2.94：排行榜是独立 key window。它激活时优先接管方向键/回车，
        // 其余键原样放行给窗口内控件（Picker 等），且不再触发主窗口的 T/N/侧栏逻辑。
        if isRankWindowActive() {
            switch code {
            case KeyCode.up, KeyCode.down:
                guard let cb = onRankMove else { return event }
                diagnosticLog(code == KeyCode.up ? "rank move up" : "rank move down")
                cb(code == KeyCode.up ? -1 : 1)
                return nil
            case KeyCode.returnKey:
                guard let cb = onRankOpen else { return event }
                diagnosticLog("rank open (Enter)")
                cb()
                return nil
            case KeyCode.escape:
                // v2.95：排行榜激活时 Esc 关闭窗口（吞掉事件，不透传给主窗口 Esc 语义）。
                diagnosticLog("rank close (Esc)")
                onRankClose?()
                return nil
            default:
                return event
            }
        }

        // v2.96：新闻内容窗口是独立 key window。它激活时 Esc 关闭窗口并吞掉事件，
        // 其余键放行给 NSTextView（复制/滚动等），不触发主窗口的 T/N/侧栏逻辑。
        if isNewsReaderActive() {
            if code == KeyCode.escape {
                diagnosticLog("news reader close (Esc)")
                onNewsReaderClose?()
                return nil
            }
            return event
        }

        // v2.98：热力图是原生 NSWindow。它激活时 Esc 关闭窗口；其余键放行给工具栏，
        // 不触发主窗口的 T/N/M 热键与侧栏导航。
        if isHeatmapWindowActive() {
            if code == KeyCode.escape {
                diagnosticLog("heatmap close (Esc)")
                onHeatmapClose?()
                return nil
            }
            return event
        }

        // v2.99：个股基本面窗口（原生 NSWindow）激活时 Esc 关闭；其余键放行给
        // 窗口内的 SwiftUI 控件，且不触发主窗口 T/N/M 热键与侧栏导航。
        if isFundamentalsWindowActive() {
            if code == KeyCode.escape {
                diagnosticLog("fundamentals close (Esc)")
                onFundamentalsClose?()
                return nil
            }
            return event
        }

        // v3.49：笔记窗口为原生 NSWindow，输入文字须原样放行，不触发主窗口热键与侧栏导航；
        // Esc 关闭窗口（关闭时自动保存）。
        if isNotesWindowActive() {
            if code == KeyCode.escape {
                onNotesClose?()
                return nil
            }
            return event
        }

        // v3.36：空格键等价右键菜单「基本面」，只作用于当前高亮自选股。
        // CLI 工作区：空格永远是命令行的普通字符，一律原样放行（不依赖输入框焦点）。
        // 其它 NSText（添加自选股搜索框等）持有焦点时同样放行，不吞掉用户输入的空格。
        // 菜单打开时先收起，避免窗口弹出后浮层残留；无高亮行时放行，保留滚动等默认行为。
        if code == KeyCode.space, mods.isEmpty {
            if isCLIActive() { return event }
            if let first = NSApp.keyWindow?.firstResponder, first is NSText {
                return event
            }
            if menuOpen { closeMenu() }
            guard focusedCode != nil || hoveredCodeProvider() != nil else { return event }
            diagnosticLog("Space -> onOpenFundamentalsForHighlighted")
            onOpenFundamentalsForHighlighted()
            return nil
        }

        // v2.89：菜单打开时，方向键/回车/左键/Esc 全部由本状态机接管。
        // 菜单是自绘浮层（非 NSMenu 模态循环），本地 monitor 始终有效。
        if menuOpen {
            switch code {
            case KeyCode.up:
                moveMenu(-1); return nil
            case KeyCode.down:
                moveMenu(1); return nil
            case KeyCode.returnKey:
                confirmMenu(); return nil
            case KeyCode.left, KeyCode.escape:
                closeMenu(); return nil
            case KeyCode.right:
                return nil // 菜单内右键保持打开，吞掉避免重复弹出
            default:
                break
            }
        }

        // v2.84：Esc 全局热键——只要处于 CLI 工作区就关闭回 K 线。
        // 放最前、不受鼠标位置与 NSText 焦点守卫影响：CLI 输入框持有焦点时 Esc 也要能退出。
        if code == KeyCode.escape, mods.isEmpty, isCLIActive() {
            diagnosticLog("Esc -> onCloseCLI")
            onCloseCLI()
            return nil
        }

        // v2.97：市场新闻工作区 Esc 关闭回 K 线。与 CLI Esc 同层、早于 NSText 守卫；
        // 菜单打开时 Esc 已由上方菜单状态机消费（仅收起菜单），不会误退出新闻页。
        if code == KeyCode.escape, mods.isEmpty, isMarketNewsActive() {
            diagnosticLog("Esc -> onCloseMarketNews")
            onMarketNewsClose?()
            return nil
        }

        // v2.83：T 是全局热键（等价点工具栏 CLI 按钮），提前到鼠标守卫之前处理。
        if code == KeyCode.t, mods.isEmpty {
            diagnosticLog("T pressed")
            if let first = NSApp.keyWindow?.firstResponder, first is NSText {
                diagnosticLog("T skipped (NSText focus)")
                return event
            }
            diagnosticLog("T -> onOpenCLI")
            onOpenCLI()
            return nil
        }

        // v2.91：N 是全局热键（切换市场新闻），与 T 一样避开文本输入区。
        if code == KeyCode.n, mods.isEmpty {
            if let first = NSApp.keyWindow?.firstResponder, first is NSText {
                diagnosticLog("N skipped (NSText focus)")
                return event
            }
            diagnosticLog("N -> onOpenMarketNews")
            onOpenMarketNews()
            return nil
        }

        // v2.98：M 全局热键——打开当前高亮自选股所属市场的热力图，避开文本输入区。
        // 热力图窗口激活时，上面的分支会先放行事件，不会重复触发本热键。
        if code == KeyCode.m, mods.isEmpty {
            if let first = NSApp.keyWindow?.firstResponder, first is NSText {
                diagnosticLog("M skipped (NSText focus)")
                return event
            }
            diagnosticLog("M -> onOpenHeatmap")
            onOpenHeatmap()
            return nil
        }

        // v3.00：`[` / `]` 激活自选股 / K 线区域，同样避开文本输入区。
        if code == KeyCode.bracketLeft, mods.isEmpty {
            if let first = NSApp.keyWindow?.firstResponder, first is NSText {
                return event
            }
            diagnosticLog("[ -> activate sidebar")
            onActivateSidebar()
            return nil
        }
        if code == KeyCode.bracketRight, mods.isEmpty {
            if let first = NSApp.keyWindow?.firstResponder, first is NSText {
                return event
            }
            diagnosticLog("] -> activate chart")
            onActivateChart()
            return nil
        }

        // v3.03：`=` 在 CLI 命令行是功能保留字符——即使输入框持有焦点也呼出添加自选股窗口，
        // 并吞掉事件，不会把 "=" 写进命令行。其它文本区（如添加窗口的搜索框）仍可正常输入。
        if code == KeyCode.equal, mods.isEmpty {
            if isCLIActive() || !(NSApp.keyWindow?.firstResponder is NSText) {
                diagnosticLog("= -> onAddWatch (reserved in CLI)")
                onAddWatch()
                return nil
            }
        }

        // v3.02：S 全局热键呼出当前个股基本面窗口，文本输入区不吞键。
        if code == KeyCode.s, mods.isEmpty {
            if let first = NSApp.keyWindow?.firstResponder, first is NSText {
                return event
            }
            diagnosticLog("S -> onOpenFundamentals")
            onOpenFundamentals()
            return nil
        }

        // v3.47：R 全局热键刷新实时行情（与控制栏刷新按钮同语义）。
        // 与 T/N/M/S 一致：裸键才响应（Cmd-R 等组合键放行给系统/WKWebView），
        // 文本输入区（CLI 命令行 / 添加自选股搜索框等）不吞键，保证字母 r 可正常输入。
        // 排行榜 / 新闻阅读 / 热力图 / 基本面等独立窗口激活时，上面的分支已提前放行，
        // 不会在主窗口触发刷新；菜单打开时先收起，避免浮层残留。
        if code == KeyCode.r, mods.isEmpty {
            if let first = NSApp.keyWindow?.firstResponder, first is NSText {
                return event
            }
            if menuOpen { closeMenu() }
            diagnosticLog("R -> onRefreshQuotes")
            onRefreshQuotes()
            return nil
        }

        // v2.87：CLI 工作区 + 输入区持有焦点时，上/下键用于历史命令回滚。
        if isCLIActive(), let cb = onCLIHistory,
           code == KeyCode.up || code == KeyCode.down,
           let first = NSApp.keyWindow?.firstResponder, first is NSText {
            diagnosticLog(code == KeyCode.up ? "CLI history up" : "CLI history down")
            cb(code == KeyCode.up ? -1 : 1)
            return nil
        }

        // v3.32：CLI 工作区 + 输入区持有焦点时，Tab 补全悬停代码暂存区。
        // 只在输入框为第一响应者时吞掉 Tab，避免影响系统焦点导航；
        // 无暂存代码时回调内部自行 no-op，Tab 仍被吞（保证不跳出输入框）。
        if code == KeyCode.tab, mods.isEmpty, isCLIActive(),
           let first = NSApp.keyWindow?.firstResponder, first is NSText,
           let cb = onCLITabComplete {
            diagnosticLog("CLI Tab complete")
            cb()
            return nil
        }

        // v2.93：市场新闻工作区——上下键移动高亮、回车打开正文。
        // 新闻区在 detail 区（鼠标不在侧栏），必须放在 isPointerInSidebar 守卫之前；
        // 且菜单打开时回车已被上面的菜单状态机消费，不会冲突。
        if isMarketNewsActive(), code == KeyCode.up || code == KeyCode.down || code == KeyCode.returnKey {
            switch code {
            case KeyCode.up, KeyCode.down:
                guard let cb = onMarketNewsMove else { return event }
                diagnosticLog(code == KeyCode.up ? "news move up" : "news move down")
                cb(code == KeyCode.up ? -1 : 1)
                return nil
            case KeyCode.returnKey:
                guard let cb = onMarketNewsOpen else { return event }
                diagnosticLog("news open (Enter)")
                cb()
                return nil
            default:
                break
            }
        }

        // 方向键 / 左右键菜单：鼠标停在侧栏，或 `[` 已键盘锁定侧栏；且无文本控件抢焦点。
        guard isPointerInSidebar || isSidebarKeyboardActive else { return event }
        if let first = NSApp.keyWindow?.firstResponder, first is NSText {
            return event
        }
        switch code {
        case KeyCode.up, KeyCode.down:
            let codes = codesProvider()
            // v2.88：首次按键先把「离鼠标最近的行」（hover 行）高亮并激活，
            // 作为导航锚点；之后再按才逐行上/下移动。无 hover 时退回首行。
            if focusedCode == nil {
                let anchor = hoveredCodeProvider() ?? codes.first
                if let anchor {
                    focusedCode = anchor
                    onFocusChanged(anchor)
                    diagnosticLog("nav anchor=\(anchor)")
                }
                return nil
            }
            let delta = code == KeyCode.down ? 1 : -1
            if let next = WatchlistNav.move(from: focusedCode, codes: codes, delta: delta) {
                focusedCode = next
                onFocusChanged(next)
                diagnosticLog("nav move \(delta > 0 ? "down" : "up") -> \(next)")
            }
            return nil
        case KeyCode.right:
            openMenu()
            return nil
        case KeyCode.left:
            // 菜单未开时左键无动作（v2.89：左键语义 = 收起菜单，已在状态机处理打开态）。
            return nil
        default:
            return event
        }
    }
}

/// 诊断日志追加（文件级函数，避免实例/动态 Self 捕获）。
private func sidebarAppendLog(_ line: String) {
    let url = URL(fileURLWithPath: "/tmp/qt_keynav_debug.log")
    if let data = line.data(using: .utf8),
       let fh = FileHandle(forWritingAtPath: url.path) {
        fh.seekToEndOfFile(); fh.write(data); fh.closeFile()
    } else if let data = line.data(using: .utf8) {
        try? data.write(to: url)
    }
}
