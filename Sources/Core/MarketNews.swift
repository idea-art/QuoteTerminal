import Foundation

/// MSN 财经「市场新闻」数据源。
///
/// 数据链路（2026-11-21 用 CDP 抓包实测，纯公开端点、无 Cookie/签名）：
///  1) 列表：GET assets.msn.cn/service/MSN/Feed/me?...&ocid=finance-data-feeds&query=finance_stock
///     → JSON `subCards[]`：id/type/title/url/publishedDateTime/provider.name/abstract
///     只取 `type == "article"`（slideshow 的 Document API 无正文），最多 20 条。
///  2) 正文：GET assets.msn.cn/content/v1/cms/api/amp/Document/{id}
///     → JSON `title` / `body`（干净 `<p>` HTML）/ `authors` / `displayPublishedDateTime`。
///
/// 正文由纯 URLSession 拉取，不经 WKWebView；生成的本地快照结构与 NewsArticleCache
/// 完全一致（`<h1>` + `<div class="meta">` + `<article>`），因此直接复用原生阅读窗口
/// NewsHTMLComposer → NSTextView 的排版路径，零 WebContent 进程。
public enum MarketNews {
    /// 市场新闻最多展示条数（用户要求「最多20条」）。
    public static let maxItems = 20

    /// MSN 前端内置的公开 apikey（随 JS bundle 下发，非用户隐私）。若失效，
    /// 页面会换 key；此时只需更新此常量，解析逻辑不变。
    private static let apiKey = "0QfOX3Vn51YCzitbLaRkTTBadtWpgTN8NZLW0C1SEM"

    // MARK: - URL 构造（纯函数，可断言）

    /// 市场新闻 Feed URL。$top 取 30 是为了过滤掉 slideshow 后仍够 20 条 article。
    public static func feedURL() -> URL? {
        var c = URLComponents(string: "https://assets.msn.cn/service/MSN/Feed/me")
        c?.queryItems = [
            URLQueryItem(name: "$top", value: "30"),
            URLQueryItem(name: "DisableTypeSerialization", value: "true"),
            URLQueryItem(name: "apikey", value: apiKey),
            URLQueryItem(name: "cm", value: "zh-cn"),
            URLQueryItem(name: "contentType", value: "article,video,slideshow,webcontent"),
            URLQueryItem(name: "entityids", value: "adfh77"),
            URLQueryItem(name: "it", value: "web"),
            URLQueryItem(name: "ocid", value: "finance-data-feeds"),
            URLQueryItem(name: "query", value: "finance_stock"),
            URLQueryItem(name: "queryType", value: "myfeed"),
            URLQueryItem(name: "responseSchema", value: "cardview"),
            URLQueryItem(name: "scn", value: "ANON"),
            URLQueryItem(name: "timeOut", value: "3000"),
            URLQueryItem(name: "wrapodata", value: "false"),
        ]
        return c?.url
    }

    /// 文章正文 URL：用 Feed 里的 id（形如 AA2hTHeB）。
    public static func documentURL(id: String) -> URL? {
        guard !id.isEmpty else { return nil }
        return URL(string: "https://assets.msn.cn/content/v1/cms/api/amp/Document/\(id)")
    }

    /// 从文章链接里提取 MSN 文档 id（路径尾段 `ar-XXXX` / `ss-XXXX`）。
    public static func articleID(from url: URL) -> String? {
        let path = url.path
        guard let re = try? NSRegularExpression(pattern: "(?:ar|ss)-([A-Za-z0-9]+)", options: []),
              let m = re.firstMatch(in: path, options: [],
                                    range: NSRange(location: 0, length: (path as NSString).length)),
              m.numberOfRanges >= 2,
              let r = Range(m.range(at: 1), in: path)
        else { return nil }
        return String(path[r])
    }

    /// 是否为 MSN 市场文章链接（用于阅读缓存路由）。
    public static func isMarketArticle(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased(), host == "msn.cn" || host.hasSuffix(".msn.cn") else { return false }
        return url.path.contains("/money/") && articleID(from: url) != nil
    }

    // MARK: - 解析（纯函数）

    /// ISO 8601（2026-11-21T07:26:02Z）→ "11-21 07:26"。纯字符串切片，免时区依赖。
    public static func displayTime(_ iso: String) -> String {
        guard iso.count >= 16 else { return iso }
        let i = iso.index(iso.startIndex, offsetBy: 5)
        let j = iso.index(iso.startIndex, offsetBy: 16)
        return String(iso[i..<j]).replacingOccurrences(of: "T", with: " ")
    }

    /// 解析 Feed JSON → NewsItem 数组（已过滤 slideshow、去重、截断到 maxItems）。
    public static func parseFeed(_ data: Data) -> [NewsItem] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cards = obj["subCards"] as? [[String: Any]]
        else { return [] }
        var result: [NewsItem] = []
        var seen = Set<String>()
        for c in cards {
            guard (c["type"] as? String) == "article" else { continue }  // slideshow 无正文
            guard let id = c["id"] as? String, !id.isEmpty, !seen.contains(id),
                  let title = c["title"] as? String, !title.isEmpty,
                  let urlStr = c["url"] as? String, !urlStr.isEmpty else { continue }
            let prov = c["provider"] as? [String: Any]
            let src = prov?["name"] as? String ?? "MSN"
            let iso = c["publishedDateTime"] as? String ?? ""
            seen.insert(id)
            result.append(NewsItem(nid: id, title: title, time: displayTime(iso),
                                   src: src, url: urlStr))
            if result.count >= maxItems { break }
        }
        return result
    }

    /// 解析正文 JSON → (title, body HTML)。body 为空视为失败。
    public static func parseDocument(_ data: Data) -> (title: String, body: String)? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let body = obj["body"] as? String, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        let title = obj["title"] as? String ?? ""
        return (title, body)
    }

    /// 清洗正文：去掉 MSN 的图片占位标签（TextKit 不下载远程图，留着只会是空附件），
    /// 保留 `<p>` 段落结构。其余交 NewsHTMLComposer.sanitize 处理。
    public static func cleanBody(_ html: String) -> String {
        guard let re = try? NSRegularExpression(pattern: "<img\\b[^>]*/?>", options: [.caseInsensitive])
        else { return html }
        return re.stringByReplacingMatches(in: html, options: [],
                                           range: NSRange(location: 0, length: (html as NSString).length),
                                           withTemplate: "")
    }

    /// 生成与 NewsArticleCache.buildPage 同构的本地快照，供 NewsHTMLComposer.parts 解析。
    public static func snapshotHTML(title: String, source: String, time: String, bodyHTML: String) -> String {
        let meta = [source, time].filter { !$0.isEmpty }.joined(separator: " · ")
        // 内嵌轻量样式：既让 NewsHTMLComposer/TextKit 解析更稳，也保证短正文快照 >200 字符
        // （NewsArticleCache.snapshot 的大小门槛），避免点击后仍走 WKWebView 提取。
        return """
        <!doctype html><html><head><meta charset="utf-8"><style>
        body{font-family:-apple-system,'PingFang SC',sans-serif;color:#1c1f24}
        p{margin:0 0 1em}img{max-width:100%;height:auto}
        </style></head><body>
        <h1>\(escape(title))</h1>
        <div class="meta">\(escape(meta))</div>
        <article>\(cleanBody(bodyHTML))</article>
        </body></html>
        """
    }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
         .replacingOccurrences(of: "<", with: "&lt;")
         .replacingOccurrences(of: ">", with: "&gt;")
    }
}

/// MSN 市场新闻加载器：Feed 列表走磁盘缓存（stale-while-revalidate），正文按需拉取。
public final class MarketNewsLoader {
    public static let shared = MarketNewsLoader()

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 12
        cfg.timeoutIntervalForResource = 20
        return URLSession(configuration: cfg)
    }()

    private let cacheDir: URL
    private let ttl: TimeInterval = 15 * 60   // 新闻 15 分钟过期

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                    ?? FileManager.default.temporaryDirectory
        cacheDir = base.appendingPathComponent("QuoteTerminal/MarketNews", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    }

    private var cacheURL: URL { cacheDir.appendingPathComponent("market_news.json") }

    /// 读缓存（仅未过期）；过期/损坏返回 nil。
    public func cached() -> [NewsItem]? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: cacheURL.path),
              let mod = attrs[.modificationDate] as? Date,
              Date().timeIntervalSince(mod) < ttl,
              let data = try? Data(contentsOf: cacheURL)
        else { return nil }
        let items = MarketNews.parseFeed(data)
        return items.isEmpty ? nil : items
    }

    /// 缓存年龄（秒），无缓存 .infinity。
    public func cacheAge() -> TimeInterval {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: cacheURL.path),
              let mod = attrs[.modificationDate] as? Date else { return .infinity }
        return Date().timeIntervalSince(mod)
    }

    private func writeCache(_ items: [NewsItem]) {
        guard let data = try? JSONEncoder().encode(items) else { return }
        try? data.write(to: cacheURL, options: .atomic)
    }

    /// 拉取 Feed（同步，供后台队列调用）；成功写缓存。
    public func loadSync() -> [NewsItem]? {
        guard let url = MarketNews.feedURL() else { return nil }
        let sem = DispatchSemaphore(value: 0)
        var result: [NewsItem]?
        var request = URLRequest(url: url)
        request.setValue("https://www.msn.cn/zh-cn/money/markets", forHTTPHeaderField: "Referer")
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        session.dataTask(with: request) { data, resp, err in
            defer { sem.signal() }
            guard err == nil, let http = resp as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode), let data else { return }
            let items = MarketNews.parseFeed(data)
            if !items.isEmpty { result = items }
        }.resume()
        _ = sem.wait(timeout: .now() + 18)
        if let items = result { writeCache(items) }
        return result
    }

    /// 拉取单篇正文（同步，供后台队列调用）。
    public func loadDocumentSync(id: String) -> (title: String, body: String)? {
        guard let url = MarketNews.documentURL(id: id) else { return nil }
        let sem = DispatchSemaphore(value: 0)
        var result: (String, String)?
        var request = URLRequest(url: url)
        request.setValue("https://www.msn.cn/", forHTTPHeaderField: "Referer")
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        session.dataTask(with: request) { data, resp, err in
            defer { sem.signal() }
            guard err == nil, let http = resp as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode), let data else { return }
            result = MarketNews.parseDocument(data)
        }.resume()
        _ = sem.wait(timeout: .now() + 15)
        return result
    }

    /// 异步 Feed（主线程回调），成功写缓存。
    public func refresh(completion: @escaping ([NewsItem]?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let items = self.loadSync()
            DispatchQueue.main.async { completion(items) }
        }
    }
}
