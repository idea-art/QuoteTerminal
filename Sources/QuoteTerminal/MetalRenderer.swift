import Foundation
import Metal
import AppKit

/// Vertex layout: 2D position (NDC) + RGBA color. Stride 24 bytes.
private struct Vertex {
    var x: Float = 0, y: Float = 0
    var r: Float = 0, g: Float = 0, b: Float = 0, a: Float = 1
}

private let shaderSource = """
#include <metal_stdlib>
using namespace metal;

struct VIn {
    float2 position [[attribute(0)]];
    float4 color    [[attribute(1)]];
};
struct VOut {
    float4 position [[position]];
    float4 color;
};

vertex VOut vs_main(VIn in [[stage_in]]) {
    VOut out;
    out.position = float4(in.position, 0.0, 1.0);
    out.color = in.color;
    return out;
}

fragment float4 fs_main(VOut in [[stage_in]]) {
    return in.color;
}
"""

enum RenderError: Error, CustomStringConvertible {
    case noMetalDevice
    case pipeline(String)
    case texture
    case buffer
    case png

    var description: String {
        switch self {
        case .noMetalDevice: return "Metal device unavailable (needs Apple GPU / macOS)"
        case .pipeline(let m): return "pipeline failed: \(m)"
        case .texture: return "texture allocation failed"
        case .buffer: return "vertex buffer allocation failed"
        case .png: return "PNG encoding failed"
        }
    }
}

struct RenderStats {
    let width: Int
    let height: Int
    let bars: Int
    let vertices: Int
    let triangles: Int
    let elapsedMs: Double
    let outputURL: URL
    let gpuName: String
}

/// Minimal offscreen Metal K-line renderer. Renders candles into an MTLTexture,
/// reads pixels back, encodes PNG. No AppKit window / no event loop = tiny memory.
final class MetalRenderer {
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState

    private let width: Int
    private let height: Int

    init(width: Int = 1200, height: Int = 700) throws {
        guard let d = MTLCreateSystemDefaultDevice() else { throw RenderError.noMetalDevice }
        guard let q = d.makeCommandQueue() else { throw RenderError.noMetalDevice }
        self.device = d
        self.queue = q
        self.width = width
        self.height = height

        let lib: MTLLibrary
        do {
            lib = try d.makeLibrary(source: shaderSource, options: nil)
        } catch {
            throw RenderError.pipeline(error.localizedDescription)
        }
        guard let vf = lib.makeFunction(name: "vs_main"),
              let ff = lib.makeFunction(name: "fs_main") else {
            throw RenderError.pipeline("shader functions not found")
        }

        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vf
        desc.fragmentFunction = ff
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm

        let vd = MTLVertexDescriptor()
        vd.attributes[0]?.format = .float2
        vd.attributes[0]?.offset = 0
        vd.attributes[0]?.bufferIndex = 0
        vd.attributes[1]?.format = .float4
        vd.attributes[1]?.offset = 8
        vd.attributes[1]?.bufferIndex = 0
        vd.layouts[0]?.stride = MemoryLayout<Vertex>.stride
        vd.layouts[0]?.stepFunction = .perVertex
        desc.vertexDescriptor = vd

        do {
            self.pipeline = try d.makeRenderPipelineState(descriptor: desc)
        } catch {
            throw RenderError.pipeline(error.localizedDescription)
        }
    }

    /// Chinese market convention: 涨=红, 跌=绿.
    func render(bars: [Bar], title: String, outputURL: URL) throws -> RenderStats {
        let start = Date()
        var verts: [Vertex] = []

        let padX: Float = 0.94   // horizontal NDC padding
        let padTop: Float = 0.90
        let padBottom: Float = -0.90
        let n = bars.count
        guard n > 1 else { throw RenderError.buffer }

        let hi = bars.map(\.high).max() ?? 1
        let lo = bars.map(\.low).min() ?? 0
        let span = max(hi - lo, 0.0001)

        let xAt: (Int) -> Float = { i in
            -padX + (Float(i) / Float(n - 1)) * (2 * padX)
        }
        let yAt: (Double) -> Float = { p in
            padBottom + Float((p - lo) / span) * (padTop - padBottom)
        }

        let halfW: Float = (2 * padX / Float(n)) * 0.30   // candle body half width
        let wickW: Float = max(halfW * 0.12, 0.0012)      // wick half width

        func rect(_ x0: Float, _ y0: Float, _ x1: Float, _ y1: Float, _ c: (Float, Float, Float, Float)) {
            let p0 = Vertex(x: x0, y: y0, r: c.0, g: c.1, b: c.2, a: c.3)
            let p1 = Vertex(x: x1, y: y0, r: c.0, g: c.1, b: c.2, a: c.3)
            let p2 = Vertex(x: x0, y: y1, r: c.0, g: c.1, b: c.2, a: c.3)
            let p3 = Vertex(x: x1, y: y1, r: c.0, g: c.1, b: c.2, a: c.3)
            verts.append(contentsOf: [p0, p1, p2, p1, p3, p2]) // 2 triangles
        }

        let up: (Float, Float, Float, Float) = (0.90, 0.24, 0.24, 1)   // 红涨
        let down: (Float, Float, Float, Float) = (0.13, 0.68, 0.42, 1) // 绿跌
        let grid: (Float, Float, Float, Float) = (0.86, 0.87, 0.89, 1)

        // background grid lines (price quartiles)
        for k in 1..<4 {
            let y = padBottom + Float(k) / 4.0 * (padTop - padBottom)
            rect(-padX, y - 0.001, padX, y + 0.001, grid)
        }

        // candles
        for (i, b) in bars.enumerated() {
            let cx = xAt(i)
            let color = b.close >= b.open ? up : down
            let yHigh = yAt(b.high)
            let yLow = yAt(b.low)
            let yOpen = yAt(b.open)
            let yClose = yAt(b.close)
            rect(cx - wickW, yLow, cx + wickW, yHigh, color)
            let bodyTop = max(yOpen, yClose)
            let bodyBot = min(yOpen, yClose)
            rect(cx - halfW, bodyBot, cx + halfW, bodyTop, color)
        }

        // MA5 polyline — proper thin segments via perpendicular offset
        let ma5 = MA.average(bars.map(\.close), period: 5)
        let maColor: (Float, Float, Float, Float) = (0.98, 0.70, 0.10, 1)
        func segment(_ ax: Float, _ ay: Float, _ bx: Float, _ by: Float,
                     _ half: Float, _ c: (Float, Float, Float, Float)) {
            let dx = bx - ax, dy = by - ay
            let len = max(sqrtf(dx * dx + dy * dy), 0.000001)
            let nx = -dy / len * half, ny = dx / len * half
            let p0 = Vertex(x: ax + nx, y: ay + ny, r: c.0, g: c.1, b: c.2, a: c.3)
            let p1 = Vertex(x: bx + nx, y: by + ny, r: c.0, g: c.1, b: c.2, a: c.3)
            let p2 = Vertex(x: ax - nx, y: ay - ny, r: c.0, g: c.1, b: c.2, a: c.3)
            let p3 = Vertex(x: bx - nx, y: by - ny, r: c.0, g: c.1, b: c.2, a: c.3)
            verts.append(contentsOf: [p0, p1, p2, p1, p3, p2])
        }
        if let first = ma5.firstIndex(where: { $0 != nil }) {
            var prevX = xAt(first)
            var prevY = yAt(ma5[first] ?? 0)
            for i in (first + 1)..<n {
                guard let v = ma5[i] else { continue }
                let x = xAt(i), y = yAt(v)
                segment(prevX, prevY, x, y, 0.0016, maColor)
                prevX = x
                prevY = y
            }
        }

        guard let buffer = device.makeBuffer(
            bytes: verts, length: verts.count * MemoryLayout<Vertex>.stride,
            options: .storageModeShared
        ) else { throw RenderError.buffer }

        let texDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false
        )
        texDesc.usage = [.renderTarget, .shaderRead]
        texDesc.storageMode = .shared  // unified memory on Apple Silicon: CPU can read back directly
        guard let texture = device.makeTexture(descriptor: texDesc) else { throw RenderError.texture }

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = texture
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0.985, green: 0.985, blue: 0.985, alpha: 1)

        guard let cmd = queue.makeCommandBuffer(),
              let encoder = cmd.makeRenderCommandEncoder(descriptor: rpd) else {
            throw RenderError.pipeline("command encoder")
        }
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBuffer(buffer, offset: 0, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: verts.count)
        encoder.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()

        // read back pixels (BGRA)
        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
        pixels.withUnsafeMutableBytes { raw in
            texture.getBytes(raw.baseAddress!, bytesPerRow: bytesPerRow,
                             from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        // texture is BGRA, CGContext wants RGBA → swap channel 0 and 2
        var i = 0
        while i < pixels.count {
            let b = pixels[i]
            pixels[i] = pixels[i + 2]
            pixels[i + 2] = b
            i += 4
        }

        guard let cg = CGContext(
            data: &pixels, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )?.makeImage() else { throw RenderError.png }

        let rep = NSBitmapImageRep(cgImage: cg)
        rep.size = NSSize(width: width, height: height)
        guard let png = rep.representation(using: .png, properties: [:]) else { throw RenderError.png }
        try png.write(to: outputURL)

        let elapsed = Date().timeIntervalSince(start) * 1000
        _ = title
        return RenderStats(
            width: width, height: height, bars: n, vertices: verts.count,
            triangles: verts.count / 3, elapsedMs: elapsed, outputURL: outputURL,
            gpuName: device.name
        )
    }
}
