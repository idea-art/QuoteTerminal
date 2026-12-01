import Core
import SwiftUI
import MetalKit

/// NSViewRepresentable wrapping MTKView. Renders via Core.MetalCanvas.
/// 背景色/配色随系统深浅主题动态切换。
/// 同时捕获鼠标滚轮事件（SwiftUI 的 MagnifyGesture 只响应触控板捏合，不响应滚轮）。
///
/// v2.56：不再由 SwiftUI 直接传入顶点数组，而是传入 `ChartScene`（渲染输入）。
/// 几何重建下沉到 Coordinator 内部：静态几何仅在场景指纹变化时重建，
/// 十字光标单独叠加 —— 悬停时只重算十余个顶点，而非全部 2000 根 K 线。
struct ChartView: NSViewRepresentable {
    let scene: ChartScene
    let background: RGBA   // 主题背景色
    /// 滚轮缩放回调：delta>0 放大（可见根数减少），delta<0 缩小。
    let onWheel: (Float) -> Void
    /// v2.54：键盘导航回调（←→ 移动光标 / ↑↓ 微调横线 / Z 放大 / X 缩小 / 0 复位）。
    let onKey: (ChartKeyAction) -> Void
    /// v3.00：`]` 激活 K 线时递增，驱动图表视图取得键盘焦点。
    let activateToken: Int

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WheelMTKView {
        let v = WheelMTKView()
        // 关键：绑定 delegate，否则 draw(in:) 永不触发
        v.delegate = context.coordinator
        v.device = context.coordinator.canvas?.device
        v.colorPixelFormat = .bgra8Unorm
        v.enableSetNeedsDisplay = true
        v.isPaused = true
        // v2.56：drawable 数从默认 3 降到 2。MTKView 每个 drawable 是
        // 2560×1600 BGRA（≈16.4MB），3 个 ≈49MB IOSurface 常驻；
        // 终端是单窗口、逐帧顺序绘制，2 个已足够（一个在显示、一个在准备）。
        if let metalLayer = v.layer as? CAMetalLayer {
            metalLayer.maximumDrawableCount = 2
            MemProbe.log("mtk.drawableCount=\(metalLayer.maximumDrawableCount)")
        } else {
            MemProbe.log("mtk.layer-not-cametal(\(type(of: v.layer)))")
        }
        // 渲染路径不做 drawable 读回（仅 exportPNG 走离屏纹理），因此可设 framebufferOnly=true：
        // 系统得以回收 drawable 的 CPU 侧副本，显著降低 IOSurface 占用。
        v.framebufferOnly = true
        applyBackground(background, to: v)
        context.coordinator.host = v
        context.coordinator.onWheel = onWheel
        context.coordinator.onKey = onKey
        return v
    }

    func updateNSView(_ v: WheelMTKView, context: Context) {
        context.coordinator.scene = scene
        context.coordinator.onWheel = onWheel
        context.coordinator.onKey = onKey
        // v3.00：外部 `]` 请求激活图表时，让它成为 firstResponder 以接收方向键。
        // 延迟到下一 runloop，确保工作区切换后视图已挂载到 window。
        if context.coordinator.activateToken != activateToken {
            context.coordinator.activateToken = activateToken
            DispatchQueue.main.async { [weak v] in
                guard let v else { return }
                v.window?.makeFirstResponder(v)
            }
        }
        applyBackground(background, to: v)
        // 仅在几何真的变化时才请求重绘，避免 SwiftUI 每次更新都触发一次 Metal 绘制。
        if context.coordinator.refresh() {
            v.setNeedsDisplay(v.bounds)
        }
    }

    private func applyBackground(_ c: RGBA, to v: MTKView) {
        v.clearColor = MTLClearColor(red: Double(c.0), green: Double(c.1),
                                     blue: Double(c.2), alpha: 1)
    }

    /// MTKView 子类：滚轮转缩放；v2.54 增加键盘导航（需先点击图表获得焦点）。
    final class WheelMTKView: MTKView {
        weak var wheelCoordinator: Coordinator?
        override var acceptsFirstResponder: Bool { true }

        override func scrollWheel(with event: NSEvent) {
            // 只取垂直滚动量；触控板双指滑动同样走这里，体验一致。
            let dy = Float(event.scrollingDeltaY)
            if dy != 0 { wheelCoordinator?.onWheel?(dy) }
            // 不调用 super，避免滚动传递到外层 NavigationSplitView
        }

        override func mouseDown(with event: NSEvent) {
            // 点击图表即获得键盘焦点；不调用 super 以免触发 SwiftUI 默认行为。
            window?.makeFirstResponder(self)
        }

        override func keyDown(with event: NSEvent) {
            // 映射集中在 Core.ChartKeyMap（CoreSmoke 可校验键位）
            if let action = ChartKeyMap.action(forKeyCode: event.keyCode) {
                wheelCoordinator?.onKey?(action)
            } else {
                super.keyDown(with: event)
            }
        }
    }

    final class Coordinator: NSObject, MTKViewDelegate {
        var canvas: MetalCanvas? = { try? MetalCanvas() }()
        var scene: ChartScene?
        /// v3.00：上次收到的激活令牌（避免重复抢 firstResponder）。
        var activateToken: Int = 0
        weak var host: WheelMTKView? {
            didSet { host?.wheelCoordinator = self }
        }
        var onWheel: ((Float) -> Void)?
        var onKey: ((ChartKeyAction) -> Void)?

        // 差量渲染状态
        private var staticVerts: [Vertex] = []
        private var staticFingerprint: String = ""
        private var cursorSignature: String = ""
        private var pendingVerts: [Vertex] = []

        /// 按场景差异决定是否需要重绘：
        /// - 指纹变化 → 重建静态几何；
        /// - 光标变化 → 仅追加光标叠加顶点。
        /// @return 是否需要请求重绘
        func refresh() -> Bool {
            guard let scene else { return false }
            var needRedraw = false
            let fp = scene.fingerprint
            if fp != staticFingerprint {
                staticVerts = scene.buildStaticVerts()
                staticFingerprint = fp
                needRedraw = true
            }
            let cur = scene.viewport.cursor.map { String($0) } ?? "-"
            let cs = "\(cur)|\(scene.viewport.cursorYOffset)"
            if cs != cursorSignature {
                cursorSignature = cs
                needRedraw = true
            }
            if needRedraw {
                pendingVerts = staticVerts + scene.buildCursorVerts()
            }
            return needRedraw
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            view.setNeedsDisplay(view.bounds)
        }

        func draw(in view: MTKView) {
            canvas?.draw(pendingVerts, into: view)
        }
    }
}
