import Foundation

// MARK: - QuoteTerminal CLI
/// 仿终端的命令式查询引擎（非真实 shell）。
/// 设计目标：极简富途风格语法（`q SYM` / `val SYM`），纯函数解析便于离线单测，
/// 执行层本地数据直读 BridgeStore，财务/股东/机构数据走东财 F10 实时抓取。

/// 命令解析结果。
public enum CliCommand: Equatable {
    case quote(String)          // q
    case valuation(String)      // val
    case fundamentals(String)   // fa
    case roe(String)            // ro
    case roce(String)           // roce  投入资本回报率
    case marketCap(String)      // mc
    case pe(String, PeMode)     // pe [--ttm|--static]
    case holders(String, Bool)  // hold [--top]  股东结构
    case institutions(String)   // inst 机构持仓变化
    case news(String)           // news
    case kline(String, KlineOpts)
    case technical(String)      // ta
    case watch                  // 自选总览
    case log                    // 最新错误日志（诊断数据获取）
    case help
    case clear
    case unknown(String)

    public enum PeMode: String, Equatable { case ttm, `static`, auto }
    public struct KlineOpts: Equatable {
        public var period: String = "day"
        public var limit: Int = 60
        public init() {}
    }
}

/// 输出行样式（终端配色语义）。
public enum CliLineStyle: String, Equatable {
    case normal, dim, up, down, accent, error, header, success
}

public struct CliLine: Equatable, Identifiable {
    public let id = UUID()
    public let text: String
    public let style: CliLineStyle
    /// 可点击的新闻载荷（仅 news 命令的条目标题行携带），UI 据此复用新闻阅读窗口。
    public let news: NewsItem?
    public init(_ text: String, _ style: CliLineStyle = .normal, news: NewsItem? = nil) {
        self.text = text; self.style = style; self.news = news
    }
}

public struct CliResult {
    public var lines: [CliLine]
    public var command: String
    /// 数据源标注：非空时由 UI 统一追加到输出末行，避免各格式化函数重复写。
    public var source: String?
    public init(lines: [CliLine] = [], command: String = "", source: String? = nil) {
        self.lines = lines; self.command = command; self.source = source
    }
}

/// 统一数据源文案：CLI 输出末行标注，避免各命令各写一套口径。
public enum CliSource {
    public static let quote = "腾讯财经实时行情 · 本地 Bridge 快照（live.json + SQLite K线）"
    public static let news = "腾讯财经新闻 · 本地 Bridge 快照"
    public static let aFundamentals = "东方财富 F10 · 财务主要指标（RPT_F10_FINANCE_MAINFINADATA）"
    public static let hkFundamentals = "东方财富港股 F10 · 主要财务指标（RPT_HKF10_FN_MAININDICATOR；可交叉核对 AAStocks）"
    public static let usFundamentals = "Nasdaq 官方 API · 年度财务（financials：Financial Ratios / Balance Sheet / Income Statement）"
    public static let derivedRoe = "腾讯财经行情快照 PB / PE 推导（本地 Bridge）"
    public static let aRoce = "东方财富 F10 · ROCE=营业利润/(总资产−流动负债)（RPT_F10_FINANCE_GINCOME + GBALANCE）"
    public static let hkRoce = "东方财富港股 F10 · ROCE=营业利润/(总资产−流动负债)（流动负债按占比估算）"
    public static let usRoce = "Nasdaq 官方 API · ROCE=Operating Income/(总资产−流动负债)（年度财报）"
    public static let aHolders = "东方财富 F10 · 十大流通股东（RPT_F10_EH_FREEHOLDERS）"
    public static let hkHolders = "东方财富港股 F10 · 主要股东权益（港交所披露，含间接持股）"
    public static let usHolders = "Nasdaq 官方 API · 机构持股结构（institutional-holdings；可交叉核对 StockAnalysis）"
    public static let institutions = "东方财富 F10 · 机构持仓变化（RPT_F10_MAIN_ORGHOLD）"
}

// MARK: - Parser（纯函数）
public enum CliParser {
    /// 命令别名表：别名 → 规范命令字
    static let aliases: [String: String] = [
        "q": "q", "quote": "q",
        "val": "val", "valuation": "val",
        "fa": "fa", "fund": "fa", "fundamentals": "fa",
        "ro": "ro", "roe": "ro",
        "roce": "roce", "roic": "roce",
        "mc": "mc", "cap": "mc", "marketcap": "mc",
        "pe": "pe",
        "hold": "hold", "holder": "hold", "holders": "hold", "shareholders": "hold",
        "inst": "inst", "institution": "inst", "institutions": "inst",
        "news": "news", "n": "news",
        "kline": "kline", "k": "kline",
        "ta": "ta", "tech": "ta",
        "watch": "watch", "w": "watch", "list": "watch",
        "help": "help", "?": "help", "h": "help",
        "clear": "clear", "cls": "clear",
        "log": "log", "logs": "log",
    ]

    /// 解析一行输入。大小写不敏感，参数以 `--` 开头，符号可用代码或名称。
    public static func parse(_ line: String) -> CliCommand {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .unknown("") }
        var parts = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let rawCmd = parts.removeFirst().lowercased()
        let cmd = aliases[rawCmd] ?? rawCmd
        let args = parts

        switch cmd {
        case "help": return .help
        case "clear": return .clear
        case "log": return .log
        case "watch": return .watch
        case "q": return needSymbol(args, rawCmd) { .quote($0) }
        case "val": return needSymbol(args, rawCmd) { .valuation($0) }
        case "fa": return needSymbol(args, rawCmd) { .fundamentals($0) }
        case "ro": return needSymbol(args, rawCmd) { .roe($0) }
        case "roce": return needSymbol(args, rawCmd) { .roce($0) }
        case "mc": return needSymbol(args, rawCmd) { .marketCap($0) }
        case "pe":
            guard let s = args.first(where: { !$0.hasPrefix("--") }) else { return .unknown(rawCmd) }
            let mode: CliCommand.PeMode = args.contains("--ttm") ? .ttm
                : (args.contains("--static") ? .static : .auto)
            return .pe(s, mode)
        case "hold":
            guard let s = args.first(where: { !$0.hasPrefix("--") }) else { return .unknown(rawCmd) }
            return .holders(s, args.contains("--top"))
        case "inst": return needSymbol(args, rawCmd) { .institutions($0) }
        case "news": return needSymbol(args, rawCmd) { .news($0) }
        case "ta": return needSymbol(args, rawCmd) { .technical($0) }
        case "kline":
            guard let s = args.first(where: { !$0.hasPrefix("--") }) else { return .unknown(rawCmd) }
            var opts = CliCommand.KlineOpts()
            if let pi = args.firstIndex(of: "--period"), args.count > pi + 1 {
                opts.period = args[pi + 1].lowercased()
            }
            if let li = args.firstIndex(of: "--limit"), args.count > li + 1,
               let n = Int(args[li + 1]) { opts.limit = max(1, min(n, 500)) }
            return .kline(s, opts)
        default: return .unknown(rawCmd)
        }
    }

    private static func needSymbol(_ args: [String], _ raw: String,
                                   _ build: (String) -> CliCommand) -> CliCommand {
        guard let s = args.first(where: { !$0.hasPrefix("--") }) else { return .unknown(raw) }
        return build(s)
    }
}

// MARK: - Help 文本（纯常量，UI 与测试共用）
public enum CliHelp {
    public static let text: [String] = [
        "QuoteTerminal CLI · 极简命令（仿终端，非真实 shell）",
        "",
        "  q SYM            最新报价（价/涨跌/量/额/PE/市值）",
        "  val SYM          估值：PE / PB / 市值 / PS / EV",
        "  fa SYM           常用基本面：估值 / ROE·ROCE / 利润率 / 股息 / 评级",
        "  ro SYM           ROE（缓存优先，缺失降级财报；PB/PE 仅兜底）",
        "  roce SYM         ROCE（缓存优先，缺失由财报计算）",
        "  mc SYM           市值",
        "  pe SYM          市盈率（--ttm / --static）",
        "  hold SYM        股东结构（--top 只看十大流通股东）",
        "  inst SYM        机构持仓变化",
        "  news SYM        个股新闻",
        "  kline SYM        K线（--period day --limit 120）",
        "  ta SYM           技术指标 MA / MACD / KDJ / RSI",
        "  watch           自选股总览",
        "  help / clear    帮助 / 清屏",
        "  log             最新错误日志（诊断数据获取）",
        "",
        "SYM 可写代码（hk00700 / sh600036 / usAAPL）或名称（腾讯 / 招行 / 苹果）。",
        "Tab 键：填入最近鼠标悬停的自选股代码（空行自动补 q 命令）。",
        "财务/基本面优先读 StockAnalysis 本地缓存（右键「基本面」窗口更新），缺失才降级：A股/港股东财 F10、美股 Nasdaq。",
        "缓存降级时 ROCE 由免费财报计算：A股东财利润表+资产负债表，港股东财 F10，美股 Nasdaq。",
        "每条命令末行标注数据来源与缓存更新时间；news 结果标题可点击打开原文。",
    ]
}

// MARK: - CLI 错误日志读取
/// 读取刷新守护进程的 refresher.log，筛出错误/告警行供 `log` 命令诊断数据获取情况。
/// 只读取文件尾部固定字节（不整份加载 4.5MB 日志），筛选逻辑为纯函数便于离线单测。
public enum CliErrorLog {
    /// 默认展示条数与读取窗口。refresh 日志约 4.5MB，log 为手动低频命令，
    /// 读全文件避免 tail 窗口恰好截断历史错误行（512KB 尾部可能只有正常快照）。
    public static let defaultLimit = 15
    public static let tailBytes = 16 * 1024 * 1024

    /// 判定一行为「错误/告警」。覆盖 Python 刷新器各类失败输出：
    /// `  ! xxx`（stderr 告警前缀）、`刷新失败:`、HTTP/SSL 错误、超时、降级回退等。
    public static func isErrorLine(_ line: String) -> Bool {
        let l = line.lowercased()
        let patterns = ["刷新失败", "error", "exception", "traceback", "超时", "timeout",
                        "不可用", "回退", "降级", "refused", "eof occurred", "http error",
                        "connect failed", "budget exhausted", "总预算", "! "]
        return patterns.contains { l.contains($0) }
    }

    /// 纯函数：从若干行中筛出错误行，保留最新 `limit` 条（输入按时间正序）。
    public static func filterErrorLines(_ lines: [String], limit: Int = defaultLimit) -> [String] {
        lines.filter { isErrorLine($0) }.suffix(max(0, limit))
    }

    /// 读取日志的错误行 + 最后活动行。返回 (错误行, 最后活动行)。
    /// 最后活动行（通常含时间戳的「快照 x/x」）用于判断刷新器是否仍在刷新。
    /// 用 FileHandle seek 到尾部窗口读取，避免加载超大日志全文。
    public static func readLatestErrors(at url: URL, limit: Int = defaultLimit)
        -> (errors: [String], lastActivity: String?) {
        guard FileManager.default.fileExists(atPath: url.path),
              let handle = FileHandle(forReadingAtPath: url.path) else {
            return ([], nil)
        }
        defer { try? handle.close() }
        let fileLen = handle.seekToEndOfFile()
        let window = UInt64(min(Int(fileLen), tailBytes))
        handle.seek(toFileOffset: fileLen - window)
        guard let data = try? handle.read(upToCount: Int(window)),
              var text = String(data: data, encoding: .utf8) else {
            return ([], nil)
        }
        // 尾部窗口可能从一行中间开始，丢弃第一个不完整行。
        if fileLen > window, let nl = text.firstIndex(of: "\n") {
            text = String(text[text.index(after: nl)...])
        }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        // 末尾若有未写完的半行（无换行的残段），在没到文件尾时丢弃。
        if fileLen > window && !text.hasSuffix("\n") { lines.removeLast() }
        // 最后活动行：倒置找第一条非空行（通常是最近的「快照」行）。
        let lastActivity = lines.reversed().first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let errors = filterErrorLines(lines, limit: limit)
        return (errors, lastActivity)
    }

    /// 日志文件路径：与刷新进程写日志的位置一致（bridge/refresher.log）。
    public static func logURL() -> URL? {
        guard let root = ProjectPaths.root(bundleURL: Bundle.main.bundleURL) else { return nil }
        return root.appendingPathComponent("bridge/refresher.log")
    }
}
