import Core
import SwiftUI
import AppKit

// MARK: - 市场排行榜窗口（v2.55）
//
// A股/港股走新浪公开榜单接口（服务端排序）；美股走新浪 US_CategoryService（服务端支持 chg/mktcap 排序），
// 网络失败时降级为热力图快照客户端排序。
// 双击行 → MSN 财经打开；右键 → 加入自选股 / 复制代码。

struct RankView: View {
    @ObservedObject private var l10n = L10n.shared
    let store: BridgeStore
    /// v2.94：统一键盘监听（由 RankWindowController 注入），方向键高亮 + 回车打开。
    var keyNav: SidebarKeyNav? = nil

    /// 上次查看的市场与维度（持久化，便于下次直接回到同一视图）。
    private static let marketKey = "rankLastMarket"
    private static let dimensionKey = "rankLastDimension"

    @State private var market: RankMarket
    @State private var dimension: RankDimension
    @State private var rows: [RankRow] = []
    @State private var loading = false
    @State private var status = ""
    @State private var toast: String?
    /// v2.94：键盘当前高亮行的 symbol（排行榜每行 id 唯一）。
    @State private var focusedID: String? = nil
    @Environment(\.colorScheme) private var colorScheme

    init(store: BridgeStore, keyNav: SidebarKeyNav? = nil) {
        self.store = store
        self.keyNav = keyNav
        let mRaw = UserDefaults.standard.string(forKey: RankView.marketKey) ?? ""
        let market = RankMarket(rawValue: mRaw) ?? .a
        let dRaw = UserDefaults.standard.string(forKey: RankView.dimensionKey) ?? ""
        let requested = RankDimension(rawValue: dRaw) ?? .gainers
        // 上次维度若不在该市场支持集合内（例如美股没有换手榜），回落到首个支持维度。
        let supported = RankDimension.supported(for: market)
        let dimension = supported.contains(requested) ? requested : (supported.first ?? .gainers)
        _market = State(initialValue: market)
        _dimension = State(initialValue: dimension)
    }

    private var palette: ChartPalette { colorScheme == .dark ? .dark : .light }

    private var upColor: Color {
        Color(red: Double(palette.up.0), green: Double(palette.up.1), blue: Double(palette.up.2))
    }
    private var downColor: Color {
        Color(red: Double(palette.down.0), green: Double(palette.down.1), blue: Double(palette.down.2))
    }

    var body: some View {
        let _ = l10n.resolved
        return VStack(spacing: 0) {
            bar
            Divider()
            content
            if let toast {
                Divider()
                Text(toast)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.vertical, 5)
            }
        }
        .frame(width: 900, height: 580)
        .task { load() }
        // v2.94：注册/清空键盘导航回调（复用统一 NSEvent 监听）。
        .onAppear {
            if let keyNav {
                keyNav.onRankMove = { [self] delta in moveFocus(delta) }
                keyNav.onRankOpen = { [self] in openFocused() }
            }
        }
        .onDisappear {
            keyNav?.onRankMove = nil
            keyNav?.onRankOpen = nil
        }
        .onChange(of: market) { _, _ in
            // 切换市场后维度必须落在该市场支持的集合内（美股无换手/成交额榜）。
            let supported = RankDimension.supported(for: market)
            if !supported.contains(dimension) { dimension = supported.first ?? .gainers }
            persistSelection()
            load()
        }
        .onChange(of: dimension) { _, _ in
            persistSelection()
            load()
        }
    }

    private func persistSelection() {
        UserDefaults.standard.set(market.rawValue, forKey: RankView.marketKey)
        UserDefaults.standard.set(dimension.rawValue, forKey: RankView.dimensionKey)
    }

    // MARK: 顶部控制条

    private var bar: some View {
        HStack(spacing: 12) {
            Picker("", selection: $market) {
                ForEach(RankMarket.allCases) { m in
                    Text(m.rawValue).tag(m)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 190)

            Picker("", selection: $dimension) {
                ForEach(RankDimension.supported(for: market)) { d in
                    Text(d.rawValue).tag(d)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 300)

            Button(L10n.t("刷新")) { load() }
                .font(.system(size: 12))
                .disabled(loading)

            Spacer()
            if loading { ProgressView().controlSize(.small) }
            Text(currencyNote)
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
            Text(status)
                .font(.system(size: 11)).monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
    }

    @ViewBuilder
    private var content: some View {
        if rows.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: "list.number")
                    .font(.system(size: 22)).foregroundStyle(.tertiary)
                Text(loading ? L10n.t("加载中…") : (status.isEmpty ? L10n.t("暂无数据") : status))
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 0) {
                headerRow
                Divider()
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(rows.enumerated()), id: \.element.id) { idx, row in
                                rowView(idx, row)
                                    .id(row.id) // v2.94：键盘滚动定位锚点
                                Divider().opacity(0.35)
                            }
                        }
                    }
                    .onChange(of: focusedID) { fid in
                        guard let fid else { return }
                        withAnimation(.easeOut(duration: 0.15)) {
                            proxy.scrollTo(fid, anchor: nil)
                        }
                    }
                }
            }
        }
    }

    private var headerRow: some View {
        HStack(spacing: 0) {
            Text("#").frame(width: 40, alignment: .leading)
            Text(L10n.t("名称")).frame(width: 170, alignment: .leading)
            Text(L10n.t("代码")).frame(width: 90, alignment: .leading)
            Text(L10n.t("现价")).frame(width: 90, alignment: .trailing)
            Text(L10n.t("涨跌幅")).frame(width: 90, alignment: .trailing)
            Text(L10n.t("成交额")).frame(width: 130, alignment: .trailing)
            Text(L10n.t("换手率")).frame(width: 80, alignment: .trailing)
            Text(L10n.t("市值")).frame(width: 120, alignment: .trailing)
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Color.secondary.opacity(0.08))
    }

    private func rowView(_ idx: Int, _ row: RankRow) -> some View {
        HStack(spacing: 0) {
            Text("\(idx + 1)")
                .frame(width: 40, alignment: .leading)
                .foregroundStyle(.tertiary)
                .font(.system(size: 11).monospacedDigit())
            Text(row.name)
                .frame(width: 170, alignment: .leading)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
            Text(row.code)
                .frame(width: 90, alignment: .leading)
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)
            Text(row.price > 0 ? formatPrice(row.price) : "—")
                .frame(width: 90, alignment: .trailing)
                .font(.system(size: 12).monospacedDigit())
            Text(String(format: "%+.2f%%", row.changePct))
                .frame(width: 90, alignment: .trailing)
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .foregroundStyle(row.changePct >= 0 ? upColor : downColor)
            Text(row.amount > 0 ? formatAmount(row.amount) : "—")
                .frame(width: 130, alignment: .trailing)
                .font(.system(size: 12).monospacedDigit())
            Text(row.turnover > 0 ? String(format: "%.2f%%", row.turnover) : "—")
                .frame(width: 80, alignment: .trailing)
                .font(.system(size: 12).monospacedDigit())
            Text(row.marketCap > 0 ? formatCap(row.marketCap) : "—")
                .frame(width: 120, alignment: .trailing)
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12).padding(.vertical, 5)
        .contentShape(Rectangle())
        // v2.94：键盘焦点高亮——左侧强调条 + 淡底（与新闻面板一致）。
        .background(
            HStack(spacing: 0) {
                if focusedID == row.id {
                    Rectangle().fill(Color.accentColor).frame(width: 3)
                    Color.accentColor.opacity(0.12)
                }
            }
        )
        // v2.57：与自选行一致改用 highPriorityGesture，避免 ScrollView 内手势被吞。
        .highPriorityGesture(TapGesture(count: 2).onEnded {
            focusedID = row.id
            openMSN(row)
        })
        .contextMenu {
            Button(L10n.t("加入自选股")) { addToWatch(row) }
            Button(L10n.t("在 MSN 财经打开")) { openMSN(row) }
            Button(L10n.t("复制代码")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(row.symbol, forType: .string)
                toast = L10n.t("已复制 %@", String(describing: (row.symbol)))
            }
        }
    }

    // MARK: 键盘导航（v2.94）

    /// 上下键移动高亮：首次按键取首行作锚点，之后逐行移动并钳制在两端。
    private func moveFocus(_ delta: Int) {
        guard !rows.isEmpty else { return }
        if focusedID == nil {
            focusedID = rows.first?.id
            return
        }
        guard let cur = rows.firstIndex(where: { $0.id == focusedID }) else {
            focusedID = rows.first?.id
            return
        }
        let next = max(0, min(rows.count - 1, cur + delta))
        focusedID = rows[next].id
    }

    /// 回车打开当前高亮行的行情网页；无高亮时退回首行。
    private func openFocused() {
        guard !rows.isEmpty else { return }
        let row: RankRow
        if let fid = focusedID, let found = rows.first(where: { $0.id == fid }) {
            row = found
        } else {
            row = rows[0]
            focusedID = row.id
        }
        openMSN(row)
    }

    // MARK: 动作

    private func load() {
        loading = true
        status = L10n.t("加载中…")
        let m = market, d = dimension
        let limit = 50
        Task.detached(priority: .userInitiated) {
            let result = MarketRank.fetch(market: m, dimension: d, limit: limit)
            await MainActor.run {
                rows = result
                focusedID = nil   // v2.94：榜单换页后旧焦点失效，重置高亮
                loading = false
                status = result.isEmpty ? L10n.t("该维度暂无数据") : "\(result.count) 只 · \(m.rawValue) \(d.rawValue)"
            }
        }
    }

    private func addToWatch(_ row: RankRow) {
        store.addWatch(code: row.symbol, name: row.name, market: nil)
        toast = L10n.t("已加入自选：%@（%@）", String(describing: (row.name)), String(describing: (row.symbol)))
    }

    private func openMSN(_ row: RankRow) {
        Task {
            let url = await MsnFinanceLink.resolve(code: row.symbol)
            await MainActor.run {
                if let url {
                    ExternalWebWindowManager.shared.open(url: url, title: L10n.t("%@ · MSN 财经", String(describing: (row.name))))
                } else if let fallback = StockAnalysisLink.url(for: row.symbol) {
                    // v2.57：MSN 未覆盖的代码降级到个股页，不让双击"无反应"。
                    ExternalWebWindowManager.shared.open(url: fallback, title: "\(row.name) · stockanalysis.com")
                } else if let tv = TradingViewLink.url(forCode: row.symbol) {
                    // v2.58：大宗/指数品种页兜底。
                    ExternalWebWindowManager.shared.open(url: tv, title: "\(row.name) · TradingView")
                } else {
                    toast = L10n.t("「%@」暂无可用的行情网页", String(describing: (row.name)))
                }
            }
        }
    }

    // MARK: 格式化

    private func formatAmount(_ v: Double) -> String {
        if v >= 1e8 { return String(format: L10n.t("%.2f亿"), v / 1e8) }
        if v >= 1e4 { return String(format: L10n.t("%.0f万"), v / 1e4) }
        return String(format: "%.0f", v)
    }

    private func formatCap(_ v: Double) -> String {
        if v >= 1e12 { return String(format: L10n.t("%.2f万亿"), v / 1e12) }
        if v >= 1e8 { return String(format: L10n.t("%.0f亿"), v / 1e8) }
        if v >= 1e4 { return String(format: L10n.t("%.0f万"), v / 1e4) }
        return String(format: "%.0f", v)
    }

    /// 价格格式化：按量级自适应小数位，高价股（如 BRK.A）不显示冗余小数。
    private func formatPrice(_ v: Double) -> String {
        if v >= 10_000 {
            let f = NumberFormatter()
            f.numberStyle = .decimal
            f.maximumFractionDigits = 0
            f.groupingSeparator = ","
            return (f.string(from: NSNumber(value: v)) ?? String(format: "%.0f", v))
        }
        if v >= 1 { return String(format: "%.2f", v) }
        return String(format: "%.3f", v)
    }

    /// 当前市场的金额口径说明（美股为美元，A股/港股为人民币元）。
    private var currencyNote: String {
        market == .us ? L10n.t("市值单位：美元") : L10n.t("金额单位：人民币元")
    }
}

// MARK: - 窗口管理

final class RankWindowController: NSWindowController {
    init(store: BridgeStore, keyNav: SidebarKeyNav? = nil) {
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 580),
                           styleMask: [.titled, .closable, .miniaturizable, .resizable],
                           backing: .buffered, defer: false)
        win.title = L10n.t("市场排行榜 · A股/港股/美股")
        win.contentMinSize = NSSize(width: 760, height: 420)
        win.center()
        super.init(window: win)
        win.contentView = NSHostingView(rootView: RankView(store: store, keyNav: keyNav))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

final class RankWindowManager {
    static let shared = RankWindowManager()
    private var controllers: [RankWindowController] = []
    /// v2.94：注入键盘监听，用于判断排行榜窗口是否激活（非主工作区）。
    weak var keyNav: SidebarKeyNav?

    /// 排行榜可见窗口是否为当前 key window（全局本地监听据此分流按键）。
    func isActive() -> Bool {
        controllers.contains { c in
            guard let w = c.window, w.isVisible else { return false }
            return NSApp.keyWindow === w
        }
    }

    /// v2.95：Esc 关闭当前激活的排行榜窗口，并从管理器移除引用。
    @MainActor
    func closeActive() {
        guard let idx = controllers.firstIndex(where: { c in
            guard let w = c.window, w.isVisible else { return false }
            return NSApp.keyWindow === w
        }) else { return }
        let c = controllers[idx]
        c.close()
        controllers.remove(at: idx)
    }

    @MainActor
    func open(store: BridgeStore, keyNav: SidebarKeyNav? = nil) {
        if let nav = keyNav {
            self.keyNav = nav
            nav.isRankWindowActive = { [weak self] in self?.isActive() ?? false }
            nav.onRankClose = { [weak self] in self?.closeActive() }
        }
        if let existing = controllers.first(where: { $0.window?.isVisible == true }) {
            existing.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let c = RankWindowController(store: store, keyNav: keyNav ?? self.keyNav)
        controllers.append(c)
        c.showWindow(nil)
        c.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
