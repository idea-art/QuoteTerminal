import AppKit
import SwiftUI

/// v3.26：标题栏统一灰底。
/// NavigationSplitView 原生会在标题栏里放两块 NSVisualEffectView：
/// 侧栏侧画 sidebar 灰、详情侧画 titleBar 深色，中间形成台阶。
/// 这里隐藏这两块材质，让窗口 backgroundColor 直接透出；标题文字与红黄绿按钮
/// 是标题栏的兄弟视图，不受影响。颜色按系统深浅色动态提供，不在 SwiftUI 层硬编码。
extension NSColor {
    static var qtUniformTitleBar: NSColor {
        NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            if dark {
                // v3.29：与「添加自选股」玻璃带交换底色——标题栏改用原先添加区的深玻璃灰
                // （实机取样 #39323E），添加区则提亮为原先标题栏的浅灰。
                return NSColor(deviceRed: 57.0 / 255.0,
                               green: 50.0 / 255.0,
                               blue: 62.0 / 255.0,
                               alpha: 1.0)
            }
            return NSColor(calibratedWhite: 0.94, alpha: 1.0)
        }
    }
}

/// 垫在 NSToolbarView 内的灰底；hitTest 返回 nil，不吞标题栏拖动和工具按钮点击。
private final class TitlebarFillView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// C 函数指针不能捕获上下文，故用全局函数 + 类型判断识别 fill，把它排到 subviews 最底层。
private func qtTitlebarFillSort(_ a: NSView, _ b: NSView, _: UnsafeMutableRawPointer?) -> ComparisonResult {
    if a is TitlebarFillView { return .orderedAscending }
    if b is TitlebarFillView { return .orderedDescending }
    return .orderedSame
}

/// 自绘标题标签：原生 NSToolbarTitleView 在自定义灰底下不绘制文字，这里按其原坐标补一个。
/// hitTest 返回 nil，不阻挡标题栏拖动。
private final class TitleLabelField: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// 从 SwiftUI 视图树拿到宿主 NSWindow 并应用标题栏配置。
/// 用异步回调是因为 SwiftUI 在 updateNSView 时视图可能尚未入窗，
/// 同时 SwiftUI 还会在稍后重新显示标题栏材质，需要延后再压一次。
struct WindowAppearanceBridge: NSViewRepresentable {
    let colorScheme: ColorScheme
    /// v3.34：工作区标识。切换 news / CLI / K线时 SwiftUI 会重建 detail 视图，
    /// AppKit 随之重排 NSToolbarView 的 subviews，把灰底 fill 顶到图标上方。
    /// 把这个值纳入 representable 输入，切换时 updateNSView 会重新执行置底排序。
    let workspace: String

    func makeNSView(context: Context) -> NSView {
        NSView(frame: .zero)
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        // v3.34：workspace 纳入输入，工作区切换时会重新进到这里。
        // 用 window 弱引用 + 多次延迟重排，覆盖 AppKit 在 SwiftUI detail 重建后的滞后重排。
        DispatchQueue.main.async {
            guard let window = nsView.window else { return }
            // v3.29：v3.26 起的 transparent titlebar 会让 AppKit 连标题文字一起隐藏；
            // 改回非透明标题栏，灰底仍由下方 fill 保证，文字由自绘标签补回。
            window.titlebarAppearsTransparent = false
            // 保持原生标题可见，工具栏图标才不会挤进标题区；文字由自绘标签补回。
            window.titleVisibility = .visible
            window.isMovableByWindowBackground = true
            window.backgroundColor = .qtUniformTitleBar
            Self.neutralizeTitlebarMaterials(in: window)

            // 工作区切换时 AppKit 的 subview 重排晚于本次调用，延后数帧再压一次，
            // 否则灰底会盖住工具图标（v3.34 bug）。
            for delay in [0.05, 0.3, 0.6] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak window] in
                    guard let window else { return }
                    Self.reassertFillLayer(in: window)
                }
            }
        }
    }

    /// v3.34：只把已存在的 fill 重新置底，不重建视图树。
    /// 同时做两件事：① sortSubviews 排到 subviews 末尾；② layer.zPosition = -1，
    /// 即使 AppKit 之后又重排 subviews，渲染层仍在图标之下。
    private static func reassertFillLayer(in window: NSWindow) {
        guard let root = window.contentView?.superview else { return }
        func findToolbar(_ v: NSView) -> NSView? {
            if NSStringFromClass(type(of: v)) == "NSToolbarView" { return v }
            for sub in v.subviews { if let r = findToolbar(sub) { return r } }
            return nil
        }
        guard let tb = findToolbar(root) else { return }
        // 核心兜底：zPosition = -1 让灰底在渲染层永远处于兄弟图层之下，
        // 不受 AppKit 重排 subviews 数组顺序的影响（工作区切换时会触发重排）。
        for fill in tb.subviews.compactMap({ $0 as? TitlebarFillView }) {
            fill.layer?.zPosition = -1
        }
        tb.sortSubviews(qtTitlebarFillSort, context: nil)
    }

    /// 只处理标题栏内部：隐藏两块 NSVisualEffectView，并在 NSToolbarView 内垫灰底。
    /// 不碰标题文字、窗口控件或正文区域的材质。
    private static func neutralizeTitlebarMaterials(in window: NSWindow) {
        guard let root = window.contentView?.superview else { return }
        var toolbarView: NSView?

        func walk(_ view: NSView) {
            let cls = NSStringFromClass(type(of: view))
            if cls == "NSTitlebarBackgroundView" {
                for sub in view.subviews where sub is NSVisualEffectView {
                    sub.isHidden = true
                    sub.alphaValue = 0
                }
            }
            if cls == "NSToolbarView" { toolbarView = view }
            for sub in view.subviews { walk(sub) }
        }

        walk(root)

        guard let toolbarView else { return }
        toolbarView.subviews.compactMap { $0 as? TitlebarFillView }
            .forEach { $0.removeFromSuperview() }
        let fill = TitlebarFillView(frame: toolbarView.bounds)
        fill.wantsLayer = true
        fill.layer?.backgroundColor = NSColor.qtUniformTitleBar.cgColor
        // v3.34：渲染层永久置底。subview 数组顺序会被 AppKit 在工作区切换时重排，
        // 但 zPosition=-1 保证灰底始终绘制在工具图标之下，这是根治点。
        fill.layer?.zPosition = -1
        fill.autoresizingMask = [.width, .height]
        if let first = toolbarView.subviews.first {
            toolbarView.addSubview(fill, positioned: .below, relativeTo: first)
        } else {
            toolbarView.addSubview(fill)
        }
        // v3.29：AppKit 会在我们插入之后再重排 NSToolbarTitleView，导致 fill 跑到标题前面把
        // "QuoteTerminal · 自选股" 盖住。用 sortSubviews 强制 fill 始终排在最后面（最底层），
        // 标题、搜索、工具按钮都在它上层，灰底仍然完整。
        toolbarView.sortSubviews(qtTitlebarFillSort, context: nil)
        Self.installTitleLabel(in: toolbarView, title: window.title)
        if ProcessInfo.processInfo.environment["QT_TOOLBAR_DEBUG"] == "1" {
            Self.dumpToolbarTree(toolbarView, depth: 0)
        }
    }

    /// QT_TOOLBAR_DEBUG=1 时打印标题栏视图树，用于定位工具按钮被遮挡的根因。
    private static func dumpToolbarTree(_ view: NSView, depth: Int) {
        let pad = String(repeating: "  ", count: depth)
        let layerInfo: String
        if let layer = view.layer {
            let bg = layer.backgroundColor.map { String(describing: $0) } ?? "nil"
            layerInfo = "layer.opacity=\(layer.opacity) z=\(layer.zPosition) bg=\(bg)"
        } else {
            layerInfo = "no-layer"
        }
        NSLog("QTDBG \(pad)\(NSStringFromClass(type(of: view))) frame=\(NSStringFromRect(view.frame)) hidden=\(view.isHidden) alpha=\(view.alphaValue) wantsLayer=\(view.wantsLayer) \(layerInfo)")
        guard depth < 8 else { return }
        for sub in view.subviews { dumpToolbarTree(sub, depth: depth + 1) }
    }

    /// 按原生 NSToolbarTitleView 的坐标（x=256pt、高 52pt 居中）补一个自绘标题。
    private static func installTitleLabel(in toolbarView: NSView, title: String) {
        let id = NSUserInterfaceItemIdentifier("QuoteTerminalTitleLabel")
        toolbarView.subviews.first(where: { $0.identifier == id })?.removeFromSuperview()
        let label = TitleLabelField(frame: NSRect(x: 260, y: 16, width: 300, height: 20))
        label.identifier = id
        label.stringValue = title
        label.isBezeled = false
        label.drawsBackground = false
        label.isEditable = false
        label.isSelectable = false
        label.textColor = .labelColor
        label.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        label.alignment = .left
        label.lineBreakMode = .byTruncatingTail
        label.autoresizingMask = [.minYMargin]
        toolbarView.addSubview(label)
    }
}
