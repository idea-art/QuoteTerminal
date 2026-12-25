import Core
import SwiftUI
import Combine
import AppKit

struct ContentView: View {
    // v2.56：改用进程级单例。原先的 @StateObject 会在视图重建时重新求值初始化式，
    // 一旦产生多个实例，每个实例都会注册一个目录级文件监听器，
    // 同一次 bridge.json 写入将被并发解码多次（实测 3 次 → 内存峰值 470MB）。
    @ObservedObject private var store = BridgeStore.shared
    @ObservedObject private var l10n = L10n.shared
    @Environment(\.colorScheme) private var colorScheme
    // v2.61：QT_SELECT_CODE 诊断开关——启动时强制选中指定代码（如 sh688479），
    // 用于验证新加入标的在非交易日的行情/K线加载。不影响正常运行（默认 hk00700）。
    @State private var selected: String = ProcessInfo.processInfo.environment["QT_SELECT_CODE"] ?? "hk00700"
    @State private var mode: ChartMode = .kline
    @State private var period: BarPeriod = .day
    // v3.43：K线复权档位（前复权/后复权/除权），真相源 bridge/.kline_mode。
    @State private var klineMode: KlineAdjustMode = .qfq
    @State private var klineModeBusy = false
    @State private var viewport = ChartViewport()
    @State private var showCrosshair = false
    // 添加自选股弹窗（模糊查询）
    @State private var showAddSheet = false
    @State private var query = ""
    @State private var hoverIndex: Int? = nil
    // v2.79：自选行悬浮放大覆盖层（当前悬浮标的 code）
    @State private var hoveredWatchCode: String? = nil
    // v2.80：侧栏键盘导航（鼠标停留侧栏时方向键逐行移动 / 左右键呼出菜单）
    @StateObject private var keyNav = SidebarKeyNav()
    // v2.88：键盘导航滚动窗口顶部行 code（焦点触底/触顶时整组滚动 5 行）。
    @State private var sidebarScrollTopCode: String? = nil
    // v2.88：侧栏可见行数估算值，由 GeometryReader 按视口高度/行高动态更新。
    @State private var sidebarVisibleRows: Int = 12
    // v3.00：`]` 激活 K 线时递增，ChartView 据此让图表取得键盘焦点。
    @State private var chartActivateToken: Int = 0
    // v2.89：每行在窗口坐标系中的位置（左上原点，y 向下），供键盘右键菜单锚定到焦点行。
    @State private var rowFrames: [String: CGRect] = [:]
    // 联网候选（腾讯 smartbox，覆盖新股/冷门股）+ 防抖搜索任务
    @State private var remoteCandidates: [StockCandidate] = []
    @State private var searchTask: Task<Void, Never>? = nil
    // 新闻区（标题点击打开 NewsReaderWindowManager 原生窗口）
    @State private var newsCollapsed = false
    // 外部网页解析失败提示
    @State private var webError: String? = nil
    // v3.49：当前选中自选股是否已有笔记（驱动 K 线左上角笔记本图标状态）
    @State private var hasCurrentNote = false
    // v3.50：笔记保存后自增，驱动左侧自选股名字后的「已有笔记」高亮图标刷新
    @State private var noteRevision = 0
    // K线副图折叠状态（仅 K线模式有效；持仓区仅港股通个股显示）
    @State private var showVolume = true
    @State private var showHolding = true
    // v2.55 指标副图：nil = 不显示；非 nil = 该指标副图常驻主图下方
    // 初始值：环境变量 QT_DEFAULT_INDICATOR > 上次选择（持久化） > 无
    // v2.59：默认折叠。指标属辅助工具、平时看得少；展开的折叠条挤占主图高度，
    // 改为与成交额/持仓一致的底部停靠条，紧贴新闻列表上方，需要时再点开。
    @State private var indicator: IndicatorKind? = IndicatorKind.initialSelection()
    @State private var showIndicator = false
    // 侧边栏分组标题 hover 态（用于悬浮时呈现「可点击」按钮形态）
    @State private var hoveredGroup: WatchGroup? = nil
    // v2.43 工作区标签：K线行情 / 市场新闻（右上角报纸图标常驻，单一界面无新建 tab）
    // v3.28：QT_WORKSPACE=marketNews 为诊断/截图入口，正常启动不受影响。
    @State private var workspaceTab: WorkspaceTab = {
        if ProcessInfo.processInfo.environment["QT_WORKSPACE"] == "marketNews" { return .marketNews }
        return UserDefaults.standard.bool(forKey: "openCliOnLaunch") ? .cli : .chart
    }()
    // v2.63 新股秒开：正在显示预填充基线的标的（真实 K 线到位后自动清除角标）
    @State private var prefillCode: String? = nil
    /// 防重入标记（避免 onAppear 多次触发对同一标的重复抓价）。进程级，视图重建不丢。
    private static var prefillInFlight = Set<String>()

    enum ChartMode: String, CaseIterable, Identifiable {
        case kline = "K线"
        case minute = "分时"
        var id: String { rawValue }
    }

    enum WorkspaceTab: String {
        case chart = "行情"
        case marketNews = "市场新闻"
        case cli = "命令行"
    }

    /// 当前主题调色板（随系统深浅色切换）
    private var palette: ChartPalette {
        colorScheme == .dark ? .dark : .light
    }

    /// 图表工作区配色（由绘图区底色推导，不依赖窗口 appearance）。
    private var workTheme: WorkTheme { WorkTheme(palette: palette) }

    /// 当前标的是否有港股通（南向）持仓数据 ⟺ 港股通个股。
    private var isStockConnect: Bool {
        !(store.bridge?.holdings[selected]?.isEmpty ?? true)
    }

    /// 图表垂直分区布局。分时模式只显示主图；K线模式按折叠状态与主图是否港股通决定。
    /// v2.55：新增指标副图带（紧贴主图下方，位于成交额区之上）。
    private var panelLayout: PanelLayout {
        if mode != .kline {
            return .compute(showVolume: false, showHolding: false, holdingAvailable: false)
        }
        return .compute(showVolume: showVolume, showHolding: showHolding,
                        holdingAvailable: isStockConnect,
                        indicatorAvailable: indicator != nil,
                        indicatorExpanded: showIndicator)
    }

    /// 当前指标序列（供几何层与 UI 层共用同一份计算结果；走 store 缓存避免悬停重算）。
    private var indicatorSeries: IndicatorSeries? {
        guard let kind = indicator else { return nil }
        return store.indicatorSeries(kind, code: selected, period: period)
    }

    var body: some View {
        let _ = l10n.resolved // 语言切换后即时重绘主界面
        // v2.90：菜单浮层挂在最外层，避免被侧栏/List 边界裁剪（此前菜单右半截消失）。
        return GeometryReader { windowGeo in
        NavigationSplitView {
            sidebar
        } detail: {
            detail
        }
        .overlay(alignment: .topLeading) {
            if keyNav.menuOpen, let code = keyNav.focusedCode {
                keyboardMenuOverlay(for: code,
                                    windowOrigin: windowGeo.frame(in: .global).origin,
                                    windowSize: windowGeo.size)
            }
        }
        .frame(minWidth: 1000, minHeight: 680)
        // v3.26：把原生标题栏改成统一灰底，消除 NavigationSplitView 左右材质台阶。
        // v3.34：workspaceTab 纳入输入，工作区切换后重新置底灰底 fill，防止图标被覆盖。
        .background(WindowAppearanceBridge(colorScheme: colorScheme,
                                           workspace: workspaceTab.rawValue))
        .toolbar {
            // v2.66：四个工具入口合并为可拖拽排序组，顺序持久化并在下次启动恢复。
            ToolbarItem(placement: .primaryAction) {
                DraggableToolbar(
                    isActive: { tool in
                        switch tool {
                        case .cli: return workspaceTab == .cli
                        case .marketNews: return workspaceTab == .marketNews
                        default: return false
                        }
                    },
                    action: { tool in
                        switch tool {
                        case .rank:
                            RankWindowManager.shared.open(store: store, keyNav: keyNav)
                        case .cli:
                            toggleCLI()
                        case .marketNews:
                            withAnimation(.easeInOut(duration: 0.15)) {
                                workspaceTab = workspaceTab == .marketNews ? .chart : .marketNews
                            }
                        case .help:
                            showHelpSheet = true
                        }
                    },
                    dark: colorScheme == .dark
                )
            }
        }
        .sheet(isPresented: $showHelpSheet) { helpSheet }
        .sheet(isPresented: $showAddSheet) { addWatchSheet }
        .alert(L10n.t("无法打开网页"), isPresented: Binding(
            get: { webError != nil },
            set: { if !$0 { webError = nil } }
        )) {
            Button(L10n.t("好"), role: .cancel) { webError = nil }
        } message: {
            Text(webError ?? "")
        }
        .onAppear {
            // v3.49：同步当前标的笔记状态，并监听笔记窗口关闭后的自动保存广播。
            hasCurrentNote = StockNotes.hasNote(for: selected)
            // v3.43：同步当前 K 线复权档位（文件真相源，切档后 App 重启仍保持）。
            loadKlineMode()
            // v2.80：安装侧栏键盘导航（方向键逐行移动 / 左右键呼出菜单）。
            setupSidebarKeyNav()
            // v2.55：自动化/演示入口 —— 启动时自动打开市场排行榜窗口（默认关闭）
            if UserDefaults.standard.bool(forKey: "openRankOnLaunch") {
                DispatchQueue.main.async {
                    RankWindowManager.shared.open(store: store, keyNav: keyNav)
                }
            }
            // v2.63 诊断入口：QT_PREFILL_CODE=<code> 启动时对该代码预填充，
            // 用于端到端验证新股秒开（模拟 addCandidate 的预填充路径）。正常运行不设此变量。
            if let diag = ProcessInfo.processInfo.environment["QT_PREFILL_CODE"], !diag.isEmpty {
                let c = SymbolSearch.normalize(diag)
                let nm = store.watchlist.first { $0.code == c }?.name
                startPrefill(code: c, name: nm)
            }
            // v2.75：启动后台增量补齐基本面缓存（只抓过期/缺失标的，股票才抓，大宗跳过）。
            // 延迟 3s 避开启动期行情补齐高峰，不阻塞 UI。
            let snapshot = store.watchlist
            Task.detached(priority: .utility) {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                let codes = snapshot.filter { StockAnalysisLink.statisticsURL(for: $0.code) != nil }
                                    .map { $0.code }
                await FundamentalsCache.shared.refreshStale(codes: codes)
            }
        }
        .onChange(of: selected) { _, newCode in
            hasCurrentNote = StockNotes.hasNote(for: newCode)
        }
        .onReceive(NotificationCenter.default.publisher(for: StockNotes.didChangeNotification)) { _ in
            hasCurrentNote = StockNotes.hasNote(for: selected)
            noteRevision += 1
        }
        } // v2.90: GeometryReader
        .id(l10n.resolved) // 语言切换时重建内容树（不影响 NSWindow 生命周期）
    }

    // MARK: - Sidebar
    private var sidebar: some View {
        GeometryReader { geo in
            ScrollViewReader { proxy in
                List {
                    ForEach(WatchGroup.grouped(store.watchlist), id: \.group) { section in
                        Section {
                            ForEach(section.items) { item in
                                watchRow(item)
                                    .id(item.code) // v2.88：供键盘导航 scrollTo 定位
                            }
                            .onDelete { offsets in
                                // 分组后 offset 是组内索引，按 code 精确删除，不用全局下标。
                                for i in offsets.sorted().reversed() where i < section.items.count {
                                    removeWatch(section.items[i].code)
                                }
                            }
                        } header: {
                            groupHeader(section.group, count: section.items.count)
                        }
                    }
                }
                .listStyle(.inset)
                // v2.88：可见行数用实测固定值（一屏约 12 行），比 GeometryReader 高度/
                // 行高估算稳定——geo 含 safeAreaInset 撑高会高估到 24 行导致永不滚动。
                .onAppear { sidebarVisibleRows = Self.sidebarVisibleRowsEstimate(viewportHeight: geo.size.height) }
                .onChange(of: geo.size.height) { newH in
                    sidebarVisibleRows = Self.sidebarVisibleRowsEstimate(viewportHeight: newH)
                }
                // v2.88：焦点变化时按滚动窗口决策滚到新顶部行（触底/触顶下移/上移 5 行）。
                .onChange(of: keyNav.focusedCode) { code in
                    guard let code else { return }
                    let codes = WatchlistNav.flattenedCodes(from: store.watchlist)
                    guard let fi = codes.firstIndex(of: code) else { return }
                    let curTop = sidebarScrollTopCode.flatMap { codes.firstIndex(of: $0) } ?? 0
                    let newTop = WatchlistNav.scrollWindowTop(
                        focusIndex: fi, windowTop: curTop,
                        visibleCount: sidebarVisibleRows, step: 5, total: codes.count)
                    Self.scrollDiag("focus=\(code) fi=\(fi) top=\(curTop) vis=\(sidebarVisibleRows) newTop=\(newTop) total=\(codes.count)")
                    if newTop != curTop, newTop < codes.count {
                        sidebarScrollTopCode = codes[newTop]
                        withAnimation(.easeOut(duration: 0.18)) {
                            proxy.scrollTo(codes[newTop], anchor: .top)
                        }
                    }
                }
                // v2.80：鼠标在侧栏内时接管方向键；离开时清除焦点高亮。
                // v3.00：`[` 键盘锁定侧栏后，鼠标离开不再清焦点。
                .onHover { inside in
                    keyNav.isPointerInSidebar = inside
                    if !inside && !keyNav.isSidebarKeyboardActive {
                        keyNav.focusedCode = nil
                        hoveredWatchCode = nil
                        sidebarScrollTopCode = nil
                    }
                }
                // v3.22：添加按钮 + 行情信息区固定在侧栏最上方，不随列表滚动。
                // 按 macOS HIG 收紧：按钮用标准 bordered/small 系统控件（系统强调色，不再自造
                // 黄色 plain 文字）；状态压成一行 secondary 小字；左边缘与列表组标题对齐；
                // 纵向从约 80pt 收到约 48pt，与列表行节奏协调。
                .safeAreaInset(edge: .top) {
                    // v3.26：标题栏统一灰底后，这里用系统材质做「操作区」玻璃层，
                    // 与上方标题栏同色系但多一层模糊/高光，形成功能区分且不产生台阶。
                    ZStack(alignment: .leading) {
                        // v3.29：与标题栏交换明度——深色模式下加白色overlay提亮，
                        // 浅色模式则压低，保持两区功能区分仍保留玻璃质感。
                        Rectangle()
                            .fill(.regularMaterial)
                            .overlay(Color.white.opacity(colorScheme == .dark ? 0.18 : 0.04))

                        // v3.29：只保留「添加自选股」按钮 + 市场交易状态两行；
                        // 原先第三行刷新时间戳（含错误提示）移除，避免信息拥挤。
                        // v3.27 对齐修正：
                        // ① 左边缘——v3.26 改成全宽玻璃 ZStack 后，safeAreaInset 内容起点
                        //    由约 29pt 变为 0pt；原 -22 偏移会把按钮推到窗口外被截断。
                        //    实测 `.inset` 列表行内容左缘约 17pt，padding(12) + offset(5)
                        //    正好落在该基线，令按钮/两行状态与「中国A股」组标题、股票名平齐。
                        // ② 高度——56pt 固定带内，两行内容用 spacing 4 / vertical padding 8
                        //    让上下留白与两行间距均匀；底边仍与右栏 Divider 齐平。
                        VStack(alignment: .leading, spacing: 4) {
                            // 第一行：强调按钮独占整行（与分组标题同为 Color.accentColor 高亮黄），
                            // 14pt 字号 + 强调按钮内边距需要完整侧栏宽度，不能被截断。
                            Button {
                                query = ""; hoverIndex = nil
                                showAddSheet = true
                            } label: {
                                Label(L10n.t("添加自选股"), systemImage: "plus.circle")
                                    .font(.system(size: 14, weight: .semibold))
                            }
                            // v3.23：用系统强调按钮 + tint(accentColor)，颜色与分组标题同源
                            // （用户系统 accent 为高亮黄）；字号较之前大两号，突出主操作。
                            .buttonStyle(.borderedProminent)
                            .tint(Color.accentColor)
                            .controlSize(.small)
                            // v3.24：悬浮显示系统原生 tooltip，带上快捷键（与操作说明文案一致）。
                            .help(L10n.t("呼出添加自选股窗口（快捷键 =）"))

                            // 第二行：各市场交易状态，独占整行完整显示。
                            Text(store.bridge?.market_status ?? L10n.t("连接中…"))
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        // v3.29：上下各 8pt 留白，配合 4pt 行距，在 56pt 玻璃带里视觉居中。
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .offset(x: 5)
                    }
                    // 固定高度避免 Rectangle 参与 ZStack 的测量把 header 撑高；
                    // maxWidth 保证玻璃层铺满侧栏整宽，内容按 v3.27 的 +5 基线偏移。
                    .frame(height: 56)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .overlay(alignment: .bottom) {
                        Divider().opacity(0.35)
                    }
                }
            }
        }
        .frame(minWidth: 250)
    }

    /// v2.90：键盘右键菜单浮层。逐项列出命令，当前选中项高亮，点击即执行。
    /// 挂在窗口最外层 overlay（不受侧栏/List 裁剪），锚定焦点行右缘，空间不足时向左翻转。
    private func keyboardMenuOverlay(for code: String, windowOrigin: CGPoint, windowSize: CGSize) -> some View {
        let row = rowFrames[code] ?? .zero
        // rowFrames 与 windowGeo 同为 .global 坐标，相减得到窗口内坐标。
        let anchorX = row.maxX - windowOrigin.x
        let anchorY = row.midY - windowOrigin.y
        let menuWidth: CGFloat = 190
        let estimatedHeight: CGFloat = 190
        // 优先向侧栏右侧展开（不遮行文字）；右侧不够则翻到行左侧，保证菜单完整可见。
        let left = (anchorX + 8 + menuWidth <= windowSize.width)
            ? anchorX + 8
            : max(8, anchorX - 8 - menuWidth)
        let centerX = left + menuWidth / 2
        let centerY = min(max(anchorY, estimatedHeight / 2 + 8),
                          max(estimatedHeight / 2 + 8, windowSize.height - estimatedHeight / 2 - 8))
        return VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(keyNav.menuCommands.enumerated()), id: \.offset) { idx, cmd in
                Button {
                    keyNav.menuSelection = idx
                    keyNav.onMenuAction(cmd.action)
                    keyNav.menuOpen = false
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: cmd.icon)
                            .frame(width: 14)
                        Text(cmd.title)
                            .font(.system(size: 12))
                        Spacer(minLength: 8)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(keyNav.menuSelection == idx ? Color.accentColor.opacity(0.85) : Color.clear)
                )
                .foregroundStyle(keyNav.menuSelection == idx ? Color.white : Color.primary)
                if cmd.action == .copyCode {
                    Divider().padding(.vertical, 2)
                }
            }
        }
        .padding(.vertical, 6)
        .frame(width: 190)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(nsColor: .windowBackgroundColor))
                .shadow(radius: 6)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.secondary.opacity(0.35), lineWidth: 1)
        )
        // position 的 (x, y) 是菜单中心点；锚定焦点行中心，且整体钳制在窗口可视区域内。
        .position(x: centerX, y: centerY)
        .allowsHitTesting(true)
    }

    /// 分组标题：苹果侧边栏「眉题」语言——组名用强调色 + 宽字距，
    /// 与下方白色自选股名形成「彩色标签 vs 白色正文」的色差。
    /// 有热力图的分组（A股/港股/美股）整体可点击：悬浮时浮现底色胶囊 + 热力图图标，
    /// 提示此处可点；点击打开原生 Metal 热力图窗口（v2.35 起替代 WKWebView，内存大幅降低）。
    /// 「其他」组无对应数据源，仅保留眉题样式，不呈现可点击态。
    private func groupHeader(_ group: WatchGroup, count: Int) -> some View {
        let heatMarket = HeatmapLink.market(for: group)
        let isHovered = hoveredGroup == group && heatMarket != nil
        return HStack(spacing: 7) {
            Text(group.label)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .kerning(1.1)
            Text("\(count)")
                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Capsule(style: .continuous).fill(Color.accentColor))
            if heatMarket != nil {
                Spacer(minLength: 4)
                Image(systemName: "square.grid.3x3.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .opacity(isHovered ? 1 : 0)
                    .scaleEffect(isHovered ? 1 : 0.8)
            }
        }
        .padding(.leading, 1)
        .padding(.vertical, 3)
        .padding(.horizontal, isHovered ? 6 : 0)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(Color.accentColor.opacity(isHovered ? 0.14 : 0))
        )
        .animation(.easeInOut(duration: 0.14), value: isHovered)
        .contentShape(Rectangle())
        .onHover { hovering in
            hoveredGroup = (hovering && heatMarket != nil) ? group : nil
            // 悬浮态显示手型光标，进一步暗示可点击
            if heatMarket != nil {
                if hovering { NSCursor.pointingHand.push() } else { NSCursor.pointingHand.pop() }
            }
        }
        .onTapGesture {
            guard let m = heatMarket else { return }
            HeatmapWindowManager.shared.open(market: m)
        }
        .help(heatMarket != nil ? L10n.t("点击查看「%@」市场热力图（原生 · 红涨绿跌）", String(describing: (group.rawValue))) : "")
    }

    /// 单个自选行（从原平铺列表抽出，供分组 Section 复用，UI 与右键菜单保持不变）。
    private func watchRow(_ item: WatchItem) -> some View {
                let isSelected = (selected == item.code)
                let _ = noteRevision
                let hasNote = StockNotes.hasNote(for: item.code)
                return HStack(spacing: 4) {
                    Button {
                        selected = item.code
                        viewport = ChartViewport()
                    } label: {
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 4) {
                                    Text(item.name.isEmpty ? item.code : item.name)
                                        .font(Typo.body.font(emphasized: isSelected))
                                        .lineLimit(1)
                                    // v3.50：已有笔记的自选股，名字后显示与 K 线左上角一致的高亮笔记图标（强调色 + 小圆点）
                                    if hasNote {
                                        Image(systemName: "note.text")
                                            .font(.system(size: 11.5, weight: .medium))
                                            .foregroundStyle(Color.accentColor)
                                            .overlay(alignment: .topTrailing) {
                                                Circle().fill(Color.accentColor)
                                                    .frame(width: 3.5, height: 3.5)
                                                    .offset(x: 1.5, y: -1.5)
                                            }
                                            .frame(width: 14, height: 14)
                                            .help(L10n.t("%@ 已有笔记", String(describing: (item.code.uppercased()))))
                                    }
                                }
                                Text(item.code.uppercased())
                                    .font(Typo.micro.monoFont())
                                    .foregroundStyle(.tertiary)
                            }
                            Spacer(minLength: 4)
                            if let q = store.quote(item.code) {
                                VStack(alignment: .trailing, spacing: 1) {
                                    Text(String(format: "%.2f", q.price))
                                        .font(Typo.body.monoFont())
                                        .foregroundStyle(q.change_percent >= 0 ? Color.red : Color.green)
                                    Text(String(format: "%+.2f%%", q.change_percent))
                                        .font(Typo.micro.monoFont())
                                        .foregroundStyle(q.change_percent >= 0 ? Color.red : Color.green)
                                }
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    // 删除按钮（hover 显示）
                    Button {
                        removeWatch(item.code)
                    } label: {
                        Image(systemName: "minus.circle.fill")
                            .foregroundStyle(.secondary)
                            .imageScale(.small)
                    }
                    .buttonStyle(.plain)
                    .help(L10n.t("删除自选 %@", String(describing: (item.name))))
                }
                // v3.38：不再给 selected 行画强调色背景。默认启动 selected=腾讯，
                // 与鼠标悬浮的大字覆盖层同时出现会形成「两个高亮自选股」的视觉冲突。
                // selected 仍驱动 K 线与行名字重，但列表里不再额外标记选中行。
                .listRowBackground(Color.clear)
                // v2.57：双击整行打开 MSN。用 highPriorityGesture 而非 onTapGesture，
                // 否则内部的「单击选中」Button 会先吞掉点击事件，双击永不触发。
                .highPriorityGesture(
                    TapGesture(count: 2).onEnded { openStockPage(item) }
                )
                // v2.80：右键与键盘菜单共用命令表，执行体统一走 performMenuAction。
                .contextMenu {
                    ForEach(WatchlistNav.menuCommands(for: item.code)) { cmd in
                        if cmd.action == .copyCode { Divider() }
                        if cmd.destructive {
                            Button(role: .destructive) {
                                performMenuAction(cmd.action, item: item)
                            } label: {
                                Label(cmd.title, systemImage: cmd.icon)
                            }
                        } else {
                            Button {
                                performMenuAction(cmd.action, item: item)
                            } label: {
                                Label(cmd.title, systemImage: cmd.icon)
                            }
                        }
                    }
                }
                // v2.79：悬浮放大覆盖层 —— 大字代码/名称盖满整行，
                // 语义色跟随系统深浅模式，80% 不透明底 + 高亮竖条，淡入位移动画。
                // allowsHitTesting(false) 保证选中/双击/右键等原有交互不受遮挡。
                .overlay {
                    // v2.80：鼠标悬浮 或 键盘焦点命中该行时显示大字覆盖层。
                    if hoveredWatchCode == item.code || keyNav.focusedCode == item.code {
                        ZStack(alignment: .leading) {
                            Color(nsColor: .windowBackgroundColor).opacity(0.80)
                            Color.accentColor.opacity(colorScheme == .dark ? 0.22 : 0.12)
                            Rectangle()
                                .fill(Color.accentColor)
                                .frame(width: 3)
                            HStack(spacing: 8) {
                                Text(item.name.isEmpty ? item.code.uppercased() : item.name)
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(Color.primary)
                                    .lineLimit(1)
                                if hasNote {
                                    Image(systemName: "note.text")
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(Color.accentColor)
                                        .overlay(alignment: .topTrailing) {
                                            Circle().fill(Color.accentColor)
                                                .frame(width: 4, height: 4)
                                                .offset(x: 2, y: -2)
                                        }
                                        .frame(width: 16, height: 16)
                                }
                                Spacer(minLength: 4)
                                Text(item.code.uppercased())
                                    .font(.system(size: 13, weight: .medium, design: .monospaced))
                                    .foregroundStyle(Color.secondary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 8)
                        }
                        .allowsHitTesting(false)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }
                }
                .onHover { hovering in
                    // v3.32：悬停即把该标的代码提取到内存（CLI Tab 补全源）。
                    // 离开行不清空——鼠标移向 CLI 输入框必然先经过 hover=false，
                    // 清空会导致 Tab 无代码可填；最近一次有效悬停代码即为补全目标。
                    if hovering {
                        hoveredWatchCode = item.code
                        CliHoverCode.shared.store(item.code)
                    } else if hoveredWatchCode == item.code { hoveredWatchCode = nil }
                }
                .animation(.easeOut(duration: 0.16),
                           value: hoveredWatchCode == item.code || keyNav.focusedCode == item.code)
                // v2.89：记录本行在窗口坐标系的位置（左上原点、y 向下），
                // 供键盘右键菜单锚定到「焦点行」而非鼠标位置。GeometryReader 用
                // Color.clear 且不 intercept 点击，不影响原有行交互。
                .background(
                    GeometryReader { rowGeo in
                        Color.clear
                            .onAppear {
                                let f = rowGeo.frame(in: .global)
                                if rowFrames[item.code] != f { rowFrames[item.code] = f }
                            }
                            .onChange(of: rowGeo.frame(in: .global)) { newFrame in
                                if rowFrames[item.code] != newFrame { rowFrames[item.code] = newFrame }
                            }
                    }
                )
    }

    // MARK: - 添加自选股弹窗（模糊查询）
    /// 候选 = 本地静态池 + 联网 smartbox 结果，按 code 去重、本地优先，最多 5 个。
    /// 联网结果异步回填后，这里会自动重算（@State remoteCandidates 驱动）。
    private var candidates: [StockCandidate] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return [] }
        let local = StockUniverse.search(q, in: StockUniverse.pool(bridge: store.bridge), limit: 5)
        var seen = Set(local.map { $0.code.lowercased() })
        var merged = local
        // 大宗别名/截图原始代码优先（BRNOW→布伦特原油、USDCNY→美元人民币、@NG0Y 等）
        for c in BulkCatalog.match(q, limit: 5) where !seen.contains(c.code.lowercased()) {
            seen.insert(c.code.lowercased())
            merged.append(c)
        }
        // 别名优先（louis→LVMH、路易威登→LVMH 等品牌名/中文俗称）
        for a in SymbolSearch.matchAliases(q) where !seen.contains(a.code.lowercased()) {
            seen.insert(a.code.lowercased())
            merged.append(StockCandidate(code: a.code, name: a.name, market: a.market))
        }
        for r in remoteCandidates where !seen.contains(r.code.lowercased()) {
            seen.insert(r.code.lowercased())
            merged.append(r)
        }
        return Array(merged.prefix(5))
    }

    /// 输入变化触发联网搜索（250ms 防抖，取消上一次在途任务；网络失败静默降级到本地池）。
    private func scheduleRemoteSearch(_ text: String) {
        searchTask?.cancel()
        let q = text.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { remoteCandidates = []; return }
        searchTask = Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            let found = await SymbolSearch.search(q)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self.remoteCandidates = found.map {
                    StockCandidate(code: $0.code, name: $0.name, market: $0.market)
                }
            }
        }
    }

    private var addWatchSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.t("添加自选标的")).font(.headline)
            Text(L10n.t("输入代码 / 名称 / 拼音 / 别名，如 txkg、zgpa、贵州茅台；大宗外汇也可搜 USDCNY、布伦特、黄金、@NG0Y，加入后归入「大宗」组。"))
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            // 搜索框
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(L10n.t("代码 / 名称 / 拼音缩写"), text: $query)
                    .textFieldStyle(.plain)
                    .onChange(of: query) { newValue in
                        hoverIndex = nil
                        scheduleRemoteSearch(newValue)
                    }
                    .onSubmit { if let c = pickCandidate() { addCandidate(c) } }
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3)))

            // 候选列表（最多5个，悬停高亮）
            if !query.trimmingCharacters(in: .whitespaces).isEmpty {
                if !candidates.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(Array(candidates.enumerated()), id: \.element.id) { idx, c in
                            Button { addCandidate(c) } label: {
                                HStack(spacing: 8) {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(c.name).font(.system(size: 13, weight: .medium))
                                        Text(c.initials).font(.system(size: 10)).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    VStack(alignment: .trailing, spacing: 1) {
                                        Text(c.code.uppercased()).font(.system(size: 11, weight: .medium))
                                        Text(c.market).font(.system(size: 10)).foregroundStyle(.secondary)
                                    }
                                }
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .background(hoverIndex == idx ? Color.accentColor.opacity(0.18) : Color.clear)
                            .onHover { hovering in if hovering { hoverIndex = idx } }
                        }
                    }
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.2)))
                    .frame(height: CGFloat(candidates.count) * 42)
                } else {
                    Text(L10n.t("无匹配候选 · 将按输入代码直接添加"))
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            HStack {
                Button(L10n.t("取消")) { closeSheet() }
                Spacer()
                if let c = candidates.first {
                    Button(L10n.t("添加首个匹配")) { addCandidate(c) }
                        .buttonStyle(.borderedProminent)
                } else {
                    Button(L10n.t("添加代码")) {
                        let code = SymbolSearch.normalize(query)
                        guard !code.isEmpty else { return }
                        store.addWatch(code: code, name: nil, market: nil)
                        selected = code; viewport = ChartViewport(); closeSheet()
                        // 与候选点击路径一致：立即抓真实报价生成基线K线，避免空白等待。
                        startPrefill(code: code, name: nil)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(query.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    private func pickCandidate() -> StockCandidate? {
        if let h = hoverIndex, h >= 0, h < candidates.count { return candidates[h] }
        return candidates.first
    }

    private func addCandidate(_ c: StockCandidate) {
        let code = SymbolSearch.normalize(c.code)   // usANT → usant，对齐 bridge 小写 key
        store.addWatch(code: c.code, name: c.name, market: c.market)
        selected = code
        viewport = ChartViewport()
        closeSheet()
        startPrefill(code: code, name: c.name)
    }

    /// 诊断日志（仅 QT_PREFILL_CODE 场景写 /tmp，正常运行零开销）。
    private static func prefillDiag(_ msg: String) {
        let line = "[\(Date())] \(msg)\n"
        if let h = FileHandle(forWritingAtPath: "/tmp/qt_prefill_diag.log") {
            h.seekToEndOfFile(); h.write(Data(line.utf8)); h.closeFile()
        } else {
            try? line.write(toFile: "/tmp/qt_prefill_diag.log", atomically: true, encoding: .utf8)
        }
    }

    /// v2.63 新股秒开：App 自己先抓一次真实报价，生成水平基线 K 线注入 store，
    /// 让图表/价格头在 ~0.2s 内出现；真实 K 线由守护进程 ~1s 后写入并无缝替换。
    /// 抓不到报价（大宗/网络失败）时静默跳过，维持原有空态，功能零损失。
    private func startPrefill(code: String, name: String?) {
        let target = code
        // 去重：onAppear/视图重建可能触发多次，同一标的只抓一次，避免重复请求与角标竞争。
        // 用进程级 Set 同步占位（在 Task 派发前），杜绝并发窗口内的重复进入。
        if Self.prefillInFlight.contains(target) || prefillCode == target
            || store.isPrefilling(target) { return }
        Self.prefillInFlight.insert(target)
        let t0 = Date()
        Task {
            defer { Self.prefillInFlight.remove(target) }
            guard let snap = await QuickQuote.fetch(target) else {
                Self.prefillDiag("\(target) FETCH_FAILED t=\(Date().timeIntervalSince(t0))")
                return
            }
            let bars = QuickQuote.baselineBars(from: snap)
            guard !bars.isEmpty else { return }
            await MainActor.run {
                self.store.prefillBars(bars, for: target)
                Self.prefillDiag("\(target) OK price=\(snap.price) bars=\(bars.count) "
                    + "fetchMs=\(Int(Date().timeIntervalSince(t0) * 1000)) "
                    + "isPrefilling=\(self.store.isPrefilling(target))")
                // 只有确实注入了（真实数据还没到）才显示角标
                if self.store.isPrefilling(target) {
                    self.prefillCode = target
                    // 轮询真实数据到位 → 清除角标（DataStore.bars 会自动替换基线）
                    Task {
                        for _ in 0..<24 {   // 最多 ~12s
                            try? await Task.sleep(nanoseconds: 500_000_000)
                            if !self.store.isPrefilling(target) {
                                await MainActor.run {
                                    if self.prefillCode == target { self.prefillCode = nil }
                                }
                                return
                            }
                        }
                        await MainActor.run {
                            if self.prefillCode == target { self.prefillCode = nil }
                        }
                    }
                }
            }
        }
    }

    private func closeSheet() {
        searchTask?.cancel(); searchTask = nil
        query = ""; hoverIndex = nil; remoteCandidates = []; showAddSheet = false
    }

    /// 统一删除自选：删除后若当前选中项已不在列表，回退到第一只并复位视图。
    /// v2.57：抽出供「删除按钮 / 滑动删除 / 右键移出自选」三处共用，避免行为漂移。
    private func removeWatch(_ code: String) {
        store.removeWatch(code: code)
        if !store.watchlist.contains(where: { $0.code == selected }) {
            selected = store.watchlist.first?.code ?? ""
            viewport = ChartViewport()
        }
    }

    /// 双击/右键打开标的外链，按覆盖能力择路：
    /// 1) 大宗/外汇/贵金属（cm 码）：MSN 与 stockanalysis 都必然无覆盖 → 直接走 TradingView 品种页，
    ///    省掉一次注定失败的异步 autosuggest 等待，双击即时响应。
    /// 2) 股票：MSN（已知表秒开 / 异步 autosuggest）→ stockanalysis → TradingView → 明确错误。
    private func openStockPage(_ item: WatchItem) {
        let name = item.name.isEmpty ? item.code.uppercased() : item.name
        if let tv = TradingViewLink.url(forCode: item.code) {
            ExternalWebWindowManager.shared.open(url: tv, title: "\(name) · TradingView")
            return
        }
        Task {
            let url = await MsnFinanceLink.resolve(code: item.code)
            await MainActor.run {
                if let url {
                    ExternalWebWindowManager.shared.open(url: url, title: L10n.t("%@ · MSN 财经", String(describing: (name))))
                } else if let sa = StockAnalysisLink.url(for: item.code) {
                    // v2.78：与右键同一道校验，避免双击兜底时落到不相关页面。
                    Task { @MainActor in
                        if await StockAnalysisLink.verify(sa, for: item.code) {
                            ExternalWebWindowManager.shared.open(url: sa, title: "\(name) · stockanalysis.com")
                        } else {
                            webError = L10n.t("信息不足：「%@」在 stockanalysis.com 无对应的个股 / ETF 数据。", String(describing: (name)))
                        }
                    }
                } else if let tv = TradingViewLink.url(forCode: item.code) {
                    ExternalWebWindowManager.shared.open(url: tv, title: "\(name) · TradingView")
                } else {
                    webError = L10n.t("「%@」暂无可用的行情网页（MSN / stockanalysis / TradingView 均未覆盖）。", String(describing: (name)))
                }
            }
        }
    }

    // MARK: - v2.80 右键 / 键盘菜单共用动作
    /// 右键菜单与键盘方向键弹出的 NSMenu 共用同一执行体，避免两处逻辑漂移。
    // MARK: - v3.43 K线复权档位
    /// 档位文件 URL（真相源，与 Python 共用）。
    private var klineModeFileURL: URL? {
        guard let root = ProjectPaths.root(bundleURL: Bundle.main.bundleURL) else { return nil }
        return root.appendingPathComponent("bridge/.kline_mode")
    }

    /// 读取当前档位（视图出现时同步一次）。
    private func loadKlineMode() {
        if let url = klineModeFileURL {
            klineMode = KlineAdjustStore.read(fileURL: url)
        }
    }

    /// 点击标签：按 qfq → hfq → raw 循环。
    private func cycleKlineMode() {
        let next: KlineAdjustMode
        switch klineMode {
        case .qfq: next = .hfq
        case .hfq: next = .raw
        case .raw: next = .qfq
        }
        applyKlineMode(next)
    }

    /// 应用档位：写状态文件 → 启动切档脚本 → 结束后 reload。
    /// 脚本内部缓存命中则零网络；切档会重建 bridge.json，DataStore 目录监听自动 reload，
    /// 这里再显式 reload 一次确保 UI 即时刷新。
    private func applyKlineMode(_ target: KlineAdjustMode) {
        guard !klineModeBusy else { return }
        guard let root = ProjectPaths.root(bundleURL: Bundle.main.bundleURL),
              let modeURL = klineModeFileURL else { return }
        let script = root.appendingPathComponent("bridge/kline_mode_tool.py")
        guard FileManager.default.fileExists(atPath: script.path) else { return }
        // v3.45：不再因「已是当前档位」而直接 return。旧数据可能串档（部分标的是
        // 旧口径），重复点选当前档位正好触发一次全局归一化，是自愈入口。
        let fromMode = klineMode   // 切档前旧档，供脚本本地换算兜底
        _ = KlineAdjustStore.write(target, to: modeURL)   // 先写档位，脚本读同一份
        klineMode = target
        klineModeBusy = true
        // v3.45：档位是全局的，不能只改当前选中股——否则在 AAPL 上切档后再看 NVDA，
        // NVDA 仍是旧口径。脚本不加 --codes 默认处理全部标的；--offline-only 保证
        // 只使用三档缓存 / 本地换算，不因一次切档对 79 只标的发起密集网络请求。
        let toolArgs = ["--mode", target.rawValue,
                        "--from-mode", fromMode.rawValue,
                        "--offline-only"]
        let logURL = root.appendingPathComponent("bridge/kline_mode.log")
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            if let py = ProcessInfo.processInfo.environment["QT_PYTHON"], !py.isEmpty {
                p.executableURL = URL(fileURLWithPath: py)
                p.arguments = [script.path] + toolArgs
            } else {
                p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                p.arguments = ["python3", script.path] + toolArgs
            }
            let log = FileHandle(forWritingAtPath: logURL.path)
            log?.seekToEndOfFile()
            p.standardOutput = log
            p.standardError = log
            do {
                try p.run()
                p.waitUntilExit()
            } catch {
                NSLog("[KlineMode] 启动失败: \(error)")
            }
            DispatchQueue.main.async {
                self.klineModeBusy = false
                // 显式失效 K 线缓存并发布变更，避免 reload 被 DecodeGate 判重复时
                // 图表继续使用旧档位数据；随后再 reload 一次让新 bridge.json 生效。
                self.store.invalidateKlineCachesAndNotify()
                self.store.reload()
            }
        }
    }

    private func performMenuAction(_ action: WatchMenuAction, item: WatchItem) {
        let name = item.name.isEmpty ? item.code.uppercased() : item.name
        switch action {
        case .openMSN:
            openStockPage(item)
        case .openXueqiu:
            guard let url = XueqiuLink.url(for: item.code) else { return }
            // 诊断开关：正常启动不写日志；自动化验证菜单点击时记录默认浏览器收到的 URL。
            if ProcessInfo.processInfo.environment["QT_XUEQIU_DEBUG"] != nil {
                let line = "\(ISO8601DateFormatter().string(from: Date())) \(item.code) \(url.absoluteString)\n"
                if let data = line.data(using: .utf8) {
                    let path = "/tmp/qt_xueqiu_open.log"
                    if let fh = FileHandle(forWritingAtPath: path) {
                        fh.seekToEndOfFile(); fh.write(data); fh.closeFile()
                    } else {
                        try? data.write(to: URL(fileURLWithPath: path))
                    }
                }
            }
            NSWorkspace.shared.open(url)
        case .openStockAnalysis:
            guard let url = StockAnalysisLink.url(for: item.code) else { return }
            Task {
                // v2.78：核对最终落地页，不对应就弹「信息不足」，绝不展示错页。
                let ok = await StockAnalysisLink.verify(url, for: item.code)
                await MainActor.run {
                    if ok {
                        ExternalWebWindowManager.shared.open(url: url, title: "\(name) · stockanalysis.com")
                    } else {
                        webError = L10n.t("信息不足：「%@」在 stockanalysis.com 无对应的个股 / ETF 数据。", String(describing: (name)))
                    }
                }
            }
        case .openFundamentals:
            FundamentalsWindowManager.shared.open(code: item.code, name: name)
        case .openNotes:
            StockNotesWindowManager.shared.open(code: item.code, name: name)
        case .openTradingView:
            guard let tv = TradingViewLink.url(forCode: item.code) else { return }
            ExternalWebWindowManager.shared.open(url: tv, title: "\(name) · TradingView")
        case .copyCode:
            let code = item.code.uppercased()
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(code, forType: .string)
        case .removeWatch:
            removeWatch(item.code)
        }
    }

    /// 工具栏 CLI 按钮：点击在 CLI / 图表间切换。
    private func toggleCLI() {
        withAnimation(.easeInOut(duration: 0.15)) {
            workspaceTab = workspaceTab == .cli ? .chart : .cli
        }
    }

    /// T 键（v2.82 取代 Tab）：无条件呼出 CLI 工作区（已在 CLI 则保持），输入框由 CliPanel.onAppear 自动聚焦。
    private func openCLI() {
        guard workspaceTab != .cli else { return }
        withAnimation(.easeInOut(duration: 0.15)) {
            workspaceTab = .cli
        }
    }

    /// v2.88：由视口高度估算侧栏可见行数。
    /// geo.height 含顶部 safeAreaInset（约 70pt）与列表内边距，行高实测约 55pt；
    /// 钳制到 [8,14] 避免高估导致永不滚动。
    private static func sidebarVisibleRowsEstimate(viewportHeight h: CGFloat) -> Int {
        max(8, min(14, Int((h - 70) / 55)))
    }

    /// v2.88 诊断：滚动决策日志，追加到 /tmp/qt_keynav_debug.log（与 keyNav 共用）。
    private static func scrollDiag(_ msg: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) scroll \(msg)\n"
        let url = URL(fileURLWithPath: "/tmp/qt_keynav_debug.log")
        if let data = line.data(using: .utf8),
           let fh = FileHandle(forWritingAtPath: url.path) {
            fh.seekToEndOfFile(); fh.write(data); fh.closeFile()
        } else if let data = line.data(using: .utf8) {
            try? data.write(to: url)
        }
    }

    /// Esc 键（v2.84）：在 CLI 工作区时关闭 CLI 回到 K 线（已在图表则保持）。
    private func closeCLI() {
        guard workspaceTab == .cli else { return }
        withAnimation(.easeInOut(duration: 0.15)) {
            workspaceTab = .chart
        }
    }

    /// 配置并启动侧栏键盘导航（在 onAppear 调用一次）。
    /// v3.02：S 键——按当前个股代码呼出基本面窗口；大宗/指数等无统计页时静默忽略。
    private func openFundamentalsForFocusedWatch() {
        let code = keyNav.focusedCode ?? hoveredWatchCode ?? selected
        guard FundamentalsData.isAvailable(for: code) else { return }
        let name = store.watchlist.first(where: { $0.code == code })?.name ?? code.uppercased()
        FundamentalsWindowManager.shared.open(code: code, name: name)
    }

    /// v3.35：F10 键——严格按「当前高亮行」执行右键「基本面」动作。
    /// 高亮 = 键盘焦点行或鼠标悬停大字行；不回退到 selected，避免无高亮时误开窗口。
    private func openFundamentalsForHighlightedWatch() {
        guard let code = keyNav.focusedCode ?? hoveredWatchCode else { return }
        guard FundamentalsData.isAvailable(for: code) else { return }
        guard let item = store.watchlist.first(where: { $0.code == code }) else { return }
        let name = item.name.isEmpty ? code.uppercased() : item.name
        FundamentalsWindowManager.shared.open(code: code, name: name)
    }

    /// v3.00：`[` 激活侧栏：锁定键盘导航并锚定当前高亮行（不改动图表选中）。
    private func activateSidebarKeyboard() {
        let codes = WatchlistNav.flattenedCodes(from: store.watchlist)
        let preferred = keyNav.focusedCode ?? hoveredWatchCode ?? selected
        keyNav.isSidebarKeyboardActive = true
        if codes.contains(preferred) {
            keyNav.focusedCode = preferred
        } else if let first = codes.first {
            keyNav.focusedCode = first
        }
    }

    /// v3.00：`]` 激活 K 线：释放侧栏焦点、切回图表工作区并让图表取得键盘焦点。
    private func activateChartKeyboard() {
        keyNav.isSidebarKeyboardActive = false
        keyNav.focusedCode = nil
        hoveredWatchCode = nil
        sidebarScrollTopCode = nil
        if workspaceTab != .chart {
            withAnimation(.easeInOut(duration: 0.15)) { workspaceTab = .chart }
        }
        chartActivateToken += 1
    }

    /// v2.98：M 键——按当前高亮自选股所属市场组打开热力图。
    /// 优先级：键盘焦点行 → 鼠标悬停/大字覆盖行 → 当前图表选中代码。
    /// 大宗/其他组无对应热力图数据源，静默忽略。
    private func openHeatmapForFocusedWatch() {
        let code = keyNav.focusedCode ?? hoveredWatchCode ?? selected
        guard !code.isEmpty else { return }
        guard let market = HeatmapLink.market(for: WatchGroup.forCode(code)) else { return }
        HeatmapWindowManager.shared.open(market: market)
    }

    private func setupSidebarKeyNav() {
        // 说明：ContentView 为 struct（无法 weak self）；这些闭包由 @StateObject keyNav 持有，
        // 强捕获的 self 副本与根视图同生命周期，不会造成实际泄漏（与 .onReceive 闭包同理）。
        keyNav.codesProvider = { [store] in
            WatchlistNav.flattenedCodes(from: store.watchlist)
        }
        // v2.88：上下键首次按下时以鼠标 hover 行为锚点（离鼠标最近的自选股）。
        keyNav.hoveredCodeProvider = { self.hoveredWatchCode }
        keyNav.onFocusChanged = { code in
            self.hoveredWatchCode = code          // 复用大字覆盖层
            self.selected = code                  // 图表随焦点切换
            self.viewport = ChartViewport()
        }
        // v2.89：菜单改为自绘浮层 + 键盘状态机（不再用 NSMenu.popUp 模态循环）。
        keyNav.menuCommandsProvider = { code in
            WatchlistNav.menuCommands(for: code)
        }
        keyNav.onMenuAction = { action in
            guard let code = self.keyNav.focusedCode else { return }
            guard let item = self.store.watchlist.first(where: { $0.code == code }) else { return }
            self.performMenuAction(action, item: item)
        }
        keyNav.onOpenCLI = { self.openCLI() }
        keyNav.onCloseCLI = { self.closeCLI() }
        // v2.91：N 键切换市场新闻（与工具栏按钮同语义）。
        keyNav.onOpenMarketNews = {
            withAnimation(.easeInOut(duration: 0.15)) {
                self.workspaceTab = self.workspaceTab == .marketNews ? .chart : .marketNews
            }
        }
        // v2.98：M 键热力图——按当前高亮自选股所属市场组打开。
        keyNav.onOpenHeatmap = { self.openHeatmapForFocusedWatch() }
        // v3.00：`[` / `]` 激活自选股 / K 线区域。
        keyNav.onActivateSidebar = { self.activateSidebarKeyboard() }
        keyNav.onActivateChart = { self.activateChartKeyboard() }
        // v3.01：`=` 呼出添加自选股窗口（与工具栏「添加自选股」按钮同语义）。
        keyNav.onAddWatch = {
            guard !self.showAddSheet else { return }
            self.query = ""
            self.hoverIndex = nil
            self.showAddSheet = true
        }
        // v3.02：S 键呼出当前个股基本面窗口（与右键菜单同一可用性规则）。
        keyNav.onOpenFundamentals = { self.openFundamentalsForFocusedWatch() }
        // v3.35：F10 严格按当前高亮行打开基本面（无高亮不打开）。
        keyNav.onOpenFundamentalsForHighlighted = { self.openFundamentalsForHighlightedWatch() }
        // v3.47：R 键刷新实时行情（与控制栏刷新按钮、无数据页「刷新行情」同语义）。
        keyNav.onRefreshQuotes = { self.store.reload() }
        // sheet/alert 弹出时 Esc 交给系统关闭浮层，不误退 CLI。
        keyNav.isCLIActive = {
            self.workspaceTab == .cli && !self.showAddSheet && !self.showHelpSheet && self.webError == nil
        }
        // v2.93：市场新闻工作区上下文（上下键高亮 + 回车打开）。
        keyNav.isMarketNewsActive = {
            self.workspaceTab == .marketNews && !self.showAddSheet && !self.showHelpSheet && self.webError == nil
        }
        // v2.97：市场新闻页 Esc 关闭，回到 K 线（与工具栏「行情」标签同语义）。
        keyNav.onMarketNewsClose = {
            withAnimation(.easeInOut(duration: 0.15)) {
                self.workspaceTab = .chart
            }
        }
        // v2.96：新闻内容窗口的 Esc 关闭（独立 window，绑定一次即可）。
        NewsReaderWindowManager.shared.bindKeyNav(keyNav)
        // v2.98：热力图窗口 Esc 关闭（原生独立 window，绑定一次即可）。
        HeatmapWindowManager.shared.bindKeyNav(keyNav)
        // v2.99：个股基本面窗口 Esc 关闭（原生独立 window，绑定一次即可）。
        FundamentalsWindowManager.shared.bindKeyNav(keyNav)
        // v3.49：个股笔记窗口 Esc 关闭且不拦截文字输入（原生独立 window）。
        StockNotesWindowManager.shared.bindKeyNav(keyNav)
        keyNav.install()
    }

    // v2.56：操作说明浮层（承载原控制栏的长提示文案）
    @State private var showHelpSheet = false

    private var helpSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.t("操作说明"))
                .font(.system(size: 17, weight: .semibold))
            VStack(alignment: .leading, spacing: 7) {
                helpRow("T", L10n.t("呼出 / 关闭命令行（CLI）"))
                helpRow(L10n.t("Tab（CLI 模式）"), L10n.t("补全悬停自选股代码到输入行"))
                helpRow("N", L10n.t("切换市场新闻工作区"))
                helpRow("M", L10n.t("按高亮自选股市场打开热力图"))
                helpRow("S", L10n.t("打开当前个股基本面窗口"))
                helpRow("R", L10n.t("刷新实时行情（等价控制栏刷新按钮）"))
                helpRow("Space", L10n.t("打开当前高亮自选股的基本面（CLI 命令行与输入框内仍为普通空格）"))
                helpRow("Z / X / 0", L10n.t("图表放大 / 缩小 / 复位"))
                helpRow("[ / ]", L10n.t("激活自选股 / K 线区域"))
                helpRow("=", L10n.t("呼出添加自选股窗口"))
                helpRow("Esc", L10n.t("关闭命令行 / 新闻页 / 各类窗口"))
                helpRow("↑ ↓ / Enter", L10n.t("列表逐行选中 · 打开；图表光标微调"))
                helpRow("→ / ←", L10n.t("侧栏打开 / 收起快捷菜单"))
                helpRow(L10n.t("滚轮 / 拖动图表"), L10n.t("缩放 / 平移时间轴"))
                helpRow(L10n.t("悬停图表"), L10n.t("四区十字光标联动 · 显示该根 OHLC"))
                helpRow(L10n.t("双击 / 右键自选股"), L10n.t("打开行情页 / 快捷菜单"))
                helpRow(L10n.t("拖拽右上角图标"), L10n.t("自定义工具排列顺序，自动保存"))
            }
            HStack {
                Spacer()
                Button(L10n.t("好")) { showHelpSheet = false }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 430)
    }

    private func helpRow(_ key: String, _ desc: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(key)
                .font(.system(size: 13, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
                .frame(width: 156, alignment: .leading)
            Text(desc)
                .font(.system(size: 14))
                .foregroundStyle(.primary)
            Spacer(minLength: 0)
        }
    }

    // MARK: - Detail
    @ViewBuilder
    private var detail: some View {
        // v2.64：CLI 工作区独立于行情数据状态，即使选中无数据标的也可用。
        if workspaceTab == .cli {
            CliPanel(store: store, defaultSymbol: selected, keyNav: keyNav)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let display = store.displayQuote(selected), store.hasData(selected) {
            let q = display.quote
            VStack(spacing: 0) {
                quoteHeader(q, synthetic: display.synthetic, asOf: display.asOf)
                Divider()
                    .background(workTheme.hairline)
                // v2.41：工作区用 ZStack 承载两态——K线（controlBar+图+新闻）与
                // 市场新闻标签页。切到市场新闻时它完全覆盖图表工作区。
                ZStack {
                if workspaceTab == .chart {
                VStack(spacing: 0) {
                controlBar
                GeometryReader { geo in
                    ZStack {
                        ChartView(scene: chartScene, background: palette.background,
                                  onWheel: handleWheel, onKey: handleChartKey,
                                  activateToken: chartActivateToken)
                            .frame(width: geo.size.width, height: max(geo.size.height, 200))
                            // 底色：Metal 首帧前 / 离屏截图时避免露出白底，
                            // 否则叠加层里半透明的 secondary 文字会失去对比度而隐形。
                            .background(Color(red: Double(palette.background.0),
                                             green: Double(palette.background.1),
                                             blue: Double(palette.background.2)))
                            .gesture(
                                MagnifyGesture()
                                    .onChanged { g in
                                        viewport.zoom = min(max(Float(g.magnification) * baseZoom, 0.25), 8)
                                    }
                                    .onEnded { _ in baseZoom = viewport.zoom }
                            )
                            .gesture(
                                DragGesture()
                                    .onChanged { g in
                                        viewport.pan = min(max(startPan + Float(g.translation.width / geo.size.width) * 2, -1), 1)
                                    }
                                    .onEnded { _ in startPan = viewport.pan }
                            )

                        // 坐标轴文字层：与 Metal 画布同尺寸，不拦截手势
                        Group {
                            if mode == .kline {
                                KLineAxisOverlay(bars: currentBars, viewport: viewport,
                                                 period: period, dark: colorScheme == .dark,
                                                 palette: palette, layout: panelLayout)
                            } else {
                                MinuteAxisOverlay(points: store.minutes(selected),
                                                  prevClose: store.displayQuote(selected)?.quote.prev_close ?? 0,
                                                  dark: colorScheme == .dark,
                                                  session: minuteSession(selected))
                            }
                        }
                        .frame(width: geo.size.width, height: max(geo.size.height, 200))
                        .allowsHitTesting(false)

                        // v2.63：预填充基线提示——真实 K 线到位后自动消失。
                        // 明确告知用户当前是「真实价格的占位基准」，不是历史走势。
                        if prefillCode == selected, store.isPrefilling(selected) {
                            VStack(spacing: 0) {}
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .overlay(alignment: .topTrailing) {
                                    HStack(spacing: 5) {
                                        ProgressView().controlSize(.mini)
                                        Text(L10n.t("价格基准 · 真实K线获取中"))
                                            .font(.system(size: 10, weight: .medium))
                                    }
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 8).padding(.vertical, 4)
                                    .background(.regularMaterial, in: Capsule())
                                    .padding(10)
                                }
                                .allowsHitTesting(false)
                        }

                        // 无K线源的标的给出友好提示（v2.48：TradingView 已覆盖外汇/期货/
                        // 贵金属，仅国债逆回购等极少数仍无K线）。报价仍正常显示在上方。
                        if mode == .kline && currentBars.isEmpty
                            && BulkCatalog.instrument(forCode: selected)?.effectiveHasKline == false {
                            VStack(spacing: 6) {
                                Image(systemName: "chart.xyaxis.line")
                                    .font(.system(size: 24))
                                    .foregroundStyle(.tertiary)
                                Text(L10n.t("该标的暂无K线数据"))
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(.secondary)
                                Text(L10n.t("该类别仅提供实时报价，K线数据暂不可用"))
                                    .font(.system(size: 11))
                                    .foregroundStyle(.tertiary)
                            }
                            .frame(width: geo.size.width, height: max(geo.size.height, 200))
                            .offset(y: -72)   // 抬到主图区中央，避开底部成交额副图标题
                            .allowsHitTesting(false)
                        }

                        // 分区标题栏（指标/成交额/港股通持仓，带折叠）+ 副图刻度
                        if mode == .kline {
                            ChartPanelsOverlay(layout: panelLayout, bars: currentBars,
                                               holdings: store.bridge?.holdings[selected] ?? [],
                                               viewport: viewport, palette: palette,
                                               dark: colorScheme == .dark,
                                               indicator: indicator,
                                               indicatorSeries: indicatorSeries,
                                               showVolume: $showVolume, showHolding: $showHolding,
                                               showIndicator: $showIndicator)
                                .frame(width: geo.size.width, height: max(geo.size.height, 200))
                        }

                        if showCrosshair, let tip = tooltipRows {
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach(Array(tip.enumerated()), id: \.offset) { _, row in
                                    HStack(spacing: 4) {
                                        Text(row.label)
                                            .foregroundStyle(.secondary)
                                        Text(row.value)
                                            .foregroundStyle(row.tinted ?? Color.primary)
                                    }
                                    .font(.system(size: 11, weight: .medium))
                                }
                            }
                            .padding(8)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                            .padding(12)
                            .allowsHitTesting(false)
                        }
                    }
                    // hover 挂在整个图表容器上（而非 MTKView 单层）：
                    // 鼠标移到折叠条/按钮上时十字光标不再突然熄灭再点亮，避免绘图区视觉抖动。
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let p):
                            viewport.cursor = cursorSlot(x: p.x, width: geo.size.width)
                            showCrosshair = true
                        case .ended:
                            viewport.cursor = nil
                            showCrosshair = false
                        }
                    }
                    // v3.43：K 线区右键菜单——前复权/后复权/除权三档，当前档打勾。
                    // 与自选行一致用 SwiftUI contextMenu（非 NSMenu.popUp 模态循环，
                    // 不会吞掉方向键监听）。切档触发 Python 工具重建数据后自动 reload。
                    .contextMenu {
                        Section {
                            ForEach(KlineAdjustMode.allCases) { m in
                                Button {
                                    applyKlineMode(m)
                                } label: {
                                    Label(m.title, systemImage: m.icon)
                                }
                            }
                        } header: {
                            Text(L10n.t("复权方式 · 当前：%@", String(describing: (klineMode.title))))
                        }
                    }
                }

                Divider()
                // 相关新闻区：图表下方分割出的面板，5 行 2 列，点击标题打开原生阅读窗口。
                NewsPanel(items: store.news(selected),
                          onSelect: { NewsReaderWindowManager.shared.open(item: $0) },
                          collapsed: $newsCollapsed)
                }
                } else {
                    // 市场新闻：以标签形式覆盖 K线工作区（报价头仍保留在上方）
                    MarketNewsPanel(onBackToChart: { workspaceTab = .chart }, keyNav: keyNav)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                }
            }
        } else {
            VStack(spacing: 12) {
                // v2.61：区分「刚加入、正在补齐数据」与「确实无数据」。
                // 休市日/新股加入后，刷新进程需异步拉最近交易日的收盘价与K线（约数秒），
                // 此前给出明确的加载中反馈，避免用户误以为功能失效。
                let isPending = store.watchlist.contains { $0.code == selected }
                Image(systemName: isPending ? "arrow.triangle.2.circlepath" : "chart.line.downtrend.xyaxis")
                    .font(.system(size: 32)).foregroundStyle(.secondary)
                Text(isPending ? L10n.t("「%@」行情数据准备中…", String(describing: (selected.uppercased()))) : L10n.t("「%@」暂无行情数据", String(describing: (selected.uppercased()))))
                    .font(.system(size: 14, weight: .medium))
                Text(store.lastError ?? (isPending
                    ? L10n.t("新标的正在从行情源获取最近交易日数据，请稍候，将自动显示。")
                    : L10n.t("该标的不在当前行情源中。请从左侧自选列表选择标的，或用添加功能将其加入自选。")))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
                Button(L10n.t("刷新行情")) { store.reload() }
                    .buttonStyle(.borderedProminent)
            }
            .onAppear {
                // v2.61：仅当选中项「已不在自选清单」时才回退（如添加弹窗里点选但未真正加入）。
                // 旧逻辑用 first(where: hasData) 判断，会把「刚加入、数据还在异步补齐」的新标的
                // 误判为无数据而跳回第一只 —— 用户看到的就是「添加后没反应/跳到别的股」。
                // 新标的虽暂未就绪但确在 watchlist 中，应停留等待刷新进程补齐后自动重绘。
                let inWatchlist = store.watchlist.contains { $0.code == selected }
                if !inWatchlist,
                   let first = store.watchlist.first(where: { store.hasData($0.code) })?.code,
                   first != selected {
                    DispatchQueue.main.async {
                        selected = first
                        viewport = ChartViewport()
                    }
                }
            }
        }
    }

    @State private var baseZoom: Float = 1
    @State private var startPan: Float = 1   // 默认停在最新端（ChartViewport.pan = 1）

    // MARK: - 控制栏：模式 / 周期 / 指标 + 状态 + 刷新
    //
    // v2.56：三组控件统一为同一套分段控件样式（此前系统 segmented 与手工 Button 组混用，
    // 视觉不统一）；删掉占掉三分之一宽度的长操作提示，改由工具栏问号按钮承载；
    // 右侧只保留「可见根数」状态徽标与刷新图标按钮，保持一行的紧凑与克制。
    private var controlBar: some View {
        HStack(spacing: 8) {
            SegmentedStrip(items: ChartMode.allCases,
                           title: { L10n.t($0.rawValue) },
                           selection: $mode,
                           minWidth: 34,
                           secondaryColor: workTheme.secondary,
                           trackColor: workTheme.stripTrack)

            if mode == .kline {
                SegmentedStrip(items: BarPeriod.allCases,
                               title: { $0.rawValue.replacingOccurrences(of: "K", with: "") },
                               selection: $period,
                               onSelect: { _ in viewport = ChartViewport() },
                               minWidth: 26,
                               secondaryColor: workTheme.secondary,
                               trackColor: workTheme.stripTrack)

                SegmentedStrip(items: indicatorStripItems,
                               title: { $0.title },
                               selection: indicatorSelectionBinding,
                               minWidth: 28,
                               secondaryColor: workTheme.secondary,
                               trackColor: workTheme.stripTrack)
            }

            Spacer(minLength: 12)

            if mode == .kline {
                // 可见根数：常驻但弱化，避免与主数据争夺注意力
                HStack(spacing: 3) {
                    Image(systemName: "chart.bar.xaxis")
                        .font(.system(size: 9))
                        .foregroundStyle(workTheme.tertiary)
                    Text(L10n.t("%@ 根", String(describing: (viewport.window(currentBars.count).count))))
                        .font(Typo.micro.monoFont())
                        .foregroundStyle(workTheme.secondary)
                }
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Capsule().fill(workTheme.tertiary.opacity(0.18)))
                .help(L10n.t("当前可见 K 线根数（滚轮或 Z/X 缩放）"))

                // v3.43：复权档位标签（点击循环切换 / 图表区右键可选三档）
                Button {
                    cycleKlineMode()
                } label: {
                    HStack(spacing: 3) {
                        if klineModeBusy {
                            ProgressView().controlSize(.mini).frame(width: 9, height: 9)
                        }
                        Text(klineMode == .qfq ? L10n.t("前复权") : klineMode == .hfq ? L10n.t("后复权") : L10n.t("除权"))
                            .font(Typo.micro.monoFont())
                            .foregroundStyle(klineMode == .qfq ? workTheme.secondary : Color.accentColor)
                    }
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Capsule().fill(
                    (klineMode == .qfq ? workTheme.tertiary : Color.accentColor).opacity(0.18)))
                .help(L10n.t("K 线复权档位：%@（点击切换 / 图表右键选三档）\n%@", String(describing: (klineMode.title)), String(describing: (klineMode.detail))))
            }

            Button {
                store.reload()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(workTheme.secondary)
            }
            .buttonStyle(.plain)
            .help(L10n.t("刷新实时行情"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(workTheme.background)
        .overlay(alignment: .bottom) {
            Rectangle().fill(workTheme.hairline).frame(height: 0.5)
        }
    }

    /// 指标分段项：「无」用 nil 表示关闭指标区。
    private struct IndicatorStripItem: Hashable, Identifiable {
        let title: String
        let kind: IndicatorKind?
        var id: String { title }
    }

    private var indicatorStripItems: [IndicatorStripItem] {
        [IndicatorStripItem(title: L10n.t("无"), kind: nil)]
            + IndicatorKind.allCases.map { IndicatorStripItem(title: $0.label, kind: $0) }
    }

    /// 指标分段控件的选中绑定（nil 表示「无」）。
    private var indicatorSelectionBinding: Binding<IndicatorStripItem> {
        Binding {
            indicatorStripItems.first { $0.kind == indicator } ?? indicatorStripItems[0]
        } set: { item in
            indicator = item.kind
            showIndicator = true
            IndicatorKind.persistSelection(item.kind)
        }
    }

    /// 把桥接 captured_at（含时区、精确到秒）格式化为本地 "MM-dd HH:mm:ss"。
    private func refreshedAtString(_ iso: String?) -> String {
        guard let iso else { return "—" }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = f.date(from: iso) ?? ISO8601DateFormatter().date(from: iso)
        guard let date else { return iso }
        let df = DateFormatter(); df.dateFormat = "MM-dd HH:mm:ss"
        return df.string(from: date)
    }

    /// 行情头部。
    ///
    /// v2.56 排版分级：名称/代码（标题级）→ 价格（唯一的主视觉）→ 涨跌（关键指标）
    /// → OHLC/量/PE（次级数据，标签更弱、数值等宽对齐）。
    /// 数值一律等宽，避免行情跳动时左右抖动。
    private func quoteHeader(_ q: Quote, synthetic: Bool, asOf: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            // v3.49：K 线区域左上角、股票名称左上方的笔记本图标（与右键「笔记」同源入口）
            HStack(alignment: .top, spacing: 6) {
                Button {
                    let display = q.name.isEmpty ? selected.uppercased() : q.name
                    StockNotesWindowManager.shared.open(code: selected, name: display)
                } label: {
                    Image(systemName: "note.text")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(hasCurrentNote ? Color.accentColor : workTheme.tertiary)
                        .overlay(alignment: .topTrailing) {
                            if hasCurrentNote {
                                Circle().fill(Color.accentColor)
                                    .frame(width: 4, height: 4)
                                    .offset(x: 2, y: -2)
                            }
                        }
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.plain)
                .help(hasCurrentNote
                      ? L10n.t("查看/编辑 %@ 笔记（已有笔记）", String(describing: (selected.uppercased())))
                      : L10n.t("为 %@ 添加笔记", String(describing: (selected.uppercased()))))
                VStack(alignment: .leading, spacing: 1) {
                    Text(q.name)
                        .font(Typo.title.font())
                        .lineLimit(1)
                    if synthetic {
                        Text(L10n.t("离线快照 · %@", String(describing: (asOf))))
                            .font(Typo.micro.font()).foregroundStyle(.orange)
                    }
                }
            }

            // 代码 + 刷新时间：退居元信息层级
            VStack(alignment: .leading, spacing: 1) {
                Text(selected.uppercased())
                    .font(Typo.micro.monoFont())
                    .foregroundStyle(workTheme.tertiary)
                HStack(spacing: 3) {
                    Image(systemName: "clock.arrow.circlepath").font(.system(size: 8))
                    Text(L10n.t("刷新 %@", String(describing: (refreshedAtString(store.bridge?.captured_at)))))
                        .font(Typo.micro.monoFont())
                }
                .foregroundStyle(workTheme.tertiary)
            }

            // 价格：全局唯一的主视觉焦点
            Text(String(format: "%.2f", q.price))
                .font(Typo.hero.monoFont())
                .foregroundStyle(q.change_percent >= 0 ? Color.red : Color.green)

            // 涨跌：紧贴价格，量级次之但同色系强化
            Text(String(format: "%+.2f", q.change ?? 0))
                .font(Typo.metric.monoFont())
                .foregroundStyle(q.change_percent >= 0 ? Color.red : Color.green)
            Text(String(format: "%+.2f%%", q.change_percent))
                .font(Typo.metric.monoFont())
                .foregroundStyle(q.change_percent >= 0 ? Color.red : Color.green)

            Spacer(minLength: 16)

            ForEach([
                (L10n.t("开"), String(format: "%.2f", q.open)),
                (L10n.t("高"), String(format: "%.2f", q.high)),
                (L10n.t("低"), String(format: "%.2f", q.low)),
                (L10n.t("量"), String(format: "%.0f万", (q.volume ?? 0) / 10000)),
                ("PE", String(format: "%.1f", q.pe_ratio)),
            ], id: \.0) { k, v in
                VStack(alignment: .trailing, spacing: 1) {
                    Text(k)
                        .font(Typo.micro.font())
                        .foregroundStyle(workTheme.tertiary)
                    Text(v)
                        .font(Typo.label.monoFont())
                        .foregroundStyle(workTheme.secondary)
                }
                .frame(minWidth: 46, alignment: .trailing)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(workTheme.background)
    }

    // MARK: - Chart geometry wiring
    /// 当前周期聚合后的 K 线，图形与坐标刻度共用同一份数据，保证一一对应。
    /// 走 BridgeStore 缓存：悬停/滚轮高频重算时不再重复排序+聚合 ~2000 根 K 线。
    private var currentBars: [Bar] {
        store.bars(selected, period: period)
    }

    /// v2.56：渲染场景（把几何重建下沉到 ChartView 内部，SwiftUI 只传输入）。
    /// 这里只做廉价的组装（均为 O(1) 的缓存查询），不再在 body 求值期重建顶点。
    /// v3.40：按代码前缀选分时交易时段（A股240分钟/港股330分钟/美股跨午夜）。
    private func minuteSession(_ code: String) -> ChartGeometry.MinuteSession {
        let low = code.lowercased()
        if low.hasPrefix("hk") { return .hk }
        if low.hasPrefix("us") { return .us }
        return .aShare
    }

    private var chartScene: ChartScene {
        // 探针：body 每求值一次必过此处，故此计数即 SwiftUI 重渲染次数。
        MemProbe.bump("scene")
        var scene = ChartScene()
        switch mode {
        case .kline:
            scene.mode = .kline
            scene.bars = currentBars
            scene.viewport = viewport
            scene.layout = panelLayout
            scene.holdings = store.bridge?.holdings[selected] ?? []
            scene.indicator = indicatorSeries
        case .minute:
            scene.mode = .minute
            scene.minutes = store.minutes(selected)
            scene.prevClose = store.displayQuote(selected)?.quote.prev_close ?? 0
            scene.minuteSession = minuteSession(selected)
            scene.viewport = viewport
            scene.layout = panelLayout
        }
        scene.palette = palette
        scene.dataVersion = store.bridge?.captured_at ?? ""
        return scene
    }

    private func cursorSlot(x: CGFloat, width: CGFloat) -> Int {
        // 把屏幕位置先换算到 Metal 的 NDC，再按绘图区边界归一化，
        // 这样十字光标与鼠标位置、时间刻度三者严格对齐。
        let ndc = Float(x / width) * 2 - 1
        let t = CGFloat((ndc - ChartGeometry.plotLeft)
                        / (ChartGeometry.plotRight - ChartGeometry.plotLeft))
        let rel = min(max(t, 0), 1)

        if mode == .minute {
            // v3.40：分时 X 轴按真实时间映射（非点数均分），光标也要按时间反查，
            // 否则右侧留白区会把光标指到错误的数据点。
            let pts = store.minutes(selected)
            guard pts.count > 1, width > 0 else { return 0 }
            let session = minuteSession(selected)
            var best = 0
            var bestGap = CGFloat.greatestFiniteMagnitude
            for (i, p) in pts.enumerated() {
                let gap = abs(CGFloat(session.fraction(p.t)) - rel)
                if gap < bestGap { bestGap = gap; best = i }
            }
            return best
        }

        let n = currentBars.count
        guard n > 1, width > 0 else { return 0 }
        let visible = max(viewport.window(n).count, 1)
        return Int(rel * CGFloat(max(visible - 1, 0)))
    }

    /// tooltip 的一行：左侧标签 + 右侧数值，涨跌幅按红涨绿跌着色。
    private struct TipRow {
        let label: String
        let value: String
        var tinted: Color? = nil
    }

    private var tooltipRows: [TipRow]? {
        guard let c = viewport.cursor else { return nil }
        switch mode {
        case .kline:
            let bars = currentBars
            let (s, _) = viewport.window(bars.count)
            let idx = s + c
            guard idx >= 0, idx < bars.count else { return nil }
            let b = bars[idx]
            // 涨跌幅基准取前一根 K 线收盘；首根无前收则用开盘价，避免显示失真。
            let prevClose = idx > 0 ? bars[idx - 1].close : b.open
            let chg = prevClose > 0 ? (b.close - prevClose) / prevClose * 100 : 0
            let amountChg = b.close - prevClose
            let amplitude = prevClose > 0 ? (b.high - b.low) / prevClose * 100 : 0
            let tint: Color = chg >= 0 ? .red : .green
            return [
                TipRow(label: "\(period.rawValue)", value: b.date),
                TipRow(label: L10n.t("开"), value: String(format: "%.2f", b.open)),
                TipRow(label: L10n.t("高"), value: String(format: "%.2f", b.high)),
                TipRow(label: L10n.t("低"), value: String(format: "%.2f", b.low)),
                TipRow(label: L10n.t("收"), value: String(format: "%.2f", b.close),
                       tinted: b.close >= b.open ? .red : .green),
                TipRow(label: L10n.t("涨跌"), value: String(format: "%+.2f  %+.2f%%", amountChg, chg), tinted: tint),
                TipRow(label: L10n.t("成交量"), value: formatVolume(Double(b.volume))),
                TipRow(label: L10n.t("振幅"), value: String(format: "%.2f%%", amplitude)),
            ]
        case .minute:
            let pts = store.minutes(selected)
            guard c >= 0, c < pts.count else { return nil }
            let p = pts[c]
            let prev = store.displayQuote(selected)?.quote.prev_close ?? 0
            let chg = prev > 0 ? (p.p - prev) / prev * 100 : 0
            let tint: Color = chg >= 0 ? .red : .green
            let cumVol = p.cv - (c > 0 ? pts[c - 1].cv : 0)
            return [
                TipRow(label: L10n.t("时间"), value: "\(p.t.prefix(2)):\(p.t.suffix(2))"),
                TipRow(label: L10n.t("价"), value: String(format: "%.2f", p.p), tinted: tint),
                TipRow(label: L10n.t("涨跌"), value: String(format: "%+.2f%%", chg), tinted: tint),
                TipRow(label: L10n.t("均价"), value: String(format: "%.2f",
                    ChartGeometry.minuteAverage(p, session: minuteSession(selected)))),
                TipRow(label: L10n.t("分钟量"), value: formatVolume(cumVol)),
            ]
        }
    }

    /// 成交量格式化：A股原始单位为「手」（×100 股），港股/美股为股。按数值自适应万/亿。
    private func formatVolume(_ v: Double) -> String {
        guard v > 0 else { return "0" }
        if v >= 1e8 { return String(format: L10n.t("%.2f亿"), v / 1e8) }
        if v >= 1e4 { return String(format: L10n.t("%.2f万"), v / 1e4) }
        return String(format: "%.0f", v)
    }

    /// 鼠标滚轮缩放：delta>0 放大（zoom↑ 可见根数↓），连续滚动按 1.15 倍步进，钳制 0.25…8。
    private func handleWheel(_ delta: Float) {
        let steps = min(max(delta / 3, -4), 4)           // 抑制触控板惯性带来的跳变
        let factor = powf(1.15, steps)
        viewport.zoom = min(max(viewport.zoom * factor, 0.25), 8)
        baseZoom = viewport.zoom                          // 与 MagnifyGesture 共享基准
    }

    /// v2.54：K线键盘导航。←→ 移动相邻K线、↑↓ 微调横线、Z/X 缩放、0 复位。
    /// 底层纯逻辑在 Core.ChartViewport，Metal/tooltip 随 viewport 自动联动。
    private func handleChartKey(_ action: ChartKeyAction) {
        let barCount = currentBars.count
        guard barCount > 0 else { return }
        switch action {
        case .moveCursor(let d):
            viewport.cursor = viewport.moveCursor(d, barCount: barCount)
            showCrosshair = viewport.cursor != nil
        case .moveVertical(let step):
            if viewport.cursor == nil { viewport.cursor = viewport.window(barCount).count / 2 }
            showCrosshair = true
            viewport.cursorYOffset = min(max(viewport.cursorYOffset + Float(step) * 0.02, -0.4), 0.4)
        case .zoomIn:
            viewport.zoom = viewport.zoomed(1.15)
            baseZoom = viewport.zoom
        case .zoomOut:
            viewport.zoom = viewport.zoomed(1 / 1.15)
            baseZoom = viewport.zoom
        case .reset:
            viewport.cursorYOffset = 0
            viewport.zoom = 1
            baseZoom = 1
            // v2.57：原先只复位缩放，平移仍停在原处，「复位视图」名不副实。
            viewport.pan = 1
            startPan = 1
        }
    }

    private var timeString: String {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        return store.lastUpdate.map { f.string(from: $0) } ?? "—"
    }
}
