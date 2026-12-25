import SwiftUI
import Core

/// CLI 命令工作区：仿终端的查询界面（非真实 shell）。
/// 布局：顶部提示符输入行 + 历史命令滚动区 + 结果输出区；↑↓ 翻历史，回车执行。
struct CliPanel: View {
    let store: BridgeStore
    let defaultSymbol: String
    /// 侧栏键盘导航控制器（v2.87）：注入后由本视图注册上/下键历史回滚回调。
    let keyNav: SidebarKeyNav

    @State private var input: String = ""
    @State private var entries: [Entry] = []
    @State private var history: [String] = []
    @State private var historyIndex: Int = -1
    @State private var isRunning = false
    @FocusState private var inputFocused: Bool

    private let historyKey = "QuoteTerminal.cli.history"
    private let maxEntries = 200
    private static var didRunDiag = false
    /// CLI 字号偏移（v2.86：用户澄清为「加大两号」，即每处 +2pt，非翻倍）。
    /// 所有字号统一加此偏移，便于整体调整/撤销。
    private let fontOffset: CGFloat = 2.0
    private func cliFont(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size + fontOffset, weight: weight, design: .monospaced)
    }

    private struct Entry: Identifiable {
        let id = UUID()
        let prompt: String?       // 命令回显（nil = 纯输出行）
        let line: CliLine
    }

    // 配色（与图表工作区同源）
    private let bg = Color(red: 0.075, green: 0.085, blue: 0.10)
    private let fg = Color(red: 0.86, green: 0.88, blue: 0.90)
    private let dim = Color(red: 0.52, green: 0.56, blue: 0.61)
    private let accent = Color(red: 0.36, green: 0.68, blue: 0.98)
    private let upColor = Color(red: 0.94, green: 0.32, blue: 0.32)
    private let downColor = Color(red: 0.20, green: 0.78, blue: 0.48)
    private let errColor = Color(red: 0.95, green: 0.45, blue: 0.42)
    private let okColor = Color(red: 0.35, green: 0.82, blue: 0.55)

    var body: some View {
        VStack(spacing: 0) {
            // 顶部欢迎/说明（只在空时显示）
            if entries.isEmpty {
                welcomeBox
            }

            // 输出滚动区
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(entries) { e in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                if let p = e.prompt {
                                    Text(p).foregroundStyle(accent).font(cliFont(12.5))
                                } else {
                                    Text(" ").frame(width: 24)
                                }
                                renderedLine(e.line)
                                Spacer(minLength: 0)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                }
                .onChange(of: entries.count) { _ in
                    if let last = entries.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }

            Divider().background(dim.opacity(0.25))

            // 输入行
            HStack(spacing: 8) {
                Text("❯")
                    .font(cliFont(14, weight: .bold))
                    .foregroundStyle(okColor)
                TextField(L10n.t("输入命令，如 q 00700 / help"), text: $input)
                    .textFieldStyle(.plain)
                    .font(cliFont(13))
                    .foregroundStyle(fg)
                    .focused($inputFocused)
                    .onSubmit { runInput() }
                    // 上/下键历史回滚由 SidebarKeyNav 统一监听（v2.87），此处不再挂 onKeyUp。
                if isRunning {
                    ProgressView().scaleEffect(0.6).frame(width: 16)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .background(bg)
        }
        .background(bg)
        .onAppear {
            loadHistory()
            inputFocused = true
            // v2.87：把上/下键历史回滚注册到统一键盘监听；离开 CLI 时清空避免残留。
            keyNav.onCLIHistory = { [self] delta in navigateHistory(delta) }
            // v3.32：Tab 补全——读取悬停代码暂存区，填入命令行符号位。
            keyNav.onCLITabComplete = { [self] in completeFromHover() }
            if entries.isEmpty { seedWelcome() }
            // 诊断入口：默认关闭。设置 qt.cli.diagCommand 后启动时自动执行一条命令，
            // 用于端到端截图验证 CLI 输出（验证完须 defaults delete）。
            if !Self.didRunDiag,
               let diag = UserDefaults.standard.string(forKey: "qt.cli.diagCommand"), !diag.isEmpty {
                Self.didRunDiag = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    input = diag
                    runInput()
                    // 诊断：news 命令自动打开第一条新闻，验证「点击新闻标题→open(item:)」函数链。
                    // 默认关闭；仅 qt.cli.diagNewsOpen=1 时生效。
                    if UserDefaults.standard.bool(forKey: "qt.cli.diagNewsOpen"),
                       let firstItem = self.entries.first(where: { $0.line.news != nil })?.line.news {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                            NewsReaderWindowManager.shared.open(item: firstItem)
                        }
                    }
                }
            }
        }
        .onDisappear {
            // 离开 CLI 时清空历史回调，避免图表工作区的上/下键误触发历史回滚。
            keyNav.onCLIHistory = nil
            keyNav.onCLITabComplete = nil
        }
    }

    private var welcomeBox: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L10n.t("QuoteTerminal CLI · 命令工作区"))
                .font(cliFont(15, weight: .bold))
                .foregroundStyle(fg)
            Text(L10n.t("极简命令，仿终端体验。输入 help 查看全部命令。"))
                .font(cliFont(12))
                .foregroundStyle(dim)
            Text(L10n.t("示例：q 00700  ·  val sh600036  ·  fa 招行  ·  watch  ·  kline hk00700 --limit 20"))
                .font(cliFont(12))
                .foregroundStyle(accent)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
    }

    private func seedWelcome() {
        for t in CliHelp.text {
            entries.append(Entry(prompt: nil, line: CliLine(t, t.isEmpty ? .normal : (t.hasPrefix("  ") || t.isEmpty ? .dim : .header))))
        }
        entries.append(Entry(prompt: nil, line: CliLine("", .dim)))
    }

    /// 新闻标题行携带 NewsItem，点击后复用个股新闻同一套原生阅读窗口。
    /// 关键：必须用原生 Button 承载点击，不能是 Text + .onTapGesture。
    /// 原因：ScrollView 里的 Text 若同时带 .textSelection(.enabled)，文本选择手势
    /// 会优先吞掉点击，导致 onTapGesture 永不触发（hover 的 .help 却正常，极具迷惑性）。
    /// Button 在 ScrollView 中与滚动手势正确协调，且暴露 AXPress，点击可靠。
    @ViewBuilder
    private func renderedLine(_ line: CliLine) -> some View {
        let font = cliFont(12.5)
        if let item = line.news {
            Button {
                NewsReaderWindowManager.shared.open(item: item)
            } label: {
                Text(line.text)
                    .font(font)
                    .foregroundStyle(color(for: line.style))
                    .underline(true, color: accent.opacity(0.65))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L10n.t("点击打开新闻原文"))
        } else {
            Text(line.text)
                .font(font)
                .foregroundStyle(color(for: line.style))
                .textSelection(.enabled)
        }
    }

    private func color(for s: CliLineStyle) -> Color {
        switch s {
        case .normal: return fg
        case .dim: return dim
        case .up: return upColor
        case .down: return downColor
        case .accent: return accent
        case .error: return errColor
        case .success: return okColor
        case .header: return fg
        }
    }

    /// `log`：展示 refresher.log 最新的错误/告警行，供诊断数据获取情况。
    private func runLog(command: String) -> CliResult {
        guard let url = CliErrorLog.logURL() else {
            return CliResult(lines: [CliLine(L10n.t("✗ 未找到日志路径（bridge/refresher.log）"), .error)], command: command)
        }
        let (errors, lastActivity) = CliErrorLog.readLatestErrors(at: url)
        var lines: [CliLine] = [CliLine(L10n.t("刷新日志 · 最新错误/告警（最多 %@ 条）", String(describing: (CliErrorLog.defaultLimit))), .header)]
        if errors.isEmpty {
            lines.append(CliLine(L10n.t("✓ 日志窗口内无错误/告警"), .success))
        } else {
            for raw in errors {
                // 错误行按 .error/.dim 着色：含「刷新失败/error/exception」用红，其余降级/回退用暗色。
                let isSevere = [L10n.t("刷新失败"), "error", "exception", "traceback"].contains { kw in
                    raw.lowercased().contains(kw)
                }
                let text = raw.trimmingCharacters(in: .whitespaces)
                lines.append(CliLine(text.isEmpty ? " " : text, isSevere ? .error : .dim))
            }
        }
        if let activity = lastActivity {
            lines.append(CliLine(L10n.t("最后活动：%@", String(describing: (activity.trimmingCharacters(in: .whitespaces)))), .accent))
        }
        lines.append(CliLine(L10n.t("日志：%@", String(describing: (url.path))), .dim))
        return CliResult(lines: lines, command: command, source: L10n.t("本地 refresher.log（刷新守护进程）"))
    }

    // MARK: - 执行
    private func runInput() {
        let line = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return }
        input = ""
        history.append(line)
        saveHistory(line)
        historyIndex = -1
        appendPrompt(line)

        let cmd = CliParser.parse(line)
        // v3.44：符号支持中文名/别名/拼音解析到非自选股票。
        // 本地 resolve 失败时联网 smartbox 解析成规范 code，再把符号替换后重新派发，
        // 使下游所有命令拿到的都是规范代码（不污染代码通道，规避 v3.15 事故）。
        if let sym = Self.symbol(of: cmd), CliLocalExecutor.resolve(sym, store: store) == nil {
            Task {
                let code = await Self.resolveRemoteSymbol(sym)
                await MainActor.run {
                    if let code = code, let rebound = Self.rebind(cmd, from: sym, to: code) {
                        self.dispatch(rebound, original: line)
                    } else {
                        // 解析失败：给出明确提示，保持历史记录但标注已尝试联网。
                        self.append(CliResult(lines: [
                            CliLine(L10n.t("✗ 未找到「%@」（已尝试本地池 + 联网搜索）", String(describing: (sym))), .error),
                            CliLine(L10n.t("可用完整代码，如 hk00981 / sz000651 / usTSLA"), .dim),
                        ], command: line))
                    }
                }
            }
            return
        }
        dispatch(cmd, original: line)
    }

    /// 实际派发（从原 runInput 拆出，逻辑保持不变）。
    private func dispatch(_ cmd: CliCommand, original line: String) {
        switch cmd {
        case .clear:
            entries.removeAll()
        case .help:
            append(CliResult(lines: CliHelp.text.map { CliLine($0, $0.isEmpty ? .normal : .dim) }, command: line))
        case .log:
            append(runLog(command: line))
        case .unknown(let raw):
            append(CliResult(lines: [
                CliLine(L10n.t("✗ 未知命令「%@」", String(describing: (raw))), .error),
                CliLine(L10n.t("输入 help 查看可用命令"), .dim),
            ], command: line))
        case .quote, .pe, .marketCap, .valuation, .news, .kline, .technical:
            // v3.04：带符号的本地命令先确保代码已登记（含隐藏缓存组）+ 数据到位，再执行。
            Task { await runLocalWithFetch(cmd, original: line) }
        case .watch:
            append(runLocal(cmd))
        case .fundamentals, .roe, .roce, .holders, .institutions:
            Task { await runRemote(cmd, original: line) }
        }
    }

    /// 联网把中文名/别名/拼音解析为规范代码：优先本地别名表与大宗词表，再走 smartbox。
    /// 返回的 code 一定是 ASCII 规范码，才允许进入下游代码通道（v3.15 防线）。
    private static func resolveRemoteSymbol(_ sym: String) async -> String? {
        // 1) 品牌别名 / 中文俗称（LVMH、路易威登等）
        if let a = SymbolSearch.matchAliases(sym).first, CliLocalExecutor.isPlausibleCode(a.code) {
            return a.code
        }
        // 2) 联网 smartbox 联想
        let hits = await SymbolSearch.search(sym)
        if let h = hits.first, CliLocalExecutor.isPlausibleCode(h.code) { return h.code }
        return nil
    }

    /// 把命令中的符号从 from 换成规范 code，生成一个等价命令（保留 --limit/--period 等选项）。
    private static func rebind(_ cmd: CliCommand, from: String, to code: String) -> CliCommand? {
        switch cmd {
        case .quote: return .quote(code)
        case .valuation: return .valuation(code)
        case .fundamentals: return .fundamentals(code)
        case .roe: return .roe(code)
        case .roce: return .roce(code)
        case .marketCap: return .marketCap(code)
        case .pe(_, let m): return .pe(code, m)
        case .holders(_, let top): return .holders(code, top)
        case .institutions: return .institutions(code)
        case .news: return .news(code)
        case .technical: return .technical(code)
        case .kline(_, let o): return .kline(code, o)
        default: return nil
        }
    }

    /// 从命令中取出符号（watch/clear 等无符号命令返回 nil）。
    private static func symbol(of cmd: CliCommand) -> String? {
        switch cmd {
        case .quote(let s), .valuation(let s), .fundamentals(let s), .roe(let s),
             .roce(let s), .marketCap(let s), .news(let s), .technical(let s),
             .institutions(let s): return s
        case .pe(let s, _), .holders(let s, _), .kline(let s, _): return s
        default: return nil
        }
    }

    /// v3.04：任意代码均可查询——未入自选的符号静默登记到隐藏缓存组并即时触发抓数，
    /// 短暂等待数据到位（刷新信号增量补齐通常 <1s）后再执行本地命令。
    private func runLocalWithFetch(_ cmd: CliCommand, original: String) async {
        if let sym = Self.symbol(of: cmd), let code = CliLocalExecutor.resolve(sym, store: store) {
            await MainActor.run { _ = store.registerCliCache(code: code, name: nil, market: nil) }
            // 最多等 ~2.4s（12×0.2s）：新代码已写刷新信号，常驻刷新器 0.25s 内响应。
            for _ in 0..<12 {
                let ready = await MainActor.run { store.hasData(code) }
                if ready { break }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        let result = await MainActor.run { runLocal(cmd) }
        await MainActor.run { append(result) }
    }

    private func appendPrompt(_ line: String) {
        entries.append(Entry(prompt: "❯ \(line)", line: CliLine("", .normal)))
    }

    private func append(_ result: CliResult) {
        var lines = result.lines
        // 所有返回个股数据的命令统一在末行标注数据源，避免各命令口径不一。
        if let source = result.source, !source.isEmpty, !lines.isEmpty {
            lines.append(CliLine(L10n.t("数据源：%@", String(describing: (source))), .dim))
        }
        for l in lines {
            entries.append(Entry(prompt: nil, line: l))
        }
        if entries.count > maxEntries { entries.removeFirst(entries.count - maxEntries) }
    }

    private func runLocal(_ cmd: CliCommand) -> CliResult {
        switch cmd {
        case .quote(let s): return CliLocalExecutor.quote(s, store: store)
        case .pe(let s, let m): return CliLocalExecutor.pe(s, mode: m, store: store)
        case .marketCap(let s): return CliLocalExecutor.marketCap(s, store: store)
        case .valuation(let s): return CliLocalExecutor.valuation(s, store: store)
        case .news(let s): return CliLocalExecutor.news(s, store: store)
        case .watch: return CliLocalExecutor.watch(store: store)
        case .kline(let s, let o): return CliLocalExecutor.kline(s, period: o.period, limit: o.limit, store: store)
        case .technical(let s): return CliLocalExecutor.technical(s, store: store)
        default: return CliResult()
        }
    }

    private func runRemote(_ cmd: CliCommand, original: String) async {
        // v3.04：任意代码都先登记到隐藏缓存组（若尚未登记），其数据按自选股同等待遇刷新。
        if let sym = Self.symbol(of: cmd), let code = CliLocalExecutor.resolve(sym, store: store) {
            await MainActor.run { _ = store.registerCliCache(code: code, name: nil, market: nil) }
        }
        await MainActor.run { isRunning = true; append(CliResult(lines: [CliLine(L10n.t("↳ 正在获取 F10 数据…"), .dim)], command: original)) }
        let result: CliResult
        switch cmd {
        case .fundamentals(let s), .roe(let s):
            let code = CliLocalExecutor.resolve(s, store: store)
            let name = code.flatMap { store.displayName(for: $0) } ?? s.uppercased()
            let isHK = code?.hasPrefix("hk") == true
            let isUS = code.map { CliRemoteFetcher.usTicker($0) != nil } ?? false
            let isROE: Bool = { if case .roe = cmd { return true }; return false }()
            let source = isUS ? CliSource.usFundamentals
                : (isHK ? CliSource.hkFundamentals : CliSource.aFundamentals)
            // v2.77：缓存优先。stockanalysis 本地缓存有值就直接出结果并标注来源；
            // 缺失 / 无对应页（大宗、指数）才降级到东财 F10 / Nasdaq。
            let cached = code.flatMap { FundamentalsData.isAvailable(for: $0)
                ? FundamentalsCache.shared.cached(for: $0) : nil }
            if let snap = cached, CliFundamentalsFormat.isUsable(snap) {
                let derived = isHK ? derivedRoeText(code ?? "") : nil
                let lines = isROE
                    ? CliFundamentalsFormat.roe(snap, name: name, derived: derived)
                    : CliFundamentalsFormat.fundamentals(snap, name: name)
                result = CliResult(lines: lines, command: original,
                                   source: CliFundamentalsFormat.source(snap.fetchedAt))
            } else if let code, let f = await CliRemoteFetcher.fundamentals(code) {
                let derived = isHK ? derivedRoeText(code) : nil
                if isROE {
                    result = CliResult(lines: CliRemoteFormat.roe(
                        f, name: name, derived: derived, isHK: isHK,
                        marketNote: isUS ? L10n.t("Nasdaq 口径 After Tax ROE（税后净资产收益率）") : nil),
                                       command: original, source: source)
                } else {
                    result = CliResult(lines: CliRemoteFormat.fundamentals(f, name: name, isHK: isHK),
                                       command: original, source: source)
                }
            } else if isROE, let code {
                // F10 不可用时，ro 退到行情快照 PB/PE 推导，保证命令始终给得出结果。
                result = CliLocalExecutor.derivedRoe(code, store: store)
            } else {
                result = CliResult(lines: CliRemoteFormat.unsupported(name), command: original)
            }
        case .roce(let s):
            let code = CliLocalExecutor.resolve(s, store: store)
            let name = code.flatMap { store.displayName(for: $0) } ?? s.uppercased()
            guard let code else { result = CliResult(lines: CliRemoteFormat.unsupported(name), command: original); break }
            // v2.77：站点直接给出 ROCE，优先用缓存，避免每次都拉两张财报表。
            let cached = FundamentalsData.isAvailable(for: code)
                ? FundamentalsCache.shared.cached(for: code) : nil
            if let snap = cached, CliFundamentalsFormat.hasROCE(snap) {
                result = CliResult(lines: CliFundamentalsFormat.roce(snap, name: name), command: original,
                                   source: CliFundamentalsFormat.source(snap.fetchedAt))
            } else if let r = await CliRemoteFetcher.roce(code) {
                let source = CliRemoteFetcher.usTicker(code) != nil ? CliSource.usRoce
                    : (code.hasPrefix("hk") ? CliSource.hkRoce : CliSource.aRoce)
                result = CliResult(lines: CliRemoteFormat.roce(r, name: name), command: original, source: source)
            } else {
                result = CliResult(lines: [
                    CliLine(L10n.t("✗ %@ ROCE 获取失败", String(describing: (name))), .error),
                    CliLine(L10n.t("该市场财报字段不可用或网络异常"), .dim),
                ], command: original)
            }
        case .holders(let s, let top):
            let code = CliLocalExecutor.resolve(s, store: store)
            let name = code.flatMap { store.displayName(for: $0) } ?? s.uppercased()
            guard let code else { result = CliResult(lines: CliRemoteFormat.unsupported(name), command: original); break }
            // 美股走 Nasdaq 机构持股结构（无「十大股东」口径）；A/H 股走东财 F10。
            if CliRemoteFetcher.usTicker(code) != nil,
               let us = await CliRemoteFetcher.usHolders(code) {
                result = CliResult(lines: CliRemoteFormat.usHolders(us, name: name), command: original,
                                   source: CliSource.usHolders)
            } else {
                let rows = await CliRemoteFetcher.holders(code)
                result = CliResult(lines: CliRemoteFormat.holders(rows, name: name, topOnly: top), command: original,
                                   source: code.hasPrefix("hk") ? CliSource.hkHolders : CliSource.aHolders)
            }
        case .institutions(let s):
            let code = CliLocalExecutor.resolve(s, store: store)
            let name = code.flatMap { store.displayName(for: $0) } ?? s.uppercased()
            guard let code else { result = CliResult(lines: CliRemoteFormat.unsupported(name), command: original); break }
            let rows = await CliRemoteFetcher.institutions(code)
            result = CliResult(lines: CliRemoteFormat.institutions(rows, name: name), command: original,
                               source: CliSource.institutions)
        default: result = CliResult()
        }
        await MainActor.run { append(result); isRunning = false }
    }

    /// PB/PE 推导值，作为 F10 ROE 的交叉验证行（不是主口径）。
    private func derivedRoeText(_ code: String) -> String? {
        guard let q = store.quote(code) ?? store.displayQuote(code)?.quote,
              q.pe_ratio > 0, q.pb_ratio > 0 else { return nil }
        return String(format: "%.2f%%（PB %.2f / PE %.2f）",
                      q.pb_ratio / q.pe_ratio * 100, q.pb_ratio, q.pe_ratio)
    }

    // MARK: - 历史
    /// 历史最多保留 10 条（v2.87，用户要求）。
    private let maxHistory = 10

    private func loadHistory() {
        var h = UserDefaults.standard.stringArray(forKey: historyKey) ?? []
        if h.count > maxHistory { h = Array(h.suffix(maxHistory)) } // 兼容旧版 100 条数据
        history = h
    }
    private func saveHistory(_ line: String) {
        var h = UserDefaults.standard.stringArray(forKey: historyKey) ?? []
        // 去重：与最近一条相同则不重复写入（连续回车/重复命令不刷屏）。
        if h.last != line { h.append(line) }
        if h.count > maxHistory { h.removeFirst(h.count - maxHistory) }
        UserDefaults.standard.set(h, forKey: historyKey)
        history = h // 保持内存与持久化一致
    }
    /// v3.32：Tab 补全——从悬停代码暂存区取最近一次有效代码，填入命令行符号位。
    /// 空行补成 `q CODE `（直接回车可查报价）；已有命令则替换符号位并保留 `--limit` 等选项。
    /// 暂存区为空或代码非法时内部 no-op，不改动输入行。
    private func completeFromHover() {
        guard let filled = CliCompletion.applying(input: input,
                                                   hoverCode: CliHoverCode.shared.current()) else { return }
        input = filled
        historyIndex = -1
    }

    /// delta = -1 上键（翻更早），+1 下键（翻更新）。
    /// historyIndex = -1 表示「新输入行」：上键从最近一条（count-1）起，下键越过最新回到 -1 并清空。
    private func navigateHistory(_ delta: Int) {
        guard !history.isEmpty else { return }
        if delta < 0 {
            // 上键：-1 → 最近一条，之后逐条更早，到 0 停住。
            historyIndex = historyIndex < 0 ? history.count - 1 : max(0, historyIndex - 1)
            input = history[historyIndex]
        } else {
            // 下键：逐条更新，越过最新一条后回到「新输入行」并清空。
            if historyIndex < 0 { return }
            let next = historyIndex + 1
            if next >= history.count {
                historyIndex = -1
                input = ""
            } else {
                historyIndex = next
                input = history[next]
            }
        }
    }
}

