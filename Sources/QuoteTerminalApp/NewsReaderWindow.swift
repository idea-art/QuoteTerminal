import AppKit
import Core

/// 原生新闻阅读窗口：NSTextView 渲染本地正文快照，完全不创建 WKWebView。
///
/// 内存对比：旧方案阅读 sheet 复用一个常驻单例 WKWebView（WebContent 进程约 30–80MB，
/// 且跨窗口一直留驻）。新方案仅在窗口存活期间持有一个 NSTextView，正文来自
/// NewsArticleCache 的 4–30KB 本地快照，用 AppKit 原生 HTML 导入器转富文本——
/// 无 WebContent 进程、无 JS、无 6.2MB SPA，关闭窗口即释放渲染树。
///
/// 后台预提取仍由 NewsArticleCache 的临时 WKWebView 完成（腾讯正文是 SPA 异步渲染，
/// 无公开干净 API，不逆向）；该进程任务完成即释放，且阅读窗口本身与它解耦。
final class NewsReaderWindowController: NSWindowController, NSWindowDelegate {
    fileprivate let item: NewsItem
    private var textView: NSTextView?
    private var toolbarDelegate: NewsReaderToolbarDelegate?

    // 阅读偏好持久化：字号倍率 + 深浅色（nil = 跟随系统）
    private static let scaleKey = "QuoteTerminal.newsReaderScale"
    private static let darkKey = "QuoteTerminal.newsReaderDark"
    private var scale: Double {
        get {
            let v = UserDefaults.standard.double(forKey: Self.scaleKey)
            // v2.40：基准字号已内置为正文20/标题27/meta16（较 v2.39 各加大两号），
            // 默认倍率回归 1.0；用户若用工具栏 ± 调过，则保留其偏好值。
            return v == 0 ? 1.0 : v
        }
        set { UserDefaults.standard.set(newValue, forKey: Self.scaleKey) }
    }
    private var darkOverride: Bool? {
        get {
            let d = UserDefaults.standard.object(forKey: Self.darkKey) as? Bool
            return d
        }
        set {
            if let v = newValue { UserDefaults.standard.set(v, forKey: Self.darkKey) }
            else { UserDefaults.standard.removeObject(forKey: Self.darkKey) }
        }
    }
    private var isDark: Bool {
        darkOverride ?? (NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
    }

    init(item: NewsItem) {
        self.item = item
        let size = NSSize(width: 860, height: 680)
        let win = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                           styleMask: [.titled, .closable, .miniaturizable, .resizable],
                           backing: .buffered, defer: false)
        win.title = item.title
        win.contentMinSize = NSSize(width: 560, height: 420)
        win.center()
        super.init(window: win)
        win.delegate = self
        buildUI()
        loadContent()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: - UI

    private func buildUI() {
        guard let win = window else { return }
        let scroll = NSScrollView(frame: win.contentLayoutRect)
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.autoresizingMask = [.width, .height]

        let tv = NSTextView(frame: scroll.bounds)
        tv.isEditable = false
        tv.isSelectable = true
        tv.isRichText = false
        tv.drawsBackground = true
        // Apple 阅读美学：正文四边留白交给 TextKit 原生 inset 统一控制（AppKit 的 HTML
        // 导入器对 CSS padding 支持不稳定）。左右 44pt、上下 36pt，行长与呼吸感舒适。
        tv.textContainerInset = NSSize(width: 44, height: 36)
        tv.autoresizingMask = [.width]
        tv.font = NSFont.systemFont(ofSize: 16)
        scroll.documentView = tv
        win.contentView = scroll
        self.textView = tv
        applyAppearance()

        let tb = NSToolbar(identifier: "NewsReaderToolbar")
        tb.displayMode = .iconOnly
        let d = NewsReaderToolbarDelegate(owner: self)
        tb.delegate = d
        self.toolbarDelegate = d
        win.toolbar = tb
    }

    private func applyAppearance() {
        let dark = isDark
        window?.appearance = NSAppearance(named: dark ? .vibrantDark : .vibrantLight)
        textView?.backgroundColor = NSColor(deviceWhite: dark ? 0.08 : 1.0, alpha: 1)
    }

    // MARK: - 内容加载

    private func loadContent() {
        let cache = NewsArticleCache.shared
        if let html = cache.snapshot(for: item.id) {
            render(html)
            return
        }
        // 未命中：显示轻量占位（原生，不用 WebView），后台紧急提取完成后替换。
        setAttributed(NSAttributedString(string: L10n.t("正在获取正文…"),
                                         attributes: [.font: NSFont.systemFont(ofSize: 15),
                                                      .foregroundColor: NSColor.secondaryLabelColor]))
        guard let url = URL(string: item.url) else { return }
        cache.ensureForReader(id: item.id, url: url) { [weak self] html in
            guard let self, let html else { return }
            DispatchQueue.main.async { self.render(html) }
        }
    }

    private func render(_ snapshotHTML: String) {
        let parts = NewsHTMLComposer.parts(from: snapshotHTML)
        let title = parts?.title.isEmpty == false ? parts!.title : item.title
        let desc = parts?.desc.isEmpty == false ? parts!.desc : "\(item.src) · \(item.time)"
        let body = parts?.body ?? ""
        let html = NewsHTMLComposer.compose(title: title, desc: desc,
                                            bodyHTML: body, scale: scale, dark: isDark)
        guard let data = html.data(using: .utf8),
              let attr = NSAttributedString(html: data,
                                            options: [.documentType: NSAttributedString.DocumentType.html,
                                                      .characterEncoding: String.Encoding.utf8.rawValue],
                                            documentAttributes: nil)
        else {
            setAttributed(NSAttributedString(string: L10n.t("正文渲染失败，请用工具栏「浏览器打开」查看原文")))
            return
        }
        setAttributed(Self.applyAppleTypography(attr, scale: scale))
    }

    /// 把 Apple 排版规范真正落到 TextKit：AppKit 的 HTML 导入器对 letter-spacing/line-height
    /// 支持不稳定，遍历每个 font run 按字号判定角色，显式设置 kern（字距）与段落行距/段间距。
    static func applyAppleTypography(_ src: NSAttributedString, scale: Double) -> NSAttributedString {
        let out = NSMutableAttributedString(attributedString: src)
        out.beginEditing()
        out.enumerateAttribute(.font, in: NSRange(location: 0, length: out.length), options: []) { value, range, _ in
            guard let font = value as? NSFont else { return }
            let role = NewsTypography.role(fontSize: font.pointSize, scale: scale)
            // 字距（kern）：Apple 系统字体按字号动态 tracking —— 大字收紧、小字放松
            out.addAttribute(.kern, value: NewsTypography.tracking(role), range: range)
            // 行距与段间距：Apple text-style leading（含中文全角补偿）
            let para = NSMutableParagraphStyle()
            para.lineHeightMultiple = CGFloat(NewsTypography.leading(role))
            para.paragraphSpacing = CGFloat(round(font.pointSize * 0.55))  // 约半个字高的段落间距
            out.addAttribute(.paragraphStyle, value: para, range: range)
        }
        out.endEditing()
        return out
    }

    private func setAttributed(_ attr: NSAttributedString) {
        guard let tv = textView else { return }
        tv.textStorage?.setAttributedString(attr)
        tv.scrollToBeginningOfDocument(nil)
    }

    // MARK: - 工具栏动作

    fileprivate func changeScale(_ delta: Double) {
        let new = min(1.6, max(0.85, scale + delta))
        guard new != scale else { return }
        scale = new
        reloadCurrentSnapshot()
    }

    fileprivate func toggleTheme() {
        darkOverride = !isDark
        applyAppearance()
        reloadCurrentSnapshot()
    }

    private func reloadCurrentSnapshot() {
        guard let html = NewsArticleCache.shared.snapshot(for: item.id) else { return }
        render(html)
    }

    @objc fileprivate func openInBrowser() {
        guard let url = URL(string: item.url) else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - 生命周期

    func windowWillClose(_ notification: Notification) {
        // 释放富文本渲染树；窗口控制器由 manager 移除后彻底回收。
        textView?.textStorage?.setAttributedString(NSAttributedString(string: ""))
        window?.contentView = nil
        textView = nil
        toolbarDelegate = nil
        NewsReaderWindowManager.shared.remove(self)
    }
}

/// 工具栏：字号 +/-、深浅色、浏览器打开。
private final class NewsReaderToolbarDelegate: NSObject, NSToolbarDelegate {
    private weak var owner: NewsReaderWindowController?
    init(owner: NewsReaderWindowController) { self.owner = owner }

    private let ids: [NSToolbarItem.Identifier] = [.init("zoomOut"), .init("zoomIn"), .init("theme"), .init("browser")]
    func toolbar(_ tb: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let it = NSToolbarItem(itemIdentifier: id)
        switch id.rawValue {
        case "zoomOut":
            it.image = NSImage(systemSymbolName: "textformat.size.smaller", accessibilityDescription: L10n.t("缩小字号"))
            it.label = L10n.t("缩小"); it.toolTip = L10n.t("缩小正文字号")
            it.target = owner; it.action = #selector(NewsReaderWindowController.zoomOut(_:))
        case "zoomIn":
            it.image = NSImage(systemSymbolName: "textformat.size.larger", accessibilityDescription: L10n.t("放大字号"))
            it.label = L10n.t("放大"); it.toolTip = L10n.t("放大正文字号")
            it.target = owner; it.action = #selector(NewsReaderWindowController.zoomIn(_:))
        case "theme":
            it.image = NSImage(systemSymbolName: "moon.circle", accessibilityDescription: L10n.t("深浅色"))
            it.label = L10n.t("主题"); it.toolTip = L10n.t("切换深浅色")
            it.target = owner; it.action = #selector(NewsReaderWindowController.theme(_:))
        case "browser":
            it.image = NSImage(systemSymbolName: "safari", accessibilityDescription: L10n.t("浏览器打开"))
            it.label = L10n.t("浏览器打开"); it.toolTip = L10n.t("在系统浏览器中打开原文")
            it.target = owner; it.action = #selector(NewsReaderWindowController.openInBrowser)
        default: return nil
        }
        return it
    }
    func toolbarDefaultItemIdentifiers(_ tb: NSToolbar) -> [NSToolbarItem.Identifier] { ids }
    func toolbarAllowedItemIdentifiers(_ tb: NSToolbar) -> [NSToolbarItem.Identifier] { ids }
    func toolbarSelectableItemIdentifiers(_ tb: NSToolbar) -> [NSToolbarItem.Identifier] { [] }
}

extension NewsReaderWindowController {
    @objc fileprivate func zoomOut(_ sender: Any?) { changeScale(-0.125) }
    @objc fileprivate func zoomIn(_ sender: Any?) { changeScale(0.125) }
    @objc fileprivate func theme(_ sender: Any?) { toggleTheme() }
}

/// 全局持有阅读窗口，防止控制器提前释放；同 id 复用，最多 2 个。
final class NewsReaderWindowManager {
    static let shared = NewsReaderWindowManager()
    private var controllers: [NewsReaderWindowController] = []
    private let maxWindows = 2
    /// v2.96：注入键盘监听，用于判断新闻窗口是否激活（非主工作区）。
    weak var keyNav: SidebarKeyNav?

    /// 新闻窗口是否为当前 key window（全局本地监听据此在 Esc 时关闭）。
    func isActive() -> Bool {
        controllers.contains { c in
            guard let w = c.window, w.isVisible else { return false }
            return NSApp.keyWindow === w
        }
    }

    /// v2.96：Esc 关闭当前激活的新闻窗口（走正常 close 触发 windowWillClose 清理）。
    @MainActor
    func closeActive() {
        guard let c = controllers.first(where: { ctl in
            guard let w = ctl.window, w.isVisible else { return false }
            return NSApp.keyWindow === w
        }) else { return }
        c.window?.close()
    }

    /// v2.96：绑定键盘监听（ContentView 启动时调用一次）。
    @MainActor
    func bindKeyNav(_ nav: SidebarKeyNav) {
        self.keyNav = nav
        nav.isNewsReaderActive = { [weak self] in self?.isActive() ?? false }
        nav.onNewsReaderClose = { [weak self] in self?.closeActive() }
    }

    func open(item: NewsItem) {
        if let existing = controllers.first(where: { $0.item.id == item.id }) {
            existing.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        if controllers.count >= maxWindows, let oldest = controllers.first { oldest.window?.close() }
        let c = NewsReaderWindowController(item: item)
        controllers.append(c)
        c.showWindow(nil)
        c.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    fileprivate func remove(_ c: NewsReaderWindowController) {
        controllers.removeAll { $0 === c }
    }
}
