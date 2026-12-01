import Foundation
import Metal
import MetalKit
import AppKit

public enum CanvasError: Error, CustomStringConvertible {
    case noDevice
    case pipeline(String)
    case buffer
    case texture
    case png

    public var description: String {
        switch self {
        case .noDevice: return "Metal device unavailable"
        case .pipeline(let m): return "pipeline: \(m)"
        case .buffer: return "vertex buffer allocation failed"
        case .texture: return "texture allocation failed"
        case .png: return "PNG encoding failed"
        }
    }
}

/// Reusable Metal pipeline. Renders a [Vertex] triangle list either to a
/// provided MTKView drawable (interactive) or to an offscreen texture (export).
public final class MetalCanvas {
    public let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct VIn { float2 position [[attribute(0)]]; float4 color [[attribute(1)]]; };
    struct VOut { float4 position [[position]]; float4 color; };
    vertex VOut vs_main(VIn in [[stage_in]]) {
        VOut o; o.position = float4(in.position, 0.0, 1.0); o.color = in.color; return o;
    }
    fragment float4 fs_main(VOut in [[stage_in]]) { return in.color; }
    """

    public init(pixelFormat: MTLPixelFormat = .bgra8Unorm) throws {
        guard let d = MTLCreateSystemDefaultDevice() else { throw CanvasError.noDevice }
        guard let q = d.makeCommandQueue() else { throw CanvasError.noDevice }
        self.device = d
        self.queue = q
        let lib: MTLLibrary
        do { lib = try d.makeLibrary(source: Self.shader, options: nil) }
        catch { throw CanvasError.pipeline(error.localizedDescription) }
        guard let vf = lib.makeFunction(name: "vs_main"),
              let ff = lib.makeFunction(name: "fs_main") else {
            throw CanvasError.pipeline("shader functions missing")
        }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vf
        desc.fragmentFunction = ff
        desc.colorAttachments[0].pixelFormat = pixelFormat
        let vd = MTLVertexDescriptor()
        vd.attributes[0]?.format = .float2
        vd.attributes[0]?.offset = 0
        vd.attributes[0]?.bufferIndex = 0
        vd.attributes[1]?.format = .float4
        vd.attributes[1]?.offset = 8
        vd.attributes[1]?.bufferIndex = 0
        vd.layouts[0]?.stride = MemoryLayout<Vertex>.stride
        desc.vertexDescriptor = vd
        do { self.pipeline = try d.makeRenderPipelineState(descriptor: desc) }
        catch { throw CanvasError.pipeline(error.localizedDescription) }
    }

    private func buffer(for verts: [Vertex]) -> MTLBuffer? {
        guard !verts.isEmpty else { return nil }
        return device.makeBuffer(bytes: verts,
                                 length: verts.count * MemoryLayout<Vertex>.stride,
                                 options: .storageModeShared)
    }

    /// 交互路径专用：复用顶点缓冲。
    ///
    /// 2000 根 K线的一次几何约 3.6 万顶点 ≈ 864KB，若每次重绘都 `makeBuffer`，
    /// 高频重绘（悬停/缩放）会产生大量共享内存分配与释放，既是 CPU 开销也会加剧内存碎片。
    /// 这里保留一块可增长缓冲：容量够就直接 memcpy，够用即可复用；超过上限则重建，
    /// 避免偶发的大顶点数把常驻缓冲撑到很大。
    private var cachedVertexBuffer: MTLBuffer?
    private var cachedVertexCapacity: Int = 0
    private static let vertexBufferMaxBytes = 12 * 1024 * 1024

    private func reusableBuffer(for verts: [Vertex]) -> MTLBuffer? {
        guard !verts.isEmpty else { return nil }
        let needed = verts.count * MemoryLayout<Vertex>.stride
        if let buf = cachedVertexBuffer, cachedVertexCapacity >= needed {
            verts.withUnsafeBytes { raw in
                guard let src = raw.baseAddress else { return }
                buf.contents().copyMemory(from: src, byteCount: needed)
            }
            return buf
        }
        guard let buf = device.makeBuffer(bytes: verts, length: needed,
                                         options: .storageModeShared) else { return nil }
        if needed <= Self.vertexBufferMaxBytes {
            cachedVertexBuffer = buf
            cachedVertexCapacity = needed
        } else {
            // 超出上限的一次性大缓冲不常驻，避免长期占用。
            cachedVertexBuffer = nil
            cachedVertexCapacity = 0
        }
        return buf
    }

    /// 释放常驻顶点缓冲（内存压力时调用）。
    public func releaseCachedBuffers() {
        cachedVertexBuffer = nil
        cachedVertexCapacity = 0
    }

    /// Render into an MTKView's current drawable (interactive path).
    /// 背景色由调用方通过 view.clearColor 设置（MTKView 自带 clearColor），此处沿用。
    public func draw(_ verts: [Vertex], into view: MTKView) {
        guard let drawable = view.currentDrawable,
              let pass = view.currentRenderPassDescriptor,
              let cmd = queue.makeCommandBuffer(),
              let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.setRenderPipelineState(pipeline)
        if let buf = reusableBuffer(for: verts) {
            enc.setVertexBuffer(buf, offset: 0, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: verts.count)
        }
        enc.endEncoding()
        cmd.present(drawable)
        cmd.commit()
    }

    /// Render offscreen and export PNG (export / smoke-test path).
    @discardableResult
    public func exportPNG(_ verts: [Vertex], width: Int, height: Int,
                          to url: URL, background: RGBA? = nil) throws -> Int {
        guard !verts.isEmpty else { return 0 }  // nothing to draw (e.g. no K-line for this code)
        let bg = background ?? (0.985, 0.985, 0.985)
        let td = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        td.usage = [.renderTarget, .shaderRead]
        td.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: td) else { throw CanvasError.texture }
        guard let buf = buffer(for: verts) else { throw CanvasError.buffer }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = tex
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: Double(bg.0), green: Double(bg.1),
                                                            blue: Double(bg.2), alpha: 1)

        guard let cmd = queue.makeCommandBuffer(),
              let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { throw CanvasError.buffer }
        enc.setRenderPipelineState(pipeline)
        enc.setVertexBuffer(buf, offset: 0, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: verts.count)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()

        let bpr = width * 4
        var pixels = [UInt8](repeating: 0, count: bpr * height)
        var readOK = false
        pixels.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            tex.getBytes(base, bytesPerRow: bpr,
                         from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            readOK = true
        }
        guard readOK else { throw CanvasError.texture }
        var i = 0
        while i < pixels.count {
            let b = pixels[i]; pixels[i] = pixels[i + 2]; pixels[i + 2] = b; i += 4
        }
        guard let cg = CGContext(data: &pixels, width: width, height: height,
                                 bitsPerComponent: 8, bytesPerRow: bpr,
                                 space: CGColorSpaceCreateDeviceRGB(),
                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
        else { throw CanvasError.png }
        let rep = NSBitmapImageRep(cgImage: cg)
        rep.size = NSSize(width: width, height: height)
        guard let png = rep.representation(using: .png, properties: [:]) else { throw CanvasError.png }
        try png.write(to: url)
        return verts.count / 3
    }
}
