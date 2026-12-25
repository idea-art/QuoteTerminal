import SwiftUI
import AppKit
import Core

/// v3.11：市场新闻键盘导航控制器。
/// 独立的 NSEvent 本地监听随面板存活安装/卸载，直接持有焦点状态——不再依赖
/// SidebarKeyNav 的 onMarketNewsMove 跨组件回调（该回调在 onAppear 注册、struct 值捕获、
/// onDisappear 清空，任一环节时序错位都会让上下键静默失效）。
/// 只吞掉 ↑/↓/Enter，其余键（含 Esc）原样放行给全局状态机。
final class MarketNewsKeyController: ObservableObject {
    @Published var focusedID: String? = nil
    /// 回车请求打开的 id；面板 onChange 后调用 openArticle 并清空。用 id 传递避免依赖 Equatable。
    @Published var openRequestID: String? = nil
    /// v3.17：键盘模式标记。为 true 时抑制鼠标悬浮覆盖层，只有焦点项保留高亮；
    /// 与个股新闻（StockNewsKeyController）同一套互斥模型。
    @Published var keyboardMode = false
    var items: [NewsItem] = []
    private var monitor: Any?
    /// v3.17：鼠标移动监听，用于退出键盘模式。
    private var mouseMonitor: Any?
    /// v3.17：进入键盘模式时的鼠标位置，过滤微小抖动（>6pt 才算有意移动）。
    private var keyboardAnchorPoint: CGPoint? = nil

    func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self else { return event }
            // 与 Esc 一致：不受 NSText 焦点守卫——从 CLI 按 N 切到新闻页时，
            // CLI 输入框可能仍是 firstResponder，上下键仍须驱动新闻高亮。
            let code = event.keyCode
            // 126=↑ 125=↓ 36=Return（虚拟键码，与 SidebarKeyNav.KeyCode 一致）
            if code == 126 || code == 125 {
                guard !self.items.isEmpty else { return event }
                // v3.17：键盘跳转开始 → 抑制鼠标悬浮，只保留焦点项高亮。
                self.enterKeyboardMode()
                let delta = code == 126 ? -1 : 1
                let next: String
                if self.focusedID == nil {
                    next = self.items.first?.id ?? ""
                } else if let cur = self.items.firstIndex(where: { $0.id == self.focusedID }) {
                    let i = max(0, min(self.items.count - 1, cur + delta))
                    next = self.items[i].id
                } else {
                    next = self.items.first?.id ?? ""
                }
                self.focusedID = next
                Self.diag("news move \(delta > 0 ? "down" : "up") -> \(next)")
                return nil  // 吞掉，避免落到侧栏导航
            }
            if code == 36 {
                guard !self.items.isEmpty else { return event }
                let item = self.items.first { $0.id == self.focusedID } ?? self.items[0]
                self.focusedID = item.id
                self.openRequestID = item.id
                Self.diag("news open (Enter) -> \(item.id)")
                return nil
            }
            return event
        }
        // v3.17：鼠标再次有意移动 → 退出键盘模式，恢复鼠标悬浮交互。
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
            guard let self, self.keyboardMode, let anchor = self.keyboardAnchorPoint else { return event }
            let p = NSEvent.mouseLocation
            let dx = p.x - anchor.x, dy = p.y - anchor.y
            guard dx * dx + dy * dy > 36 else { return event } // 6pt 阈值：忽略手抖
            self.exitKeyboardMode()
            return event
        }
    }

    /// v3.17：进入键盘模式，记录当时鼠标位置作为「是否重新移动」的判据。
    private func enterKeyboardMode() {
        guard !keyboardMode else { return }
        keyboardMode = true
        keyboardAnchorPoint = NSEvent.mouseLocation
        Self.diag("news keyboard mode ON (mouse hover suppressed)")
    }

    /// v3.17：退出键盘模式——清掉键盘焦点，让鼠标悬浮覆盖层重新可见。
    func exitKeyboardMode() {
        guard keyboardMode else { return }
        keyboardMode = false
        keyboardAnchorPoint = nil
        focusedID = nil
        Self.diag("news keyboard mode OFF (mouse resumed)")
    }

    func uninstall() {
        if let m = monitor { NSEvent.removeMonitor(m) }
        if let m = mouseMonitor { NSEvent.removeMonitor(m) }
        monitor = nil
        mouseMonitor = nil
        focusedID = nil
        keyboardMode = false
        keyboardAnchorPoint = nil
    }

    /// 诊断日志：与全局键盘状态机共用 /tmp/qt_keynav_debug.log。
    static func diag(_ msg: String) {
        let ts = ISO8601DateFormatter().string(from: Date())
        let line = "\(ts) \(msg) first=\(NSApp.keyWindow?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil")\n"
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

// MARK: - 市场新闻面板：以标签页覆盖 K线工作区，列出 MSN 财经最多 20 条市场新闻。
// 点击标题 → 正文来自 MSN Document API（纯 JSON，无 WKWebView）→ 写入 NewsArticleCache
// 快照 → 复用 NewsReaderWindowManager 原生 NSTextView 窗口，与个股新闻同一套排版。
struct MarketNewsPanel: View {
    /// 点击「行情」标签返回 K线工作区（可选；独立使用时为 nil）。
    var onBackToChart: (() -> Void)? = nil
    /// v2.93：统一键盘监听（由 ContentView 注入），用于上下键高亮 + 回车打开。
    var keyNav: SidebarKeyNav? = nil
    @State private var items: [NewsItem] = []
    @State private var loading = false
    @State private var status = ""
    @State private var openedID: String? = nil
    /// v3.11：键盘导航控制器（独立本地监听 + 焦点状态），替代脆弱的全局回调链。
    @StateObject private var keyController = MarketNewsKeyController()
    /// v2.94：鼠标悬停的新闻 id，用于悬浮放大覆盖层（与左侧自选股同一套动效）。
    @State private var hoveredNewsID: String? = nil
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            // 标签栏：行情 / 市场新闻（当前），与 K线工作区互斥切换
            HStack(spacing: 0) {
                if let onBackToChart {
                    Button(action: onBackToChart) {
                        HStack(spacing: 4) {
                            Image(systemName: "chart.candlestick")
                                .font(.system(size: 12))
                            Text(L10n.t("行情"))
                                .font(.system(size: 12))
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 12)
                        .frame(height: 30)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(L10n.t("返回 K线行情"))
                }
                HStack(spacing: 4) {
                    Image(systemName: "newspaper.fill")
                        .font(.system(size: 12))
                    Text(L10n.t("市场新闻"))
                        .font(.system(size: 12, weight: .semibold))
                }
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 12)
                .frame(height: 30)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(Color.accentColor).frame(height: 2)
                }
                Spacer()
                Text(L10n.t("MSN 财经 · %@ 条", String(describing: (items.count))))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                if loading {
                    ProgressView().controlSize(.small).padding(.leading, 8)
                }
                Button {
                    load(force: true)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12))
                }
                .buttonStyle(.plain)
                .help(L10n.t("刷新市场新闻"))
                .padding(.horizontal, 12)
            }
            .frame(height: 32)

            Divider()

            if items.isEmpty && !loading {
                VStack(spacing: 10) {
                    Image(systemName: status.isEmpty ? "tray" : "wifi.exclamationmark")
                        .font(.system(size: 30)).foregroundStyle(.secondary)
                    Text(status.isEmpty ? L10n.t("暂无市场新闻") : status)
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 360)
                    if !status.isEmpty {
                        Button(L10n.t("重试")) { load(force: true) }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(items) { item in
                                marketRow(item)
                                    .id(item.id) // v2.93：键盘滚动定位锚点
                                Divider().padding(.leading, 14)
                            }
                        }
                    }
                    // v2.93：焦点变化时把高亮行滚入可视区（anchor 保持原位减少跳动）。
                    .onChange(of: keyController.focusedID) { fid in
                        guard let fid else { return }
                        withAnimation(.easeOut(duration: 0.15)) {
                            proxy.scrollTo(fid, anchor: nil)
                        }
                    }
                }
            }

            // 底部状态条
            HStack {
                Text(status).font(.system(size: 10)).foregroundStyle(.secondary)
                Spacer()
                Text(L10n.t("↑↓ 选中 · Enter 打开 · 最多 20 条"))
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .frame(height: 24)
        }
        .onAppear {
            load(force: false)
            // v3.11：安装面板自身的键盘监听（不再依赖全局回调注册时序）。
            keyController.items = items
            keyController.install()
        }
        .onDisappear {
            keyController.uninstall()
        }
        // 新闻列表加载完成后同步给控制器，确保上下键有可导航的条目。
        .onChange(of: items) { newItems in
            keyController.items = newItems
        }
        // 控制器回车请求 → 打开对应正文（用 id 传递，避免 Equatable 依赖）。
        .onChange(of: keyController.openRequestID) { reqID in
            guard let reqID, let item = items.first(where: { $0.id == reqID }) else { return }
            openArticle(item)
            keyController.openRequestID = nil
        }
        // v3.28：恢复市场新闻页浅色半透明质感灰底，与个股新闻/header 同材质。
        .background(.regularMaterial)
    }

    private func marketRow(_ item: NewsItem) -> some View {
        let isOpen = openedID == item.id
        let isFocused = keyController.focusedID == item.id
        let isHover = hoveredNewsID == item.id
        return Button {
            keyController.focusedID = item.id
            openArticle(item)
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: isOpen ? "newspaper.fill" : "newspaper")
                    .font(.system(size: 13))
                    .foregroundStyle(isOpen ? Color.accentColor : Color.secondary)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 3) {
                    // 底层标题维持 13pt —— 行高由此决定，保持紧凑。
                    Text(item.title)
                        .font(.system(size: 13))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    HStack(spacing: 5) {
                        Text(item.src).foregroundStyle(Color.accentColor)
                        Text("·")
                        Text(item.time)
                        Text("·")
                        Text(relativeTime(item.time))
                    }
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 11)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
            // v2.93：键盘焦点高亮——左侧强调条 + 淡底，鼠标 hover 时不抢焦点态。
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
            // v2.94：悬浮放大覆盖层（与左侧自选股同一套动效）。
            // 覆盖层用 overlay 绘制，不参与父视图布局，因此标题放大不影响行高；
            // allowsHitTesting(false) 保证点击/键盘导航交互不被遮挡。
            .overlay {
                // v3.17：键盘跳转期间抑制鼠标悬浮覆盖层（与个股新闻一致），
                // 焦点项照常放大；鼠标有意移动后退出键盘模式，悬浮效果恢复。
                if isFocused || (isHover && !keyController.keyboardMode) {
                    ZStack(alignment: .leading) {
                        Color(nsColor: .windowBackgroundColor).opacity(0.86)
                        Color.accentColor.opacity(colorScheme == .dark ? 0.22 : 0.12)
                        Rectangle()
                            .fill(Color.accentColor)
                            .frame(width: 3)
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: isOpen ? "newspaper.fill" : "newspaper")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 18)
                            // v2.95：悬浮覆盖层只放大标题，不再显示来源与时间，
                            // 避免与底层行信息重复、视觉更聚焦。
                            Text(item.title)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(Color.primary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
            .onHover { hovering in
                if hovering { hoveredNewsID = item.id }
                else if hoveredNewsID == item.id { hoveredNewsID = nil }
            }
            .animation(.easeOut(duration: 0.16), value: isHover || isFocused)
        }
        .buttonStyle(.plain)
        .help(item.title)
    }

    /// "11-21 07:26" → "刚刚/xx分钟前/xx小时前/11-21"，纯展示用。
    private func relativeTime(_ s: String) -> String {
        let parts = s.split(separator: " ")
        guard parts.count == 2,
              let dt = Self.parseDisplayDate(String(parts[0]), String(parts[1])) else { return s }
        let secs = Date().timeIntervalSince(dt)
        if secs < 0 { return s }
        if secs < 60 { return L10n.t("刚刚") }
        if secs < 3600 { return L10n.t("%@分钟前", String(describing: (Int(secs / 60)))) }
        if secs < 86400 { return L10n.t("%@小时前", String(describing: (Int(secs / 3600)))) }
        return String(parts[0])
    }

    private static func parseDisplayDate(_ d: String, _ t: String) -> Date? {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        f.locale = Locale(identifier: "en_US_POSIX")
        // 补齐年份：用当前年；若解析结果在未来超过 1 天，视为去年。
        let now = Date()
        let cal = Calendar(identifier: .gregorian)
        let year = cal.component(.year, from: now)
        guard let date = f.date(from: "\(d) \(t)") else { return nil }
        var comps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        comps.year = year
        return cal.date(from: comps)
    }

    // MARK: - 加载

    private func load(force: Bool) {
        if !force, let cached = MarketNewsLoader.shared.cached() {
            items = cached
            status = L10n.t("离线缓存 · %@ 条 · 正在更新…", String(describing: (cached.count)))
        } else if items.isEmpty {
            loading = true
            status = L10n.t("正在连接 MSN 财经…")
        }
        MarketNewsLoader.shared.refresh { fresh in
            loading = false
            if let fresh, !fresh.isEmpty {
                items = fresh
                status = L10n.t("MSN 财经 · 更新于 %@", String(describing: (Self.nowString())))
            } else if items.isEmpty {
                status = L10n.t("加载失败：无法连接 MSN 财经，请检查网络后点刷新")
            } else {
                status = L10n.t("更新失败，显示上次缓存 · %@", String(describing: (Self.nowString())))
            }
        }
    }

    private static func nowString() -> String {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f.string(from: Date())
    }

    // MARK: - 打开正文（复用个股新闻的原生阅读窗口）

    private func openArticle(_ item: NewsItem) {
        openedID = item.id
        MarketNewsOpener.shared.open(item: item) { ok in
            if !ok {
                status = L10n.t("「%@」正文暂时不可用，可点工具栏浏览器按钮查看原文", String(describing: (item.title)))
            }
        }
    }
}

/// 市场新闻正文打开器：把 MSN Document API 的 JSON 正文写成 NewsArticleCache 快照，
/// 然后交给与个股新闻相同的 NewsReaderWindowManager 原生窗口渲染（零 WebKit）。
final class MarketNewsOpener {
    static let shared = MarketNewsOpener()
    private let queue = DispatchQueue(label: "QuoteTerminal.marketNewsOpen", qos: .userInitiated)

    func open(item: NewsItem, completion: @escaping (Bool) -> Void) {
        let cache = NewsArticleCache.shared
        if cache.hasSnapshot(for: item.id) {
            DispatchQueue.main.async {
                NewsReaderWindowManager.shared.open(item: item)
                completion(true)
            }
            return
        }
        queue.async {
            guard let doc = MarketNewsLoader.shared.loadDocumentSync(id: item.id) else {
                DispatchQueue.main.async { completion(false) }
                return
            }
            let title = doc.title.isEmpty ? item.title : doc.title
            let html = MarketNews.snapshotHTML(title: title, source: item.src,
                                               time: item.time, bodyHTML: doc.body)
            cache.storeSnapshot(html, for: item.id)
            DispatchQueue.main.async {
                NewsReaderWindowManager.shared.open(item: item)
                completion(true)
            }
        }
    }
}
