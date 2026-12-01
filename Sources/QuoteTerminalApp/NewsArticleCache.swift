import Foundation
import WebKit
import Core

/// v2.50：新闻提取任务共享进程池，最多 2 条并发复用同一 WebContent 进程，
/// 避免每条提取各起一个进程造成内存叠加。
private enum NewsExtractProcessPool {
    static let shared = WKProcessPool()
}

/// 新闻正文「本地优化版」缓存。
///
/// 背景：腾讯新闻详情是 6.2MB 的 Vue SPA（CSS 1.5MB + JS 4.7MB），
/// 每次点击都要下载/解析，冷加载约 3.9s，即使 HTTP 缓存命中也要约 0.95s。
///
/// 方案：不逆向任何私有接口（正文 graphql 带动态签名，无需也不应绕过），
/// 而是让一个后台 WKWebView 首次正常渲染 SPA，待正文 DOM 就绪后用 JS 提取
/// `#news_title` / `#news_description` / `#news-text` 的 HTML，套一份本地精简 CSS
/// 生成自包含的轻量 HTML（单文件通常 < 30KB），按新闻 id 存到 Application Support。
/// 之后阅读同一条新闻直接 `loadHTMLString` 本地快照——零网络、毫秒级。
///
/// 预热：新闻数据就绪后即对所有条目在后台串行预提取，用户浏览行情时缓存已就位。
/// 缓存有效期 30 天，过期或提取失败自动回退到原 SPA 加载。
final class NewsArticleCache: NSObject, WKNavigationDelegate {
    static let shared = NewsArticleCache()

    // MARK: - 存储
    private let dir: URL
    private let ttl: TimeInterval = 30 * 24 * 3600
    private var extracting = Set<String>()          // 正在/曾经提取的 id，避免重复
    private var pending: [(id: String, url: URL)] = []
    private var activeCount = 0                     // 当前并行提取数
    private var tasks: [ObjectIdentifier: ExtractTask] = [:]   // webView → 提取任务

    // 失败退避：SPA 结构变化会导致部分新闻永远提取不到正文。
    // 若每条失败项在每次 prewarm（新闻 TTL 刷新/切股票）都重试，会反复新建
    // WKWebView 加载 6.2MB SPA，是周期性 CPU 尖峰与 WebKit 进程堆积的根源。
    // 策略：指数退避 1h→6h→24h，累计失败 3 次后放弃，回退原网页加载。
    private let failDefaults = UserDefaults(suiteName: "QuoteTerminal.newsExtractFail")
    private let failKey = "extractFails"            // {id: {"n": 失败次数, "at": 上次失败时间}}
    private let maxFails = 3
    private let backoff: [TimeInterval] = [3600, 6 * 3600, 24 * 3600]
    private var failState: [String: [String: Double]] = [:]

    /// 用户点击阅读时等待正文的回调（id → completion）。紧急提取完成后触发。
    /// 用户主动打开某条新闻时，若本地还没有快照，先秒开轻量占位页并把该条
    /// 插到提取队列最前，完成后通过这里把正文回传给阅读器替换。
    private var readers: [String: (String?) -> Void] = [:]

    private override init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                             in: .userDomainMask).first
                    ?? FileManager.default.temporaryDirectory
        dir = base.appendingPathComponent("QuoteTerminal/NewsSnapshots", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        super.init()
        loadFailState()
    }

    // MARK: - 失败退避状态（持久化，跨重启有效）

    private func loadFailState() {
        guard let d = failDefaults?.object(forKey: failKey) as? [String: [String: Double]] else { return }
        failState = d
    }

    private func persistFailState() {
        failDefaults?.set(failState, forKey: failKey)
    }

    /// 是否允许现在提取该新闻：未失败过 / 退避已过 / 未达放弃阈值。
    private func canExtract(id: String, now: TimeInterval) -> Bool {
        guard let rec = failState[id] else { return true }
        let n = Int(rec["n"] ?? 0)
        if n >= maxFails { return false }            // 放弃：回退原网页加载
        let elapsed = now - (rec["at"] ?? 0)
        let wait = backoff[min(max(0, n - 1), backoff.count - 1)]
        return elapsed >= wait
    }

    /// 记录一次失败。返回是否已放弃（供日志/调试）。
    @discardableResult
    private func markFail(id: String, now: TimeInterval) -> Bool {
        let n = Int(failState[id]?["n"] ?? 0) + 1
        failState[id] = ["n": Double(n), "at": now]
        persistFailState()
        return n >= maxFails
    }

    /// 提取成功：清除失败记录（内容可能已恢复）。
    private func clearFail(id: String) {
        if failState.removeValue(forKey: id) != nil { persistFailState() }
    }

    // MARK: - 缓存读写

    private func fileURL(for id: String) -> URL {
        dir.appendingPathComponent(Self.safeFileName(id) + ".html")
    }

    private static func safeFileName(_ s: String) -> String {
        // 用 hash 保证文件名合法且唯一，避免 id 中含 / : 等字符
        var h: UInt64 = 14695981039346656037
        for b in s.utf8 { h ^= UInt64(b); h &*= 1099511628211 }
        let prefix = s.prefix(24).filter { $0.isLetter || $0.isNumber }
        return "\(prefix)_\(String(format: "%016llx", h))"
    }

    /// 命中本地快照则返回自包含 HTML 字符串。
    func snapshot(for id: String) -> String? {
        guard !id.isEmpty else { return nil }
        let u = fileURL(for: id)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: u.path),
              let mod = attrs[.modificationDate] as? Date,
              Date().timeIntervalSince(mod) < ttl,
              let html = try? String(contentsOf: u, encoding: .utf8),
              html.count > 200 else { return nil }
        return html
    }

    func hasSnapshot(for id: String) -> Bool { snapshot(for: id) != nil }

    private func save(_ html: String, for id: String) {
        try? html.write(to: fileURL(for: id), atomically: true, encoding: .utf8)
    }

    /// 直接写入一份已构建好的快照（市场新闻：正文来自 MSN Document API，无需 WKWebView）。
    /// 写入后 `snapshot(for:)` 即可命中，阅读窗口原生渲染、零 WebContent 进程。
    func storeSnapshot(_ html: String, for id: String) {
        guard !id.isEmpty, html.count > 200 else { return }
        save(html, for: id)
    }

    // MARK: - 后台预提取

    /// 新闻就绪后调用：对所有尚无快照的条目入队后台提取。重复调用安全。
    /// 所有状态访问收敛到主线程（WKWebView 的 load / evaluateJavaScript 要求主线程）。
    private func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread { work() }
        else { DispatchQueue.main.async(execute: work) }
    }

    func prewarm(items: [NewsItem]) {
        onMain {
            let now = Date().timeIntervalSince1970
            // 每轮最多补充 6 条到队列：即使有大量失败待重试/新条目，也分散到多轮，
            // 避免一次性铺开上百个后台 WebView 加载造成 CPU 尖峰。
            let quota = 6
            var added = 0
            for item in items {
                if added >= quota { break }
                let id = item.id
                guard !id.isEmpty, !self.hasSnapshot(for: id), !self.extracting.contains(id),
                      self.canExtract(id: id, now: now),
                      let url = URL(string: item.url) else { continue }
                self.extracting.insert(id)
                self.pending.append((id, url))
                added += 1
            }
            self.startNextIfNeeded()
        }
    }

    /// 用户点击某条新闻时的紧急提取：绕过每轮配额与退避，插队到最前，
    /// 完成后回调正文 HTML（失败回 nil 让阅读器回退原 SPA）。
    /// 这是"首次点击慢"的根治：点击即触发这条的优先提取，不再干等后台队列轮到它。
    func ensureForReader(id: String, url: URL, completion: @escaping (String?) -> Void) {
        onMain {
            // 已有快照直接回调，零等待
            if let html = self.snapshot(for: id) {
                completion(html)
                return
            }
            self.readers[id] = completion
            // 已在提取队列中：不重复入队，完成时会通知所有 reader
            if self.extracting.contains(id) { return }
            // 用户主动点击：清掉失败退避记录，无条件提取一次
            self.failState.removeValue(forKey: id)
            self.extracting.insert(id)
            self.pending.insert((id, url), at: 0)     // 插队首，优先于后台预热
            self.startNextIfNeeded()
        }
    }

    /// 最多并行 2 条提取，兼顾速度与限流。
    private let maxConcurrent = 2

    private func startNextIfNeeded() {
        onMain {
            while self.activeCount < self.maxConcurrent, !self.pending.isEmpty {
                let item = self.pending.removeFirst()
                self.activeCount += 1
                let task = ExtractTask(id: item.id, url: item.url, owner: self)
                self.tasks[ObjectIdentifier(task.webView)] = task
                task.start()
            }
        }
    }

    /// 由 ExtractTask 在完成/失败/超时时回调，释放槽位并继续队列。
    fileprivate func finish(task: ExtractTask, success: Bool) {
        onMain {
            self.tasks.removeValue(forKey: ObjectIdentifier(task.webView))
            self.activeCount = max(0, self.activeCount - 1)
            let now = Date().timeIntervalSince1970
            if success {
                self.clearFail(id: task.id)          // 成功即清除失败记录
            } else {
                self.markFail(id: task.id, now: now) // 失败计次 + 指数退避，达阈值放弃
            }
            // 无论成败都移出 extracting；失败项由 failState 的退避窗口控制何时重试，
            // 不再每次 prewarm 都无条件重排，从根本上消除 CPU 尖峰。
            self.extracting.remove(task.id)
            // 通知等待这篇正文的阅读器：成功给正文 HTML，失败给 nil（回退原 SPA）。
            if let reader = self.readers.removeValue(forKey: task.id) {
                reader(success ? self.snapshot(for: task.id) : nil)
            }
            self.startNextIfNeeded()
        }
    }

    // MARK: - WKNavigationDelegate（后台提取，转发给对应 task）

    private func task(for webView: WKWebView) -> ExtractTask? {
        tasks[ObjectIdentifier(webView)]
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        task(for: webView)?.onDidLoad()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        task(for: webView)?.onFail()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        task(for: webView)?.onFail()
    }
}

/// 单条新闻的后台提取任务：自带独立 WKWebView，避免复用导致 didFinish 不回调。
private final class ExtractTask: NSObject, WKNavigationDelegate {
    let id: String
    let url: URL
    let webView: WKWebView
    private weak var owner: NewsArticleCache?
    private var timeout: DispatchWorkItem?
    private var poll: DispatchWorkItem?
    private var finished = false

    init(id: String, url: URL, owner: NewsArticleCache) {
        self.id = id; self.url = url; self.owner = owner
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()   // 复用 SPA 静态资源的磁盘缓存
        // v2.50：共享进程池，避免最多 2 条并发提取各起一个 WebContent 进程。
        cfg.processPool = NewsExtractProcessPool.shared
        self.webView = WKWebView(frame: .zero, configuration: cfg)
        super.init()
        webView.navigationDelegate = self
    }

    func start() {
        webView.load(URLRequest(url: url))
        let t = DispatchWorkItem { [weak self] in self?.done(success: false) }
        timeout = t
        DispatchQueue.main.asyncAfter(deadline: .now() + 25, execute: t)
    }

    func onDidLoad() {
        // SPA 正文异步渲染：轮询等待 #news_title 有文字且 #news-text 有足够正文。
        pollForContent(attempts: 40)
    }

    private func pollForContent(attempts: Int) {
        guard !finished, attempts > 0 else { return }
        // v2.54：两套选择器——腾讯 SPA（#news_title/#news-text）与东方财富（.title/#ContentBody）。
        // 大宗标的新闻来自东财，需兜底匹配，否则轮询 40 次全空、文章窗口无正文。
        let js = """
        (function(){
          var t=document.querySelector('#news_title') || document.querySelector('.title') || document.querySelector('h1');
          var b=document.querySelector('#news-text') || document.querySelector('#ContentBody') || document.querySelector('.txtinfos');
          var title=t?t.innerText.trim():'';
          var body=b?b.innerText.trim():'';
          if(title.length>0 && body.length>40){
            return JSON.stringify({
              title: title,
              desc: (document.querySelector('#news_description')?.innerText||'').trim(),
              html: b?b.innerHTML:''
            });
          }
          return '';
        })()
        """
        webView.evaluateJavaScript(js) { [weak self] result, _ in
            guard let self, !self.finished else { return }
            if let s = result as? String, !s.isEmpty,
               let data = s.data(using: .utf8),
               let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let bodyHTML = obj["html"] as? String,
               let title = obj["title"] as? String, !title.isEmpty {
                let desc = obj["desc"] as? String ?? ""
                let page = NewsArticleCache.buildPage(title: title, desc: desc, bodyHTML: bodyHTML)
                NewsArticleCache.shared.saveSnapshotQuiet(page, for: self.id)
                self.done(success: true)
                return
            }
            let p = DispatchWorkItem { [weak self] in
                self?.pollForContent(attempts: attempts - 1)
            }
            self.poll = p
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: p)
        }
    }

    func onFail() { done(success: false) }

    private func done(success: Bool) {
        guard !finished else { return }
        finished = true
        timeout?.cancel()
        poll?.cancel()
        webView.navigationDelegate = nil
        // v2.39：加载空白页把 6.2MB SPA 的 DOM/渲染树换出，避免 WebContent 进程
        // 在完成提取后继续占着数十 MB 内存（与 ExternalWebWindow 关闭时同理）。
        webView.load(URLRequest(url: URL(string: "about:blank")!))
        owner?.finish(task: self, success: success)
    }

    // WKNavigationDelegate 转发（ ExtractTask 自己也要响应，以防 owner 映射时序问题）
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { onDidLoad() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { onFail() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) { onFail() }
}

extension NewsArticleCache {
    /// 供 ExtractTask 调用的静默保存（无日志）。
    fileprivate func saveSnapshotQuiet(_ html: String, for id: String) {
        save(html, for: id)
    }

    // MARK: - 本地页面生成

    /// 点击新闻但本地快照尚未就绪时的轻量占位页：零网络、毫秒级渲染，
    /// 显示标题与「正在获取正文」提示，避免用户干等 6.2MB 的原始 SPA。
    static func loadingPage(title: String) -> String {
        """
        <!doctype html><html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <title>\(escapeHTML(title))</title>
        <style>
          :root{color-scheme:light dark}
          body{margin:0;padding:26px 28px;font-family:-apple-system,BlinkMacSystemFont,
               "PingFang SC","Helvetica Neue",sans-serif;color:#1c1f24;background:#fff}
          h1{font-size:20px;line-height:1.5;margin:0 0 20px;font-weight:600}
          .row{display:flex;align-items:center;gap:12px;color:#8a8f98;font-size:14px}
          .spin{width:18px;height:18px;border:2px solid #d8dce2;border-top-color:#c0392b;
                border-radius:50%;animation:sp .8s linear infinite}
          @keyframes sp{to{transform:rotate(360deg)}}
          @media (prefers-color-scheme:dark){
            body{color:#e8e6e1;background:#14171c} h1{color:#f2f0eb}
            .row{color:#7d828c} .spin{border-color:#2a2e35;border-top-color:#ff6b5e}
          }
        </style></head><body>
        <h1>\(escapeHTML(title))</h1>
        <div class="row"><div class="spin"></div><span>正在获取正文…</span></div>
        </body></html>
        """
    }

    /// 极简自包含页面：内联 CSS（含深色适配），正文 HTML 原样嵌入，图片保留绝对 URL。
    static func buildPage(title: String, desc: String, bodyHTML: String) -> String {
        """
        <!doctype html><html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <title>\(escapeHTML(title))</title>
        <style>
          :root{color-scheme:light dark}
          *{-webkit-text-size-adjust:100%}
          body{margin:0;padding:22px 26px 40px;font-family:-apple-system,BlinkMacSystemFont,
               "PingFang SC","Helvetica Neue",sans-serif;font-size:16px;line-height:1.85;
               color:#1c1f24;background:#ffffff;max-width:760px;margin:0 auto}
          h1{font-size:22px;line-height:1.45;margin:0 0 10px;font-weight:600;letter-spacing:.2px}
          .meta{color:#8a8f98;font-size:12px;margin-bottom:20px;padding-bottom:14px;
                border-bottom:1px solid #eceef1}
          p{margin:0 0 16px}
          .news-stock{color:#c0392b}
          img{max-width:100%;height:auto;border-radius:8px;display:block;margin:14px auto}
          a{color:#2b6cb0;text-decoration:none}
          @media (prefers-color-scheme:dark){
            body{color:#e8e6e1;background:#14171c}
            .meta{color:#7d828c;border-bottom-color:#2a2e35}
            h1{color:#f2f0eb}
            .news-stock{color:#ff6b5e}
            a{color:#6fa8dc}
          }
        </style></head><body>
        <h1>\(escapeHTML(title))</h1>
        <div class="meta">\(escapeHTML(desc))</div>
        <article>\(bodyHTML)</article>
        </body></html>
        """
    }

    private static func escapeHTML(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
         .replacingOccurrences(of: "<", with: "&lt;")
         .replacingOccurrences(of: ">", with: "&gt;")
         .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
