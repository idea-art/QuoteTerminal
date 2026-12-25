import AppKit
import MetalKit
import Core

/// 原生 Metal 热力图窗口（替代 WKWebView 版 TradingView）。
/// 数据流：磁盘缓存秒开 → 后台刷新东财 clist → treemap 布局 → Metal 实例化渲染。
final class HeatmapWindowController: NSWindowController, NSWindowDelegate {

    private let market: HeatmapMarket
    private var snapshot: HeatmapSnapshot?
    private var tiles: [HeatmapTile] = []
    private var groups: [HeatmapGroup] = []
    private var palette: [RGB] = HeatmapPalette.eastmoney
    private var useEastmoneyPalette = true

    /// 用户选择的首选数据源（跨窗口/启动持久化）。
    private static let sourceDefaultsKey = "QuoteTerminal.heatmap.source"
    private var preferredSource: HeatmapLoader.Source = {
        if let raw = UserDefaults.standard.string(forKey: sourceDefaultsKey),
           let s = HeatmapLoader.Source(rawValue: raw) { return s }
        return HeatmapLoader.defaultSource
    }()
    /// 上一次实际取数成功的数据源（可能因降级与首选不同）。
    private var actualSource: HeatmapLoader.Source?

    private let renderer: HeatmapMetalRenderer?
    private let mtkView: HeatmapMTKView
    private let coordinator: HeatmapViewCoordinator
    private var refreshTimer: Timer?
    /// v2.45 底部 Legend 展示区：位于热力图画布之外的细黑边，hover 时动态显示个股信息。
    private let legendBar = NSView()
    private let legendIcon = NSTextField(labelWithString: "◉")
    private let legendLabel = LegendTextView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let emptyLabel = NSTextField(labelWithString: "")
    /// Legend 条高度（画布之外的黑边区域）：v2.45 由 46 收窄到 30，文本在内部垂直居中。
    private let legendHeight: CGFloat = 30

    init(market: HeatmapMarket) {
        self.market = market
        let r = try? HeatmapMetalRenderer()
        self.renderer = r
        let v = HeatmapMTKView(frame: NSRect(x: 0, y: 0, width: 1180, height: 760))
        v.device = r?.device
        v.colorPixelFormat = .bgra8Unorm
        v.enableSetNeedsDisplay = true
        v.isPaused = true
        // 同 ChartView：热力图渲染亦无 drawable 读回，framebufferOnly=true 可释放 CPU 侧副本。
        v.framebufferOnly = true
        v.clearColor = MTLClearColor(red: 0.075, green: 0.086, blue: 0.105, alpha: 1)
        self.mtkView = v
        self.coordinator = HeatmapViewCoordinator()

        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 800),
                           styleMask: [.titled, .closable, .miniaturizable, .resizable],
                           backing: .buffered, defer: false)
        win.title = L10n.t("%@ · 热力图（红涨绿跌 · 原生）", String(describing: (market.label)))
        win.contentMinSize = NSSize(width: 720, height: 520)
        win.center()
        super.init(window: win)
        win.delegate = self

        // 工具栏：市场切换 / 配色 / 刷新 / 复位（复位暂为刷新视图）
        let tb = NSToolbar(identifier: "HeatmapToolbar")
        tb.displayMode = .iconAndLabel
        let tbd = HeatmapToolbarDelegate(owner: self)
        tb.delegate = tbd
        self.toolbarDelegate = tbd
        win.toolbar = tb

        // 组装视图：v2.44 改为「热力图画布 + 画布外底部 Legend 黑边」两段式布局。
        // MTKView 只占上方区域，底部 legendHeight 是独立 NSView，不再是浮在画布上的 tooltip。
        let container = NSView(frame: win.contentLayoutRect)
        container.autoresizingMask = [.width, .height]
        let canvasFrame = NSRect(x: 0, y: legendHeight,
                                 width: container.bounds.width,
                                 height: max(1, container.bounds.height - legendHeight))
        v.frame = canvasFrame
        v.autoresizingMask = [.width, .height]
        container.addSubview(v)

        // 底部 Legend 黑边（画布之外，不遮挡任何色块）
        legendBar.frame = NSRect(x: 0, y: 0, width: container.bounds.width, height: legendHeight)
        legendBar.autoresizingMask = [.width]
        legendBar.wantsLayer = true
        legendBar.layer?.backgroundColor = NSColor(red: 0.035, green: 0.042, blue: 0.055, alpha: 1).cgColor
        let topLine = NSView(frame: NSRect(x: 0, y: legendHeight - 1, width: container.bounds.width, height: 1))
        topLine.autoresizingMask = [.width, .minYMargin]
        topLine.wantsLayer = true
        topLine.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.5).cgColor
        legendBar.addSubview(topLine)

        // 图标与文本都在 legendHeight 内垂直居中（LegendTextView 自行按测量高度居中绘制）。
        let iconSize: CGFloat = 18
        legendIcon.frame = NSRect(x: 12,
                                  y: (legendHeight - iconSize) / 2,
                                  width: iconSize, height: iconSize)
        legendIcon.font = NSFont.systemFont(ofSize: 14, weight: .medium)
        legendIcon.textColor = .tertiaryLabelColor
        legendIcon.alignment = .center
        legendBar.addSubview(legendIcon)

        // 主文本占左侧，右侧留给状态摘要；避免状态文字与画布左上角的 hover 行业标签重叠。
        let statusW: CGFloat = 400
        legendLabel.frame = NSRect(x: 36, y: 0,
                                   width: max(120, container.bounds.width - 52 - statusW),
                                   height: legendHeight)
        legendLabel.autoresizingMask = [.width]
        legendBar.addSubview(legendLabel)
        container.addSubview(legendBar)
        showLegend(nil)   // 初始占位提示

        // v2.45：状态摘要移入底部 Legend 条右端，画布内不再有常驻文字，
        // 否则 hover 时浮动行业标签（位于行业块左上角）会与其叠在一起。
        let statusH: CGFloat = 16
        statusLabel.frame = NSRect(x: container.bounds.width - statusW - 12,
                                   y: (legendHeight - statusH) / 2,
                                   width: statusW, height: statusH)
        statusLabel.font = NSFont.systemFont(ofSize: 10.5)
        statusLabel.textColor = .tertiaryLabelColor
        statusLabel.alignment = .right
        statusLabel.lineBreakMode = .byTruncatingHead
        statusLabel.autoresizingMask = [.minXMargin]
        legendBar.addSubview(statusLabel)

        // 无数据占位：首次无缓存且联网失败时，给出友好提示而非全黑画布
        emptyLabel.stringValue = L10n.t("暂无行情数据\n正在连接 TradingView 数据源…")
        emptyLabel.font = NSFont.systemFont(ofSize: 15, weight: .medium)
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.maximumNumberOfLines = 2
        emptyLabel.autoresizingMask = [.width, .height]
        emptyLabel.frame = canvasFrame
        emptyLabel.isHidden = true
        container.addSubview(emptyLabel)

        win.contentView = container

        coordinator.renderer = r
        coordinator.onHover = { [weak self] tile in self?.showLegend(tile) }
        coordinator.onClick = { [weak self] tile in self?.openStock(tile) }
        v.delegate = coordinator
        v.coordinator = coordinator
        // 鼠标跟踪区：让 mouseMoved 在视图内持续触发
        v.addTrackingArea(NSTrackingArea(rect: v.bounds,
            options: [.activeAlways, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
            owner: v, userInfo: nil))

        refreshSourceToolbarItem()
        loadData(initial: true)
        // 交易时段 60s 刷新；幂等，窗口关闭时失效
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.loadData(initial: false)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    private var toolbarDelegate: HeatmapToolbarDelegate?

    deinit { refreshTimer?.invalidate() }

    func windowWillClose(_ notification: Notification) {
        refreshTimer?.invalidate(); refreshTimer = nil
        mtkView.delegate = nil
        HeatmapWindowManager.shared.remove(self)
    }

    // MARK: - 数据加载（缓存优先）

    private func loadData(initial: Bool) {
        let loader = HeatmapLoader.shared
        let src = preferredSource
        var hasData = false
        // 1) 先显示缓存（秒开，按当前首选源读专属缓存）
        if initial, let cached = loader.cached(market, source: src) {
            apply(snapshot: cached, source: L10n.t("离线缓存"))
            hasData = true
        }
        if !hasData {
            statusLabel.stringValue = L10n.t("正在加载 %@ 行情…（数据源：%@）", String(describing: (market.label)), String(describing: (src.label)))
            emptyLabel.isHidden = false
        }
        // 2) 后台刷新
        let age = loader.cacheAge(market, source: src)
        if !initial || age > 30 {
            if hasData { statusLabel.stringValue = L10n.t("正在更新 %@ 行情…（%@）", String(describing: (market.label)), String(describing: (src.label))) }
            loader.refresh(market, preferred: src) { [weak self] snap in
                guard let self else { return }
                if let snap {
                    self.apply(snapshot: snap, source: L10n.t("实时"))
                } else if self.snapshot == nil {
                    // 无任何数据（首次且联网失败）：显示空状态
                    self.statusLabel.stringValue = L10n.t("连接数据源失败，请检查网络后点「刷新」")
                    self.emptyLabel.stringValue = L10n.t("暂无行情数据\n连接 %@ 失败，可点工具栏「数据源」切换后重试", String(describing: (src.label)))
                    self.emptyLabel.isHidden = false
                } else {
                    // 有旧数据：保留并明确标注离线
                    self.statusLabel.stringValue = L10n.t("离线缓存 · 更新失败（将在下轮重试）")
                }
            }
        }
    }

    private func apply(snapshot: HeatmapSnapshot, source: String) {
        self.snapshot = snapshot
        emptyLabel.isHidden = true
        // v3.45：旧磁盘缓存里可能仍存着 GOOGL/GOOG/GOOGM/GOOGN 等多类别股，
        // 显示前统一归并，保证「一个公司一个市值」不依赖刷新是否成功。
        let cleaned = HeatmapCompanyDeduper.dedupe(snapshot.stocks, market: market)
        let stocks = Array(cleaned.prefix(HeatmapLoader.displayTop(market)))
        let detailed = Treemap.layoutDetailed(stocks, palette: palette, range: 10)
        self.tiles = detailed.tiles
        self.groups = detailed.groups
        // 实际取数源（snapshot 记录），与首选源不同则标注降级
        let actual = snapshot.source.flatMap { HeatmapLoader.Source(rawValue: $0) }
        self.actualSource = actual
        let srcText: String
        if let actual, actual != preferredSource {
            srcText = L10n.t("%@·%@（首选%@降级）", String(describing: (source)), String(describing: (actual.label)), String(describing: (preferredSource.label)))
        } else {
            srcText = "\(source)·\(actual?.label ?? preferredSource.label)"
        }
        let dateFmt = DateFormatter()
        dateFmt.dateFormat = "MM-dd HH:mm"
        let ts = dateFmt.string(from: Date(timeIntervalSince1970: snapshot.updatedAt))
        statusLabel.stringValue = L10n.t("%@ · %@只 / %@板块 · %@ · 面积=市值", String(describing: (srcText)), String(describing: (stocks.count)), String(describing: (groups.count)), String(describing: (ts)))
        // 按当前数据重建字形图集（含中文公司名 + 行业名），有字符集合签名缓存，不会重复构建
        renderer?.prepareGlyphs(for: tiles)
        coordinator.clearHover()
        coordinator.tiles = tiles
        coordinator.groups = groups
        showLegend(nil)
        mtkView.setNeedsDisplay(mtkView.bounds)
    }

    @objc func reload() { loadData(initial: false) }

    /// 更新工具栏「数据源」按钮标题为当前首选源。
    private func refreshSourceToolbarItem() {
        guard let item = window?.toolbar?.items.first(where: {
            $0.itemIdentifier.rawValue == "source"
        }) else { return }
        item.title = L10n.t("数据源：%@", String(describing: (preferredSource.label)))
    }

    /// 循环切换首选数据源（TV→新浪→东财），持久化并立即按新源重新加载。
    @objc func cycleSource() {
        preferredSource = preferredSource.next()
        UserDefaults.standard.set(preferredSource.rawValue,
                                  forKey: Self.sourceDefaultsKey)
        refreshSourceToolbarItem()
        // 清空当前数据，避免显示上一数据源的残留；按新源重新拉取
        snapshot = nil
        tiles = []
        groups = []
        coordinator.clearHover()
        coordinator.tiles = []
        coordinator.groups = []
        showLegend(nil)
        statusLabel.stringValue = L10n.t("已切换到数据源：%@ · 正在加载…", String(describing: (preferredSource.label)))
        emptyLabel.stringValue = L10n.t("正在连接 %@…", String(describing: (preferredSource.label)))
        emptyLabel.isHidden = false
        mtkView.setNeedsDisplay(mtkView.bounds)
        loadData(initial: true)
    }

    @objc func togglePalette() {
        useEastmoneyPalette.toggle()
        palette = useEastmoneyPalette ? HeatmapPalette.eastmoney : HeatmapPalette.watchlist
        if let snap = snapshot {
            apply(snapshot: snap, source: useEastmoneyPalette ? L10n.t("东财色阶") : L10n.t("自选股色阶"))
        }
    }

    @objc func switchMarket(_ sender: NSToolbarItem) {
        let target: HeatmapMarket
        switch sender.itemIdentifier.rawValue {
        case "mkA": target = .a
        case "mkHK": target = .hk
        case "mkUS": target = .us
        default: return
        }
        guard target != market else { return }
        // 关掉自己，打开目标市场窗口
        window?.close()
        HeatmapWindowManager.shared.open(market: target)
    }

    /// 底部 Legend 展示区内容：hover 个股时显示完整信息；离开时显示占位提示。
    /// 涨红绿跌按 A股惯例着色，与色阶一致。
    private func showLegend(_ tile: HeatmapTile?) {
        guard let t = tile else {
            legendIcon.stringValue = "◉"
            legendIcon.textColor = .tertiaryLabelColor
            legendLabel.text = NSAttributedString(
                string: L10n.t("悬停色块查看个股详情并高亮所属行业 · 点击色块打开 MSN 财经个股页"),
                attributes: [.font: NSFont.systemFont(ofSize: 12.5, weight: .regular),
                             .foregroundColor: NSColor.tertiaryLabelColor])
            return
        }
        let s = t.stock
        let cap = s.marketCap >= 1e8 ? String(format: L10n.t("%.0f亿"), s.marketCap / 1e8)
                                     : String(format: L10n.t("%.0f万"), s.marketCap / 1e4)
        let up = s.changePct >= 0
        let pctText = String(format: "%+.2f%%", s.changePct)
        let text = L10n.t("%@   %@   %@   市值 %@   业务类型：%@", String(describing: (s.name)), String(describing: (s.code.uppercased())), String(describing: (pctText)), String(describing: (cap)), String(describing: (s.sector)))
        let attr = NSMutableAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
        func style(_ sub: String, font: NSFont, color: NSColor) {
            if let r = text.range(of: sub) {
                attr.addAttributes([.font: font, .foregroundColor: color],
                                   range: NSRange(r, in: text))
            }
        }
        style(s.name, font: NSFont.systemFont(ofSize: 13, weight: .semibold), color: .labelColor)
        style(pctText, font: NSFont.systemFont(ofSize: 13, weight: .semibold),
              color: up ? NSColor.systemRed : NSColor.systemGreen)
        style(L10n.t("业务类型：%@", String(describing: (s.sector))),
              font: NSFont.systemFont(ofSize: 12.5, weight: .medium), color: .labelColor)
        legendLabel.text = attr
        legendIcon.stringValue = up ? "▲" : "▼"
        legendIcon.textColor = up ? .systemRed : .systemGreen
    }

    private func openStock(_ tile: HeatmapTile) {
        // v3.44：三市场统一打开 MSN 财经。A 股与港股、美股走同一解析入口，
        // autosuggest 偶发 429/503 由 MsnFinanceLink 内部重试 + 磁盘缓存兜底；
        // 仍失败（如北交所无个股页）时也只跳 MSN 域内搜索页，绝不再降级腾讯自选股。
        let code = tile.stock.code
        let name = tile.stock.name.isEmpty ? code.uppercased() : tile.stock.name
        let msnKey = HeatmapStockLink.symbol(for: code, market: market)
        let windowTitle = L10n.t("%@ · MSN 财经", String(describing: (name)))
        Task {
            let resolved = await MsnFinanceLink.resolve(code: msnKey)
            let url = resolved ?? MsnFinanceLink.fallbackURL(code: msnKey)
            await MainActor.run {
                guard let url else { return }
                ExternalWebWindowManager.shared.open(url: url, title: windowTitle)
            }
        }
    }
}

/// 底部 Legend 的只读文本视图：按富文本实测高度在自身 bounds 内**垂直居中**绘制。
/// NSTextField 在高度收紧后仍会按自身基线绘制，细条里容易偏上；此处显式计算 y 更可靠。
private final class LegendTextView: NSView {
    var text: NSAttributedString = NSAttributedString(string: "") {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        let maxSize = NSSize(width: bounds.width, height: .greatestFiniteMagnitude)
        let measured = text.boundingRect(with: maxSize,
                                         options: [.usesLineFragmentOrigin, .usesFontLeading],
                                         context: nil).size
        let h = min(bounds.height, measured.height)
        let rect = NSRect(x: 0, y: (bounds.height - h) / 2,
                          width: bounds.width, height: h)
        text.draw(in: rect)
    }
}

// MARK: - MTKView 交互协调器

fileprivate final class HeatmapViewCoordinator: NSObject, MTKViewDelegate {
    weak var renderer: HeatmapMetalRenderer?
    var tiles: [HeatmapTile] = []
    var groups: [HeatmapGroup] = []
    var onHover: ((HeatmapTile?) -> Void)?
    var onClick: ((HeatmapTile) -> Void)?
    private var hovered: HeatmapTile?

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        view.setNeedsDisplay(view.bounds)
    }

    func draw(in view: MTKView) {
        guard let r = renderer else { return }
        let sz = view.bounds.size
        var rects = r.rectInstances(for: tiles, hovered: hovered, viewSize: sz)
        var glyphs = r.glyphInstances(for: tiles, viewSize: sz)
        // 行业分隔线常驻（结构参考 TradingView grouping=sector），但**行业标签默认不显示**。
        if !groups.isEmpty {
            rects.append(contentsOf: r.groupBorderInstances(for: groups, viewSize: sz))
        }
        // v2.45：仅 hover 个股时，浮动显示其所属行业的标签 + 高亮该板块全部色块。
        if let h = hovered, let g = groups.first(where: { $0.sector == h.stock.sector }) {
            rects.append(contentsOf: r.sectorHighlightInstances(for: tiles,
                                                                 sector: g.sector, viewSize: sz))
            let labels = r.groupLabelInstances(for: [g], viewSize: sz)
            rects.append(contentsOf: labels.bars)
            glyphs.append(contentsOf: labels.glyphs)
        }
        r.draw(rects: rects, glyphs: glyphs, into: view)
    }

    /// 由 MTKView 子类转发鼠标移动，做命中测试并更新 hover。
    func handleMouseMoved(_ point: NSPoint, in view: NSView) {
        let p = view.convert(point, from: nil)
        let bounds = view.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }
        let nx = Double(p.x / bounds.width)
        let ny = Double(1 - p.y / bounds.height)
        let hit = Treemap.hitTest(tiles, at: (nx, ny))
        if hit?.stock.code != hovered?.stock.code {
            hovered = hit
            onHover?(hit)
            view.setNeedsDisplay(view.bounds)
        }
    }

    func handleMouseExited(_ view: NSView) {
        if hovered != nil {
            hovered = nil
            onHover?(nil)
            view.setNeedsDisplay(view.bounds)
        }
    }

    /// 数据源切换 / 数据刷新后清掉旧快照的 hover，避免高亮到已不存在的行业。
    func clearHover() { hovered = nil }

    func handleClick() {
        if let hovered { onClick?(hovered) }
    }
}

/// MTKView 子类：接收鼠标事件并转发给协调器（NSObject 本身无 mouseMoved）。
final class HeatmapMTKView: MTKView {
    fileprivate weak var coordinator: HeatmapViewCoordinator?

    override func mouseMoved(with event: NSEvent) {
        coordinator?.handleMouseMoved(event.locationInWindow, in: self)
    }

    override func mouseExited(with event: NSEvent) {
        coordinator?.handleMouseExited(self)
    }

    override func mouseDown(with event: NSEvent) {
        coordinator?.handleClick()
    }
}

// MARK: - 工具栏

private final class HeatmapToolbarDelegate: NSObject, NSToolbarDelegate {
    weak var owner: HeatmapWindowController?
    init(owner: HeatmapWindowController) { self.owner = owner }

    private let ids: [NSToolbarItem.Identifier] = [
        .init("mkA"), .init("mkHK"), .init("mkUS"),
        .init("source"), .init("palette"), .init("reload")
    ]
    func toolbar(_ tb: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let it = NSToolbarItem(itemIdentifier: id)
        switch id.rawValue {
        case "mkA":  it.title = L10n.t("A股"); it.image = NSImage(systemSymbolName: "a.circle", accessibilityDescription: nil)
        case "mkHK": it.title = L10n.t("港股"); it.image = NSImage(systemSymbolName: "h.circle", accessibilityDescription: nil)
        case "mkUS": it.title = L10n.t("美股"); it.image = NSImage(systemSymbolName: "u.circle", accessibilityDescription: nil)
        case "source": it.title = L10n.t("数据源"); it.image = NSImage(systemSymbolName: "database", accessibilityDescription: nil)
        case "palette": it.title = L10n.t("配色"); it.image = NSImage(systemSymbolName: "paintpalette", accessibilityDescription: nil)
        case "reload": it.title = L10n.t("刷新"); it.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)
        default: return nil
        }
        switch id.rawValue {
        case "source":
            it.target = owner; it.action = #selector(HeatmapWindowController.cycleSource)
        case "palette":
            it.target = owner; it.action = #selector(HeatmapWindowController.togglePalette)
        case "reload":
            it.target = owner; it.action = #selector(HeatmapWindowController.reload)
        default:
            it.target = owner; it.action = #selector(HeatmapWindowController.switchMarket(_:))
        }
        return it
    }
    func toolbarDefaultItemIdentifiers(_ tb: NSToolbar) -> [NSToolbarItem.Identifier] { ids }
    func toolbarAllowedItemIdentifiers(_ tb: NSToolbar) -> [NSToolbarItem.Identifier] { ids }
    func toolbarSelectableItemIdentifiers(_ tb: NSToolbar) -> [NSToolbarItem.Identifier] { [] }
}

// MARK: - 全局窗口管理

final class HeatmapWindowManager {
    static let shared = HeatmapWindowManager()
    private var controllers: [HeatmapWindowController] = []
    /// v2.98：注入键盘监听，用于判断热力图窗口是否激活（原生独立窗口）。
    weak var keyNav: SidebarKeyNav?

    /// 热力图可见窗口是否为当前 key window（全局本地监听据此分流按键）。
    func isActive() -> Bool {
        controllers.contains { c in
            guard let w = c.window, w.isVisible else { return false }
            return NSApp.keyWindow === w
        }
    }

    /// v2.98：Esc 关闭当前激活的热力图窗口（走 windowWillClose 清理渲染树与引用）。
    @MainActor
    func closeActive() {
        guard let c = controllers.first(where: { ctl in
            guard let w = ctl.window, w.isVisible else { return false }
            return NSApp.keyWindow === w
        }) else { return }
        c.window?.close()
    }

    /// v2.98：绑定键盘监听（ContentView 启动时调用一次，窗口打开入口分散）。
    @MainActor
    func bindKeyNav(_ nav: SidebarKeyNav) {
        self.keyNav = nav
        nav.isHeatmapWindowActive = { [weak self] in self?.isActive() ?? false }
        nav.onHeatmapClose = { [weak self] in self?.closeActive() }
    }

    func open(market: HeatmapMarket) {
        if let existing = controllers.first(where: { $0.window?.title.contains(market.label) == true }) {
            existing.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let c = HeatmapWindowController(market: market)
        controllers.append(c)
        c.showWindow(nil)
        c.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    fileprivate func remove(_ c: HeatmapWindowController) {
        controllers.removeAll { $0 === c }
    }
}
