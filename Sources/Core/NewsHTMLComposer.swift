import Foundation

/// 新闻阅读排版规范（依据 Apple HIG Specifications 的 text-style leading/tracking，
/// 并对中文全角字做行距补偿——汉字字面率高、无西文升降部留白，同倍率下需略大 leading）。
///
/// Apple 官方数据：Body 14pt→leading 19pt（1.36×）；Subhead 12→16（1.33×）；
/// Title1 25→31（1.24×）。规范同时指出系统字体会随字号动态调 tracking（大字收紧、小字放松）。
public enum NewsTypography {
    public enum Role: String { case title, meta, body }

    /// v2.40 字号基准（较 v2.39 正文18/标题25/meta14 各加大两号）
    public static let bodySize = 20.0
    public static let titleSize = 27.0
    public static let metaSize = 16.0

    /// 行距倍数：正文 1.50 / meta 1.40 / 标题 1.30（Apple 比例 + 中文全角补偿）
    public static func leading(_ role: Role) -> Double {
        switch role { case .title: return 1.30; case .meta: return 1.40; case .body: return 1.50 }
    }

    /// 字距（pt）：大字轻微收紧、小字放松（贴合 Apple 系统字体动态 tracking）
    public static func tracking(_ role: Role) -> Double {
        switch role { case .title: return -0.4; case .meta: return 0.3; case .body: return -0.1 }
    }

    /// 按渲染字号与倍率判定角色（供 NSTextView 后处理逐 run 套用排版）。
    public static func role(fontSize: Double, scale: Double) -> Role {
        if fontSize >= NewsTypography.titleSize * scale * 0.9 { return .title }
        if fontSize <= NewsTypography.metaSize * scale * 1.15 { return .meta }
        return .body
    }
}

/// 新闻正文「TextKit 原生排版」引擎。
///
/// 阅读窗口用 NSTextView + NSAttributedString(html:) 渲染，彻底去掉常驻 WKWebView。
/// 本类型只做纯字符串处理（不依赖 AppKit），便于 CoreSmoke 在无窗口环境断言：
///  1) 从 NewsArticleCache 快照中提取 article 正文；
///  2) 按字号比例 + 深浅色生成 TextKit 友好的自包含 HTML（内联样式，无 media query，
///     因为 AppKit 的 HTML 导入器不处理 prefers-color-scheme）；
///  3) 清洗 SPA 残留（Vue data-v 属性、空注释节点），但不改动正文语义。
public enum NewsHTMLComposer {

    // MARK: - 快照解析

    /// 从 `<article>…</article>` 中提取正文 HTML（NewsArticleCache.buildPage 生成的固定结构）。
    public static func articleBody(from html: String) -> String? {
        let lo = html.lowercased()
        guard let open = lo.range(of: "<article"),
              let gt = lo.range(of: ">", range: open.upperBound..<lo.endIndex),
              let close = lo.range(of: "</article>", range: gt.upperBound..<lo.endIndex)
        else { return nil }
        return String(html[gt.upperBound..<close.lowerBound])
    }

    /// 一次提取标题/摘要/正文，失败返回 nil。
    public static func parts(from html: String) -> (title: String, desc: String, body: String)? {
        guard let body = articleBody(from: html) else { return nil }
        return (tagText(html, tag: "h1") ?? "", divText(html, className: "meta") ?? "", body)
    }

    private static func tagText(_ s: String, tag: String) -> String? {
        let lo = s.lowercased()
        guard let open = lo.range(of: "<\(tag)>"),
              let close = lo.range(of: "</\(tag)>", range: open.upperBound..<lo.endIndex)
        else { return nil }
        return cleanText(String(s[open.upperBound..<close.lowerBound]))
    }

    /// 提取 `class="meta"` 的 div 纯文本（快照中该 div 无嵌套）。
    private static func divText(_ s: String, className: String) -> String? {
        let lo = s.lowercased()
        guard let cls = lo.range(of: "class=\"\(className)\""),
              let gt = lo.range(of: ">", range: cls.upperBound..<lo.endIndex),
              let close = lo.range(of: "</div>", range: gt.upperBound..<lo.endIndex)
        else { return nil }
        return cleanText(String(s[gt.upperBound..<close.lowerBound]))
    }

    // MARK: - 清洗

    /// 去 Vue 作用域属性与空注释节点（TextKit 会忽略它们，但去掉更干净、体积更小）。
    public static func sanitize(_ body: String) -> String {
        var s = body
        s = replace(s, pattern: "\\sdata-v-[a-zA-Z0-9_-]+=\"[^\"]*\"", with: "")
        s = s.replacingOccurrences(of: "<!---->", with: "")
        while s.contains("\n\n\n") { s = s.replacingOccurrences(of: "\n\n\n", with: "\n\n") }
        return s
    }

    private static func replace(_ s: String, pattern: String, with template: String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern, options: []) else { return s }
        return re.stringByReplacingMatches(in: s, options: [],
                                           range: NSRange(location: 0, length: (s as NSString).length),
                                           withTemplate: template)
    }

    private static func cleanText(_ s: String) -> String {
        let plain = s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        return plain.replacingOccurrences(of: "&nbsp;", with: " ")
                    .replacingOccurrences(of: "&amp;", with: "&")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - 排版

    /// 生成 TextKit 友好的自包含 HTML。
    /// - Parameters:
    ///   - scale: 字号倍率（1.0 = 正文16/标题22；1.125 = 正文18/标题24）
    ///   - dark: 深浅色，直接写死颜色（AppKit 的 HTML 导入器不支持 prefers-color-scheme）
    public static func compose(title: String, desc: String, bodyHTML: String,
                               scale: Double = 1.0, dark: Bool = false) -> String {
        let body = sanitize(bodyHTML)
        let fs = { (base: Double) in Int((base * scale).rounded()) }
        let bg = dark ? "#14171c" : "#ffffff"
        let fg = dark ? "#e8e6e1" : "#1c1f24"
        let muted = "#8a8f98"
        let border = dark ? "#2a2e35" : "#eceef1"
        let link = dark ? "#6fa8dc" : "#2b6cb0"
        let stock = dark ? "#ff6b5e" : "#c0392b"
        // Apple HIG：正文行距按 text-style leading（Body≈1.36×）并对中文全角补偿到 1.50×；
        // 段间距 1em（Apple 建议段落间用约一个行高）；tracking 按角色分档（大字收紧/小字放松）。
        let bodySize = fs(NewsTypography.bodySize)
        let titleSize = fs(NewsTypography.titleSize)
        let metaSize = fs(NewsTypography.metaSize)
        let bodyLeading = NewsTypography.leading(.body)
        let titleLeading = NewsTypography.leading(.title)
        let metaLeading = NewsTypography.leading(.meta)
        let bodyTrack = NewsTypography.tracking(.body)
        let titleTrack = NewsTypography.tracking(.title)
        let metaTrack = NewsTypography.tracking(.meta)
        let styledBody = body.replacingOccurrences(of: "<p", with: "<p style=\"margin:0 0 1em\"")
        return """
        <!doctype html><html><head><meta charset="utf-8"><title>\(esc(title))</title>
        <style>
          a{color:\(link);text-decoration:none}
          .news-stock{color:\(stock)}
          img{max-width:100%;height:auto;margin:0 0 1em}
          p{margin:0 0 1em}
        </style></head>
        <body style="margin:0;padding:0;font-family:-apple-system,BlinkMacSystemFont,'PingFang SC','Helvetica Neue',sans-serif;font-size:\(bodySize)px;line-height:\(bodyLeading);letter-spacing:\(bodyTrack)px;color:\(fg);background:\(bg);max-width:820px">
        <h1 style="font-size:\(titleSize)px;line-height:\(titleLeading);letter-spacing:\(titleTrack)px;margin:0 0 10px;font-weight:600;color:\(fg)">\(esc(title))</h1>
        <div style="color:\(muted);font-size:\(metaSize)px;line-height:\(metaLeading);letter-spacing:\(metaTrack)px;margin-bottom:20px;padding-bottom:14px;border-bottom:1px solid \(border)">\(esc(desc))</div>
        <article>\(styledBody)</article>
        </body></html>
        """
    }

    private static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
         .replacingOccurrences(of: "<", with: "&lt;")
         .replacingOccurrences(of: ">", with: "&gt;")
         .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
