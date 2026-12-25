import AppKit
import Core

// MARK: - 自选股纯文本笔记窗口（v3.49）
//
// 右键菜单「笔记」与 K 线头部左上角笔记本图标共用本入口。
// 使用原生 NSTextView 纯文本编辑，关闭窗口（红点 / Cmd+W / Esc）时自动保存到本地，
// 再次打开自动载入此前内容。

final class StockNotesWindowController: NSWindowController, NSWindowDelegate {
    private let code: String
    private let name: String
    private let textView: NSTextView

    init(code: String, name: String) {
        self.code = code
        self.name = name

        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 480),
                           styleMask: [.titled, .closable, .miniaturizable, .resizable],
                           backing: .buffered, defer: false)
        win.title = L10n.t("%@ · 笔记", String(describing: (name)))
        win.contentMinSize = NSSize(width: 400, height: 280)
        win.center()

        let container = NSView(frame: win.contentRect(forFrameRect: win.frame))
        // 使用系统配置好的可换行 NSTextView 容器：宽度跟随窗口、高度随内容增长、软换行。
        let scroll = NSTextView.scrollableTextView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true

        guard let tv = scroll.documentView as? NSTextView else {
            fatalError("NSTextView.scrollableTextView 未提供文档视图")
        }
        tv.isEditable = true
        tv.isSelectable = true
        tv.isRichText = false
        tv.allowsUndo = true
        tv.font = .systemFont(ofSize: 13)
        tv.textColor = .labelColor
        tv.drawsBackground = true
        tv.backgroundColor = .textBackgroundColor
        // 上下左右留白（水平 20pt / 垂直 18pt），关闭默认 5pt 行片段间隔使四边一致。
        tv.textContainerInset = NSSize(width: 20, height: 18)
        tv.textContainer?.lineFragmentPadding = 0
        // 明确启用自动换行：不横向滚动，容器宽度跟随文本视图，高度按内容无限延展。
        tv.isHorizontallyResizable = false
        tv.isVerticallyResizable = true
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        tv.textContainer?.containerSize = NSSize(width: 600, height: CGFloat.greatestFiniteMagnitude)
        tv.string = StockNotes.read(for: code)
        self.textView = tv

        let bar = NSView()
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.wantsLayer = true
        bar.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        let hint = NSTextField(labelWithString: L10n.t("纯文本笔记 · 关闭窗口自动保存 · 清空内容后关闭即删除"))
        hint.translatesAutoresizingMaskIntoConstraints = false
        hint.font = .systemFont(ofSize: 10)
        hint.textColor = .secondaryLabelColor
        bar.addSubview(hint)
        NSLayoutConstraint.activate([
            hint.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 14),
            hint.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
        ])

        container.addSubview(scroll)
        container.addSubview(bar)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: container.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bar.topAnchor),
            bar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            bar.heightAnchor.constraint(equalToConstant: 28),
        ])
        win.contentView = container

        super.init(window: win)
        win.delegate = self
        win.initialFirstResponder = tv
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func windowWillClose(_ notification: Notification) {
        StockNotes.save(textView.string, for: code)
        StockNotesWindowManager.shared.remove(self)
    }

    var stockCode: String { code }
}

final class StockNotesWindowManager {
    static let shared = StockNotesWindowManager()
    private var controllers: [StockNotesWindowController] = []
    weak var keyNav: SidebarKeyNav?

    func isActive() -> Bool {
        controllers.contains { c in
            guard let w = c.window, w.isVisible else { return false }
            return NSApp.keyWindow === w
        }
    }

    @MainActor
    func closeActive() {
        guard let c = controllers.first(where: { ctl in
            guard let w = ctl.window, w.isVisible else { return false }
            return NSApp.keyWindow === w
        }) else { return }
        c.window?.close()
    }

    @MainActor
    func bindKeyNav(_ nav: SidebarKeyNav) {
        self.keyNav = nav
        nav.isNotesWindowActive = { [weak self] in self?.isActive() ?? false }
        nav.onNotesClose = { [weak self] in self?.closeActive() }
    }

    func open(code: String, name: String) {
        if let existing = controllers.first(where: { $0.stockCode == code }) {
            existing.window?.makeKeyAndOrderFront(nil)
            existing.window?.deminiaturize(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        if controllers.count >= 3, let oldest = controllers.first { oldest.window?.close() }
        let c = StockNotesWindowController(code: code, name: name)
        controllers.append(c)
        c.showWindow(nil)
        c.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    fileprivate func remove(_ c: StockNotesWindowController) {
        controllers.removeAll { $0 === c }
    }
}
