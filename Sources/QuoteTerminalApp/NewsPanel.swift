import SwiftUI
import AppKit
import Core

/// v3.14：个股新闻区键盘导航控制器。
/// 与市场新闻区（MarketNewsKeyController）同一套「本地 NSEvent 监听 + 焦点状态」模型。
/// v3.13 按 2 列网格方向导航：↑↓ 同列换一行（±2），←→ 同行换一列（±1），
/// 边界无目标时保持原位（仍吞键，避免落到 K 线 / 侧栏）。首次按键以鼠标悬停项为锚点。
/// v3.14 输入模式互斥：方向键进入键盘模式后抑制鼠标悬浮覆盖层；只有鼠标再次
/// 有意移动（位移 > 6pt）才退出键盘模式、清除键盘焦点并恢复鼠标交互。
/// 嵌入式守卫：只有鼠标停在新闻面板内才接管方向键/回车；Esc 原样放行给全局状态机。
final class StockNewsKeyController: ObservableObject {
    @Published var focusedID: String? = nil
    /// 回车请求打开的 id；面板 onChange 后调用 onSelect 并清空。
    @Published var openRequestID: String? = nil
    /// v3.14：键盘模式标记。为 true 时 cell 的鼠标悬浮覆盖层不再显示，
    /// 只有焦点项的高亮/放大覆盖层可见；鼠标再次移动后退出。
    @Published var keyboardMode = false
    var items: [NewsItem] = []
    /// 鼠标是否在新闻面板内（由 NewsPanel.onHover 维护）。
    var isPointerInside = false
    /// v3.13：鼠标悬停的新闻 id，作为首次按键的导航锚点（起点符合视觉位置）。
    var hoveredID: String? = nil
    private var monitor: Any?
    /// v3.14：鼠标移动监听，用于退出键盘模式。
    private var mouseMonitor: Any?
    /// v3.14：进入键盘模式时的鼠标位置，过滤微小抖动（>6pt 才算有意移动）。
    private var keyboardAnchorPoint: CGPoint? = nil

    private enum Direction: String {
        case up, down, left, right
    }

    func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            // 与市场新闻不同：本面板嵌在 K 线工作区里，只在鼠标停留新闻区时接管。
            // 这样移到图表/侧栏后，方向键立刻还给十字光标与自选股导航。
            guard self.isPointerInside, !self.items.isEmpty else { return event }
            let code = event.keyCode
            // 123=← 124=→ 126=↑ 125=↓ 36=Return（虚拟键码，与 SidebarKeyNav.KeyCode 一致）
            let direction: Direction?
            switch code {
            case 126: direction = .up
            case 125: direction = .down
            case 123: direction = .left
            case 124: direction = .right
            default:  direction = nil
            }
            if let direction {
                // v3.14：键盘跳转开始 → 抑制鼠标悬浮，只保留焦点项高亮。
                self.enterKeyboardMode()
                self.move(direction)
                return nil  // 吞掉；即使边界无目标，也不让事件落到 K 线 / 侧栏
            }
            if code == 36 {
                let item = self.items.first { $0.id == self.focusedID }
                    ?? self.items.first { $0.id == self.hoveredID }
                    ?? self.items[0]
                self.focusedID = item.id
                self.openRequestID = item.id
                Self.diag("open (Enter) -> \(item.id)")
                return nil
            }
            return event
        }
        // v3.14：鼠标再次有意移动 → 退出键盘模式，恢复鼠标悬浮交互。
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
            guard let self, self.keyboardMode, let anchor = self.keyboardAnchorPoint else { return event }
            let p = NSEvent.mouseLocation
            let dx = p.x - anchor.x, dy = p.y - anchor.y
            guard dx * dx + dy * dy > 36 else { return event } // 6pt 阈值：忽略手抖，只认有意移动
            self.exitKeyboardMode()
            return event
        }
    }

    /// v3.14：进入键盘模式，记录当时鼠标位置作为「是否重新移动」的判据。
    private func enterKeyboardMode() {
        guard !keyboardMode else { return }
        keyboardMode = true
        keyboardAnchorPoint = NSEvent.mouseLocation
        Self.diag("keyboard mode ON (mouse hover suppressed)")
    }

    /// v3.14：退出键盘模式——清掉键盘焦点，让鼠标悬浮覆盖层重新可见。
    func exitKeyboardMode() {
        guard keyboardMode else { return }
        keyboardMode = false
        keyboardAnchorPoint = nil
        focusedID = nil
        Self.diag("keyboard mode OFF (mouse resumed)")
    }

    /// 2 列网格方向导航：↑↓ 同列换一行（±2），←→ 同行换一列（±1）；
    /// 越界或已在该方向边界列时保持原位，不绕行、不斜跳。
    private func move(_ direction: Direction) {
        // 首次按键以鼠标悬停项为起点（无则首项）并立即按方向跳一格——
        // hover 哪条就从哪条出发，每次按键都有可见的方向反馈。
        let current: Int
        if let fid = focusedID, let idx = items.firstIndex(where: { $0.id == fid }) {
            current = idx
        } else {
            let anchorID = hoveredID ?? items[0].id
            current = items.firstIndex(where: { $0.id == anchorID }) ?? 0
            focusedID = items[current].id
            Self.diag("anchor \(direction.rawValue) at \(items[current].id)")
        }
        let count = items.count
        let target: Int? = {
            switch direction {
            case .up:    return current >= 2 ? current - 2 : nil
            case .down:  return current + 2 < count ? current + 2 : nil
            case .left:  return current % 2 == 1 ? current - 1 : nil
            case .right: return current % 2 == 0 && current + 1 < count ? current + 1 : nil
            }
        }()
        guard let target else {
            Self.diag("move \(direction.rawValue) blocked at \(current)")
            return
        }
        focusedID = items[target].id
        Self.diag("move \(direction.rawValue) -> \(items[target].id) [\(current)->\(target)]")
    }

    func uninstall() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        monitor = nil
        mouseMonitor = nil
        focusedID = nil
        hoveredID = nil
        keyboardMode = false
        keyboardAnchorPoint = nil
        isPointerInside = false
    }

    /// 诊断日志：与全局键盘状态机共用 /tmp/qt_keynav_debug.log，前缀 stocknews 便于区分。
    static func diag(_ msg: String) {
        let ts = ISO8601DateFormatter().string(from: Date())
        let first = NSApp.keyWindow?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        let line = "\(ts) stocknews \(msg) first=\(first)\n"
        guard let data = line.data(using: .utf8) else { return }
        let url = URL(fileURLWithPath: "/tmp/qt_keynav_debug.log")
        if let fh = try? FileHandle(forWritingTo: url) {
            fh.seekToEndOfFile(); try? fh.write(contentsOf: data); try? fh.close()
        } else {
            try? data.write(to: url)
        }
    }

    deinit { uninstall() }
}

// MARK: - 新闻面板：在图表下方分割出的相关新闻区（5 行 2 列）
/// v3.14：与市场新闻区对齐的键盘 + 鼠标交互，按 2 列网格优化方向语义——
/// - ↑/↓ 同列换一行、←/→ 同行换一列（含左侧强调条 + 淡底高亮），滚动自动跟随；
/// - 首次按键以鼠标悬停项为锚点，边界方向不绕行；Enter 打开正文（复用 onSelect → 原生阅读窗口）；
/// - 鼠标悬浮 / 键盘焦点命中时叠加只放大标题的覆盖层，不改变行高；
/// - v3.14 输入模式互斥：键盘跳转期间抑制鼠标悬浮覆盖层；鼠标再次有意移动（>6pt）
///   才退出键盘模式、清除键盘焦点并恢复悬浮交互；
/// - 鼠标离开面板立即清除焦点，方向键交还 K 线 / 侧栏。
struct NewsPanel: View {
    let items: [NewsItem]
    let onSelect: (NewsItem) -> Void
    @Binding var collapsed: Bool

    /// v3.12：面板自身的键盘导航（独立本地监听，与市场新闻同一模型）。
    @StateObject private var keyController = StockNewsKeyController()
    /// v3.12：鼠标悬浮的新闻 id，驱动放大覆盖层。
    @State private var hoveredNewsID: String? = nil
    @Environment(\.colorScheme) private var colorScheme

    private var columns: [GridItem] {
        [GridItem(.flexible(minimum: 0), spacing: 8),
         GridItem(.flexible(minimum: 0), spacing: 8)]
    }

    var body: some View {
        VStack(spacing: 0) {
            // 标题栏
            HStack(spacing: 6) {
                Image(systemName: "newspaper")
                    .font(.system(size: 12))
                Text(L10n.t("相关新闻"))
                    .font(.system(size: 14, weight: .semibold))
                Text(L10n.t("腾讯证券 · 最新 %@ 条", String(describing: (items.count))))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                // v3.30：折叠热区修正。原来只有 11pt 的 chevron 可点，
                // SwiftUI plain button 的实际热区与图形错位，点在箭头常常无效。
                // 现在把「方向提示 + chevron」整块包进 Button，整条右侧区域都能触发折叠。
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { collapsed.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Text(L10n.t("↑↓ 换行 · ←→ 换列 · Enter 打开"))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                        Image(systemName: collapsed ? "chevron.up" : "chevron.down")
                            .font(.system(size: 12, weight: .semibold))
                            .frame(width: 14, alignment: .center)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .frame(height: 30)
                .padding(.leading, 8)
                .help(collapsed ? L10n.t("展开新闻") : L10n.t("收起新闻"))
            }
            .padding(.horizontal, 12)
            .frame(height: 30)

            if !collapsed {
                Divider()
                if items.isEmpty {
                    VStack(spacing: 4) {
                        Image(systemName: "tray")
                            .font(.system(size: 18)).foregroundStyle(.secondary)
                        Text(L10n.t("暂无相关新闻"))
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    // 5 行 2 列：LazyVGrid 两列按行排列，10 条正好 5 行。
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVGrid(columns: columns, alignment: .leading, spacing: 4) {
                                ForEach(items) { item in
                                    newsCell(item)
                                        .id(item.id) // v3.12：键盘滚动定位锚点
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                        }
                        // v3.12：焦点变化时把高亮项滚入可视区（anchor 保持原位减少跳动）。
                        .onChange(of: keyController.focusedID) { fid in
                            guard let fid else { return }
                            withAnimation(.easeOut(duration: 0.15)) {
                                proxy.scrollTo(fid, anchor: nil)
                            }
                        }
                    }
                }
            }
        }
        .frame(height: collapsed ? 30 : 196)
        .onAppear {
            keyController.items = items
            keyController.install()
        }
        .onDisappear {
            keyController.uninstall()
            hoveredNewsID = nil
        }
        // 新闻就绪即在后台逐条渲染 SPA 并提取正文「本地优化版」快照，
        // 用户浏览行情时缓存已就位，点击标题直接本地秒开（零网络、无 6.2MB 开销）。
        // v3.12：同时把最新条目同步给键盘控制器，切标的后旧焦点不再错位。
        .onChange(of: items) { newItems in
            keyController.items = newItems
            if let fid = keyController.focusedID,
               !newItems.contains(where: { $0.id == fid }) {
                keyController.focusedID = nil
            }
            if let hid = keyController.hoveredID,
               !newItems.contains(where: { $0.id == hid }) {
                keyController.hoveredID = nil
                hoveredNewsID = nil
            }
            NewsArticleCache.shared.prewarm(items: newItems)
        }
        // v3.12：控制器回车请求 → 复用原有 onSelect 打开正文。
        .onChange(of: keyController.openRequestID) { reqID in
            guard let reqID, let item = items.first(where: { $0.id == reqID }) else { return }
            onSelect(item)
            keyController.openRequestID = nil
        }
        // v3.12：嵌入式守卫——仅鼠标停留新闻面板时接管方向键；离开即清焦点，
        // 让上下键立即回到 K 线十字光标 / 侧栏自选股导航。
        .onHover { inside in
            keyController.isPointerInside = inside
            if !inside {
                // v3.14：离开面板即结束键盘模式，回到纯鼠标交互。
                keyController.exitKeyboardMode()
                keyController.hoveredID = nil
                hoveredNewsID = nil
            }
        }
        // v3.28：恢复新闻区浅色半透明质感灰底，与 header 玻璃层同材质；
        // 焦点/悬浮覆盖层仍叠在底色之上，不影响键盘与鼠标高亮。
        .background(.regularMaterial)
    }

    private func newsCell(_ item: NewsItem) -> some View {
        let isFocused = keyController.focusedID == item.id
        let isHover = hoveredNewsID == item.id
        return Button {
            keyController.focusedID = item.id
            onSelect(item)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                // 底层标题维持 13pt —— 行高由此决定，保持紧凑的两列网格。
                Text(item.title)
                    .font(.system(size: 13))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .multilineTextAlignment(.leading)
                    .foregroundStyle(.primary)
                HStack(spacing: 4) {
                    Text(item.time)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    if !item.src.isEmpty {
                        Text("·")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                        Text(item.src)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
            // v3.12：键盘焦点高亮——左侧强调条 + 淡底，鼠标 hover 不抢焦点态。
            .background(
                HStack(spacing: 0) {
                    if isFocused {
                        Rectangle().fill(Color.accentColor).frame(width: 3)
                    }
                    if isFocused {
                        Color.accentColor.opacity(0.12)
                    }
                }
            )
            // v3.12：悬浮/焦点放大覆盖层，与市场新闻同一套动效。
            // overlay 不参与父视图布局 → 15pt 标题不影响 13pt 底层决定的行高；
            // allowsHitTesting(false) 保证点击与键盘导航不被遮挡。
            // 两列格宽度有限，这里 lineLimit(1)，避免放大标题溢出到相邻格。
            .overlay {
                // v3.14：键盘跳转期间抑制鼠标悬浮覆盖层，避免鼠标停在哪条就永远放大哪条；
                // 焦点项的覆盖层照常显示。鼠标再次移动后会退出键盘模式，悬浮效果恢复。
                if isFocused || (isHover && !keyController.keyboardMode) {
                    ZStack(alignment: .leading) {
                        Color(nsColor: .windowBackgroundColor).opacity(0.86)
                        Color.accentColor.opacity(colorScheme == .dark ? 0.22 : 0.12)
                        Rectangle()
                            .fill(Color.accentColor)
                            .frame(width: 3)
                        HStack(alignment: .top, spacing: 8) {
                            Text(item.title)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(Color.primary)
                                .lineLimit(1)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
            .onHover { hovering in
                if hovering {
                    hoveredNewsID = item.id
                    keyController.hoveredID = item.id
                } else if hoveredNewsID == item.id {
                    hoveredNewsID = nil
                    keyController.hoveredID = nil
                }
            }
            .animation(.easeOut(duration: 0.16), value: isHover || isFocused)
        }
        .buttonStyle(.plain)
        .help(item.title)
    }
}

// MARK: - 阅读窗口已迁移至原生 NewsReaderWindowController（NewsReaderWindow.swift）
// v2.39 起不再用 WKWebView sheet：点击标题直接开原生 NSTextView 窗口，
// 消除常驻 WebContent 进程（约 30–80MB）。后台正文预提取仍由 NewsArticleCache 完成。
