import AppKit
import WebKit
import Core

/// 独立的外部网站阅读窗口（不复用新闻正文的单例 WKWebView，
/// 避免把新闻快照/占位页状态带进外部网站）。
/// v2.19：所有外部窗口共享一个 WKProcessPool，减少 WebContent 进程与内存开销。
final class ExternalWebWindowController: NSWindowController, NSWindowDelegate, WKNavigationDelegate {
    private let targetURL: URL
    private let displayTitle: String
    /// 用 optional，窗口关闭后置 nil 以释放 WKWebView 及其渲染树。
    private var webView: WKWebView?
    /// NSToolbar.delegate 是 weak，必须由控制器强持有，否则工具栏立刻失效。
    private var toolbarDelegate: ExternalWebToolbarDelegate?

    /// 是否 TradingView 热力图（需在 document end 注入红涨绿跌反转脚本）。
    private let isHeatmap: Bool
    /// CF 验证页自动重试计数（避免无限重载）。
    private var cfRetryCount = 0
    private let cfMaxRetries = 2

    init(url: URL, title: String) {
        self.targetURL = url
        self.displayTitle = title
        let heatmap = HeatmapLink.isHeatmap(url)
        self.isHeatmap = heatmap

        // 热力图是 treemap 密集型视图，默认初始画布（1180×800，下限 800×560）；
        // 其它外部网页默认 980×720。若该页面存过用户调整的尺寸，按记忆恢复。
        let minSize = heatmap ? NSSize(width: 800, height: 560) : NSSize(width: 640, height: 460)
        let defaultSize = heatmap ? NSSize(width: 1180, height: 800) : NSSize(width: 980, height: 720)
        let size = WebWindowFrameStore.loadSize(for: url, minSize: minSize) ?? defaultSize
        let frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: frame,
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered,
                              defer: false)
        window.title = title
        window.contentMinSize = minSize
        window.identifier = NSUserInterfaceItemIdentifier("stockanalysis-\(UUID().uuidString)")
        window.center()

        // 共享进程池：多个外部窗口复用同一 WebContent 进程，避免每个窗口各起一个进程。
        let config = WKWebViewConfiguration()
        config.processPool = ExternalWebProcessPool.shared
        let cc = config.userContentController
        // MSN 个股页注入净化脚本：去 Cookie 横幅 / 广告 / 导航 / 侧栏，行情主体流体铺满。
        if MsnPageCleaner.isMSN(url) {
            cc.addUserScript(WKUserScript(source: MsnPageCleaner.cookieOverrideScript,
                                          injectionTime: .atDocumentStart,
                                          forMainFrameOnly: true))
            cc.addUserScript(WKUserScript(source: MsnPageCleaner.cleanupScript,
                                          injectionTime: .atDocumentEnd,
                                          forMainFrameOnly: true))
        }
        // TradingView 热力图：官方配色是绿涨红跌，注入脚本交换红绿通道 → 中国习惯红涨绿跌。
        if heatmap {
            cc.addUserScript(WKUserScript(source: HeatmapLink.colorFlipScript,
                                          injectionTime: .atDocumentEnd,
                                          forMainFrameOnly: false))
        }
        // GuruFocus：2026-11-24 起停用全部注入脚本。
        // 实测注入脚本无论「隐藏」还是「去模糊」都无法让 Summary 内容区出现，
        // 且多次引入回归（CF 验证页被破坏 / 整页空白 / 半屏空白 / mega-menu 误展开）。
        // 现在按站点原样加载，把 CF 自愈交给 WKNavigationDelegate 的标题检测。
        // 注入代码保留在 GuruFocusLink 供回退，但不再挂到 WKWebView 上。
        let web = WKWebView(frame: frame, configuration: config)
        web.autoresizingMask = [.width, .height]
        web.allowsBackForwardNavigationGestures = true
        web.allowsMagnification = true
        self.webView = web
        window.contentView = web

        let toolbar = NSToolbar(identifier: "StockAnalysisToolbar")
        toolbar.displayMode = .iconOnly
        let delegate = ExternalWebToolbarDelegate(owner: web)
        toolbar.delegate = delegate
        self.toolbarDelegate = delegate
        window.toolbar = toolbar

        super.init(window: window)
        window.delegate = self
        web.navigationDelegate = self
        web.load(URLRequest(url: url))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: - WKNavigationDelegate（GuruFocus Cloudflare 验证页自愈）

    /// CF 验证页标题特征。命中说明当前加载的是「请稍候…」安全验证页，不是真实内容。
    private func isCFChallengeTitle(_ title: String?) -> Bool {
        guard let t = title else { return false }
        let l = t.lowercased()
        return ["just a moment", "attention required", L10n.t("请稍候"), L10n.t("正在进行安全验证"),
                "checking your browser", "one moment"].contains { l.contains($0) }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard GuruFocusLink.isGuruFocus(webView.url ?? targetURL) else { return }
        // CF challenge 通常由站点 JS 自动完成并 reload；若 3 秒后仍是验证页，
        // 说明 challenge 卡住（净化脚本曾破坏它），主动 reload 一次给它重新验证的机会。
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self, weak webView] in
            guard let self, let web = webView, self.cfRetryCount < self.cfMaxRetries else { return }
            web.evaluateJavaScript("document.title") { [weak self] title, _ in
                guard let self else { return }
                if self.isCFChallengeTitle(title as? String) {
                    self.cfRetryCount += 1
                    web.reload()
                } else {
                    // 已通过验证并加载真实页：重置计数，便于日后再次被挑战时能重试。
                    self.cfRetryCount = 0
                }
            }
        }
    }

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        // 允许所有导航（保留刷新/前进后退），不做拦截。
        decisionHandler(.allow)
    }

    func windowWillClose(_ notification: Notification) {
        // 记住用户调整后的窗口尺寸——按打开时的 URL 归档，下次开同一页面直接恢复。
        // ★ 口径必须对齐：创建时 NSWindow(contentRect:) 用的是「内容区」尺寸，
        //   所以这里也要存内容区尺寸（window.contentRect），不能存 frame.size（含 28pt 标题栏），
        //   否则每次开→关→开会累积长高 28pt。实测 frame.height - content.height = 28。
        if let w = window {
            let contentSize = w.contentRect(forFrameRect: w.frame).size
            if contentSize.width > 0, contentSize.height > 0 {
                WebWindowFrameStore.saveSize(contentSize, for: targetURL)
            }
        }
        // 关键：仅 stopLoading 不会释放已渲染页面。加载空白页把 DOM/渲染树换出，
        // 再解除持有，避免 WKWebView 占着数十 MB 内存不归还。
        if let web = webView {
            web.stopLoading()
            web.configuration.userContentController.removeAllUserScripts()
            web.load(URLRequest(url: URL(string: "about:blank")!))
        }
        window?.contentView = nil
        webView = nil
        toolbarDelegate = nil
        ExternalWebWindowManager.shared.remove(self)
    }

    var url: URL { targetURL }
    var titleText: String { displayTitle }
}

/// 外部网页窗口尺寸的持久化：按「打开时的页面 URL」记住用户调整后的宽高。
/// 归一化和夹取逻辑在 Core 的 `WebWindowFrameKey`（纯函数，CoreSmoke 可离线验证）。
private enum WebWindowFrameStore {
    static let defaults = UserDefaults(suiteName: WebWindowFrameKey.defaultsSuite) ?? .standard

    /// 存宽高（不用 NSRect 归档，避免 AppKit 版本间编解码差异）。
    static func saveSize(_ size: NSSize, for url: URL) {
        guard let key = WebWindowFrameKey.normalize(url) else { return }
        defaults.set([size.width, size.height], forKey: key)
    }

    /// 读回尺寸：夹到 [minSize, 屏幕可用尺寸] 区间，异常值返回 nil 回退默认尺寸。
    static func loadSize(for url: URL, minSize: NSSize) -> NSSize? {
        guard let key = WebWindowFrameKey.normalize(url),
              let arr = defaults.array(forKey: key) as? [Double], arr.count >= 2 else { return nil }
        // 上限取主屏可用区（留 20pt 边距），避免保存尺寸大于当前显示器导致窗口出界。
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1920, height: 1080)
        let maxW = max(minSize.width, screen.width - 20)
        let maxH = max(minSize.height, screen.height - 20)
        guard let c = WebWindowFrameKey.clamped(width: arr[0], height: arr[1],
                                                minWidth: Double(minSize.width), minHeight: Double(minSize.height),
                                                maxWidth: Double(maxW), maxHeight: Double(maxH)) else { return nil }
        return NSSize(width: c.w, height: c.h)
    }
}

/// 全局唯一进程池：所有外部网站窗口共享同一 WebContent 进程。
private enum ExternalWebProcessPool {
    static let shared = WKProcessPool()
}

/// 轻量工具栏：返回/前进/刷新/系统浏览器打开。
/// 用独立 delegate 对象，避免 NSWindowController 强引用 toolbar 形成环。
private final class ExternalWebToolbarDelegate: NSObject, NSToolbarDelegate {
    private weak var web: WKWebView?

    init(owner: WKWebView) { self.web = owner }

    private let identifiers: [NSToolbarItem.Identifier] = [
        .init("back"), .init("forward"), .init("reload"), .init("browser")
    ]

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        switch itemIdentifier.rawValue {
        case "back":
            item.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: L10n.t("返回"))
            item.label = L10n.t("返回"); item.toolTip = L10n.t("返回上一页")
            item.target = self; item.action = #selector(goBack(_:))
        case "forward":
            item.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: L10n.t("前进"))
            item.label = L10n.t("前进"); item.toolTip = L10n.t("前进下一页")
            item.target = self; item.action = #selector(goForward(_:))
        case "reload":
            item.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: L10n.t("刷新"))
            item.label = L10n.t("刷新"); item.toolTip = L10n.t("重新加载页面")
            item.target = self; item.action = #selector(reload(_:))
        case "browser":
            item.image = NSImage(systemSymbolName: "safari", accessibilityDescription: L10n.t("浏览器打开"))
            item.label = L10n.t("浏览器打开"); item.toolTip = L10n.t("在系统默认浏览器中打开当前页面")
            item.target = self; item.action = #selector(openInBrowser(_:))
        default:
            return nil
        }
        return item
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { identifiers }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { identifiers }
    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [] }

    @objc private func goBack(_ sender: Any?) { web?.goBack(nil) }
    @objc private func goForward(_ sender: Any?) { web?.goForward(nil) }
    @objc private func reload(_ sender: Any?) { web?.reload(nil) }
    @objc private func openInBrowser(_ sender: Any?) {
        guard let url = web?.url else { return }
        NSWorkspace.shared.open(url)
    }
}

/// 全局持有打开的外部网页窗口，防止窗口控制器提前释放；关闭时自动移除。
/// v2.19：同 URL 复用 + 最多 3 个窗口，避免反复右键堆出十几个 WebView 吃内存。
final class ExternalWebWindowManager {
    static let shared = ExternalWebWindowManager()
    private var controllers: [ExternalWebWindowController] = []
    private let maxOpenWindows = 3
    private var pressureSource: DispatchSourceMemoryPressure?

    init() {
        // v2.50：系统内存吃紧时关闭所有外部网页窗口，彻底释放 WebContent 进程。
        // 这类窗口是纯阅读辅助，关掉不影响行情主功能，用户需要时可随时重开。
        let src = DispatchSource.makeMemoryPressureSource(eventMask: [.critical], queue: .global())
        src.setEventHandler { [weak self] in
            DispatchQueue.main.async {
                for c in Array(self?.controllers ?? []) { c.window?.close() }
            }
        }
        src.resume()
        pressureSource = src
    }

    func open(url: URL, title: String) {
        // 同一标的已打开：直接切到那个窗口，不再新建一个 WKWebView。
        if let existing = controllers.first(where: { $0.url == url }) {
            existing.window?.makeKeyAndOrderFront(nil)
            existing.window?.deminiaturize(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        // 超过上限：关掉最旧的一个（触发 windowWillClose 彻底释放）。
        if controllers.count >= maxOpenWindows, let oldest = controllers.first {
            oldest.window?.close()
        }
        let c = ExternalWebWindowController(url: url, title: title)
        controllers.append(c)
        c.showWindow(nil)
        c.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    fileprivate func remove(_ controller: ExternalWebWindowController) {
        controllers.removeAll { $0 === controller }
    }
}
