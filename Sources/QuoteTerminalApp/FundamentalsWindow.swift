import AppKit
import SwiftUI
import Core

// MARK: - 个股基本面原生窗口（v2.75）
//
// 数据来源：本机 SQLite 缓存（新增自选时抓取 stockanalysis statistics 页）。
// 展示：SwiftUI List + Section 分组、中文字段名、右对齐数值、系统语义色深浅主题自适应。
// 不再使用 WebView —— 秒开、离线可读、无广告与付费墙干扰。

struct FundamentalsView: View {
    @ObservedObject private var l10n = L10n.shared
    let code: String
    let name: String

    @State private var snapshot: FundamentalsData.Snapshot?
    @State private var sections: [FundamentalsData.Section] = []
    @State private var query = ""
    @State private var loading = false
    @State private var status = L10n.t("读取本地缓存…")
    @Environment(\.colorScheme) private var colorScheme

    private var palette: ChartPalette { colorScheme == .dark ? .dark : .light }
    private var upColor: Color {
        Color(red: Double(palette.up.0), green: Double(palette.up.1), blue: Double(palette.up.2))
    }
    private var downColor: Color {
        Color(red: Double(palette.down.0), green: Double(palette.down.1), blue: Double(palette.down.2))
    }

    private var filtered: [FundamentalsData.Section] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return sections }
        return sections.compactMap { sec in
            let hits = sec.fields.filter {
                $0.titleCN.localizedCaseInsensitiveContains(q) ||
                $0.titleEN.localizedCaseInsensitiveContains(q) ||
                $0.id.localizedCaseInsensitiveContains(q) ||
                $0.value.localizedCaseInsensitiveContains(q)
            }
            return hits.isEmpty ? nil : FundamentalsData.Section(key: sec.key, title: sec.title, fields: hits)
        }
    }

    var body: some View {
        let _ = l10n.resolved
        return VStack(spacing: 0) {
            header
            Divider()
            if loading && snapshot == nil {
                ProgressView(L10n.t("正在抓取基本面数据…")).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let snap = snapshot, snap.fields.isEmpty {
                Text(L10n.t("该标的暂无基本面数据")).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                table
            }
            Divider()
            footer
        }
        .frame(width: 760, height: 680)
        .task { await load(force: false) }
    }

    // MARK: 顶部栏

    private var header: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(name).font(.system(size: 15, weight: .semibold))
                    Text(code.uppercased()).font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Text(L10n.t("基本面总览 · 数据源 stockanalysis.com（本地缓存）")
                     + (snapshot?.primary.map { L10n.t(" · AH 对应 %@", String(describing: ($0))) } ?? ""))
                    .font(.system(size: 10)).foregroundStyle(.tertiary)
            }
            Spacer()
            TextField(L10n.t("筛选字段"), text: $query)
                .textFieldStyle(.roundedBorder)
                .frame(width: 180)
            Button {
                Task { await load(force: true) }
            } label: {
                Label(L10n.t("刷新"), systemImage: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .disabled(loading)
            if loading { ProgressView().controlSize(.small) }
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
    }

    // MARK: 分组数据表

    private var table: some View {
        ScrollView {
            LazyVStack(spacing: 14, pinnedViews: [.sectionHeaders]) {
                ForEach(filtered) { sec in
                    Section {
                        VStack(spacing: 0) {
                            ForEach(sec.fields, id: \.id) { field in
                                row(field)
                                if field.id != sec.fields.last?.id { Divider().padding(.leading, 14) }
                            }
                        }
                        .background(Color(nsColor: .controlBackgroundColor))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 0.5)
                        )
                    } header: {
                        HStack(spacing: 6) {
                            Text(sec.title)
                                .font(.system(size: 12, weight: .semibold))
                            Text("\(sec.fields.count)")
                                .font(.system(size: 10))
                                .foregroundStyle(.tertiary)
                            Spacer()
                        }
                        .padding(.horizontal, 4).padding(.vertical, 3)
                        .background(Color(nsColor: .windowBackgroundColor).opacity(0.92))
                    }
                }
            }
            .padding(14)
        }
    }

    @ViewBuilder
    private func row(_ f: FundamentalsData.Field) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(f.titleCN)
                .font(.system(size: 12))
                .foregroundStyle(.primary)
                .lineLimit(2)
            if f.titleEN != f.titleCN {
                Text(f.titleEN)
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .help(f.titleEN)
            }
            Spacer(minLength: 8)
            Text(valueText(f))
                .font(.system(size: 12, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(valueColor(f))
                .multilineTextAlignment(.trailing)
                .help(f.precise.map { L10n.t("精确值：%@", String(describing: ($0))) } ?? f.titleEN)
        }
        .padding(.horizontal, 14).padding(.vertical, 6)
        .frame(minHeight: 28)
    }

    private func valueText(_ f: FundamentalsData.Field) -> String {
        FundamentalsData.localizedValue(f.value)
    }

    private func valueColor(_ f: FundamentalsData.Field) -> Color {
        if f.id == "ch1y", let v = Double(f.value.replacingOccurrences(of: "%", with: "")) {
            return v >= 0 ? upColor : downColor
        }
        return Color.primary
    }

    // MARK: 底部状态

    private var footer: some View {
        HStack(spacing: 8) {
            Text(status).font(.system(size: 10)).foregroundStyle(.secondary)
            Spacer()
            if let snap = snapshot {
                Text(L10n.t("更新于 %@ · %@ 项", String(describing: (timeText(snap.fetchedAt))), String(describing: (snap.fields.count))))
                    .font(.system(size: 10)).monospacedDigit().foregroundStyle(.tertiary)
            }
            if let url = snapshot?.primary.flatMap({ StockAnalysisLink.url(for: $0) })
                ?? StockAnalysisLink.statisticsURL(for: code) {
                Button(L10n.t("查看网页")) {
                    ExternalWebWindowManager.shared.open(url: url, title: L10n.t("%@ · 基本面网页", String(describing: (name))))
                }
                .buttonStyle(.borderless)
                .font(.system(size: 10))
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 6)
    }

    private func timeText(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: date)
    }

    // MARK: 加载（缓存优先 + 过期增量刷新）

    private func load(force: Bool) async {
        if let cached = FundamentalsCache.shared.cached(for: code) {
            snapshot = cached
            sections = FundamentalsData.sections(cached)
            status = force ? L10n.t("正在更新…") : L10n.t("已显示本地缓存")
        }
        guard force || FundamentalsCache.shared.isStale(code) else {
            if snapshot != nil { status = L10n.t("本地缓存为最新") }
            return
        }
        loading = true
        status = L10n.t("正在增量更新…")
        if let fresh = await FundamentalsCache.shared.refresh(code: code, name: name, force: force) {
            snapshot = fresh
            sections = FundamentalsData.sections(fresh)
            status = L10n.t("更新完成")
        } else {
            status = snapshot == nil ? L10n.t("抓取失败，请检查网络") : L10n.t("更新失败，显示缓存数据")
        }
        loading = false
    }
}

// MARK: - 窗口控制器

final class FundamentalsWindowController: NSWindowController, NSWindowDelegate {
    private let code: String
    private let name: String

    init(code: String, name: String) {
        self.code = code
        self.name = name
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 680),
                           styleMask: [.titled, .closable, .miniaturizable, .resizable],
                           backing: .buffered, defer: false)
        win.title = L10n.t("%@ · 基本面", String(describing: (name)))
        win.contentMinSize = NSSize(width: 620, height: 440)
        win.center()
        super.init(window: win)
        win.delegate = self
        win.contentView = NSHostingView(rootView: FundamentalsView(code: code, name: name))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func windowWillClose(_ notification: Notification) {
        FundamentalsWindowManager.shared.remove(self)
    }

    var stockCode: String { code }
}

final class FundamentalsWindowManager {
    static let shared = FundamentalsWindowManager()
    private var controllers: [FundamentalsWindowController] = []
    /// v2.99：注入键盘监听，用于判断基本面窗口是否激活（原生独立窗口）。
    weak var keyNav: SidebarKeyNav?

    /// 基本面可见窗口是否为当前 key window（全局本地监听据此在 Esc 时关闭）。
    func isActive() -> Bool {
        controllers.contains { c in
            guard let w = c.window, w.isVisible else { return false }
            return NSApp.keyWindow === w
        }
    }

    /// v2.99：Esc 关闭当前激活的基本面窗口（走 windowWillClose 清理引用）。
    @MainActor
    func closeActive() {
        guard let c = controllers.first(where: { ctl in
            guard let w = ctl.window, w.isVisible else { return false }
            return NSApp.keyWindow === w
        }) else { return }
        c.window?.close()
    }

    /// v2.99：绑定键盘监听（ContentView 启动时调用一次，窗口打开入口分散）。
    @MainActor
    func bindKeyNav(_ nav: SidebarKeyNav) {
        self.keyNav = nav
        nav.isFundamentalsWindowActive = { [weak self] in self?.isActive() ?? false }
        nav.onFundamentalsClose = { [weak self] in self?.closeActive() }
    }

    func open(code: String, name: String) {
        if let existing = controllers.first(where: { $0.stockCode == code }) {
            existing.window?.makeKeyAndOrderFront(nil)
            existing.window?.deminiaturize(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        // 最多 3 个窗口，超出关最旧。
        if controllers.count >= 3, let oldest = controllers.first { oldest.window?.close() }
        let c = FundamentalsWindowController(code: code, name: name)
        controllers.append(c)
        c.showWindow(nil)
        c.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    fileprivate func remove(_ c: FundamentalsWindowController) {
        controllers.removeAll { $0 === c }
    }
}
