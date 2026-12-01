import Foundation
import Metal
import MetalKit
import AppKit
import CoreText

/// 原生 Metal 热力图渲染器。
///
/// 复刻 TradingView treemap 的视觉，但完全绕开 WKWebView：
/// - 色块：一次 instanced draw 画完 1500 个矩形（每实例 = 矩形 x/y/w/h + RGB + 行业边框标志）。
/// - 文字：CoreText 预渲染一张 ASCII 字形图集纹理，再 instanced 画每个色块的「名称/涨跌幅」。
/// - hover 高亮：单独一个实例描边矩形。
/// 内存占用只有几 MB（顶点 buffer + 一张 ~256KB 字形纹理），远低于 WebView 的 WebContent 进程。
public final class HeatmapMetalRenderer {

    // MARK: - 数据结构

    /// 一个矩形实例（与 shader 的 RectIn 对应）。坐标已是 NDC (-1..1)。
    public struct RectIn {
        public var origin: SIMD2<Float>   // NDC 左下
        public var size: SIMD2<Float>     // NDC 宽高
        public var color: SIMD4<Float>    // rgba
        public var flags: SIMD4<Float>    // x=边框宽度(0=实心), y=圆角(预留), z/w 预留
    }

    /// 一个文字实例（与 shader 的 GlyphIn 对应）。
    public struct GlyphIn {
        public var origin: SIMD2<Float>   // NDC 左下（字符四边形）
        public var size: SIMD2<Float>     // NDC 宽高
        public var uv: SIMD4<Float>       // 图集 uv: u0,v0,u1,v1
        public var color: SIMD4<Float>
    }

    public let device: MTLDevice
    private let queue: MTLCommandQueue
    private let rectPipeline: MTLRenderPipelineState
    private let glyphPipeline: MTLRenderPipelineState
    private var glyphTexture: MTLTexture
    private let sampler: MTLSamplerState

    /// 动态 Unicode 字形图集：按需光栅化公司名/代码/数字用到的所有字符。
    /// 每个字一个 cell，固定列数，行数按需增长；支持中文（公司名）与 ASCII。
    private let atlasCols = 16
    private let atlasCell: CGFloat = 40          // cell 像素（字形分辨率）
    private var atlasRows = 6
    private var glyphUV: [Character: SIMD4<Float>] = [:]
    private var atlasSignature = ""              // 字符集合签名，避免重复重建

    /// 色块标签字号（屏幕像素）。v2.36 由 13 调大到 19（+6，约两号）。
    public var labelFontSize: Float = 19
    /// 公司名字号（比代码略小，避免长名拥挤）。
    public var nameFontSize: Float = 15

    public let bgColor = SIMD4<Float>(0.075, 0.086, 0.105, 1)  // #13161B 深底

    // MARK: - Shaders

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct RectIn {
        float2 origin [[attribute(0)]];
        float2 size   [[attribute(1)]];
        float4 color  [[attribute(2)]];
        float4 flags  [[attribute(3)]];
    };
    struct RectOut {
        float4 position [[position]];
        float4 color;
        float2 local;      // 0..1 内局部坐标
        float2 halfSize;   // NDC 半尺寸（用于边框距离换算）
        float border;      // 边框宽度（NDC）
    };

    // 单位四边形 6 顶点（三角形列表）
    static constant float2 unitQuad[6] = {
        float2(0,0), float2(1,0), float2(1,1),
        float2(0,0), float2(1,1), float2(0,1)
    };

    vertex RectOut rect_vs(RectIn in [[stage_in]], uint vid [[vertex_id]]) {
        float2 q = unitQuad[vid];
        RectOut o;
        o.position = float4(in.origin + q * in.size, 0, 1);
        o.color = in.color;
        o.local = q;
        o.halfSize = in.size * 0.5;
        o.border = in.flags.x;
        return o;
    }
    fragment float4 rect_fs(RectOut in [[stage_in]]) {
        if (in.border <= 0.0) return in.color;
        // 描边：距任一边小于 border 则显示颜色，否则透明
        float2 d = min(in.local * in.halfSize * 2.0, (1.0 - in.local) * in.halfSize * 2.0);
        float edge = min(d.x, d.y);
        if (edge <= in.border) return in.color;
        return float4(0);
    }

    struct GlyphIn {
        float2 origin [[attribute(0)]];
        float2 size   [[attribute(1)]];
        float4 uv     [[attribute(2)]];
        float4 color  [[attribute(3)]];
    };
    struct GlyphOut {
        float4 position [[position]];
        float2 uv;
        float4 color;
    };
    vertex GlyphOut glyph_vs(GlyphIn in [[stage_in]], uint vid [[vertex_id]]) {
        float2 q = unitQuad[vid];
        GlyphOut o;
        o.position = float4(in.origin + q * in.size, 0, 1);
        // texture v=0 = 图集视觉顶；quad q.y=0 是屏幕底 → v 按 (1-q.y) 取 cell 底→顶。
        float2 uv = float2(mix(in.uv.x, in.uv.z, q.x),
                           mix(in.uv.w, in.uv.y, q.y));
        o.uv = uv;
        o.color = in.color;
        return o;
    }
    fragment float4 glyph_fs(GlyphOut in [[stage_in]],
                             texture2d<float> tex [[texture(0)]],
                             sampler samp [[sampler(0)]]) {
        float a = tex.sample(samp, in.uv).r;   // 单通道 alpha 存在 r
        return float4(in.color.rgb, in.color.a * a);
    }
    """

    // MARK: - 初始化

    public init() throws {
        guard let d = MTLCreateSystemDefaultDevice() else { throw RendererError.noDevice }
        guard let q = d.makeCommandQueue() else { throw RendererError.noDevice }
        device = d; queue = q
        let lib = try d.makeLibrary(source: Self.shaderSource, options: nil)
        guard let rv = lib.makeFunction(name: "rect_vs"), let rf = lib.makeFunction(name: "rect_fs"),
              let gv = lib.makeFunction(name: "glyph_vs"), let gf = lib.makeFunction(name: "glyph_fs")
        else { throw RendererError.shader }

        let rp = MTLRenderPipelineDescriptor()
        rp.vertexFunction = rv; rp.fragmentFunction = rf
        rp.colorAttachments[0].pixelFormat = .bgra8Unorm
        rp.colorAttachments[0].isBlendingEnabled = true
        rp.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        rp.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        rp.colorAttachments[0].sourceAlphaBlendFactor = .one
        rp.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        let rvd = MTLVertexDescriptor()
        rvd.attributes[0]?.format = .float2; rvd.attributes[0]?.offset = 0;  rvd.attributes[0]?.bufferIndex = 0
        rvd.attributes[1]?.format = .float2; rvd.attributes[1]?.offset = 8;  rvd.attributes[1]?.bufferIndex = 0
        rvd.attributes[2]?.format = .float4; rvd.attributes[2]?.offset = 16; rvd.attributes[2]?.bufferIndex = 0
        rvd.attributes[3]?.format = .float4; rvd.attributes[3]?.offset = 32; rvd.attributes[3]?.bufferIndex = 0
        rvd.layouts[0]?.stride = MemoryLayout<RectIn>.stride
        rvd.layouts[0]?.stepFunction = .perInstance
        rp.vertexDescriptor = rvd
        rectPipeline = try d.makeRenderPipelineState(descriptor: rp)

        let gp = MTLRenderPipelineDescriptor()
        gp.vertexFunction = gv; gp.fragmentFunction = gf
        gp.colorAttachments[0].pixelFormat = .bgra8Unorm
        gp.colorAttachments[0].isBlendingEnabled = true
        gp.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        gp.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        gp.colorAttachments[0].sourceAlphaBlendFactor = .one
        gp.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        let gvd = MTLVertexDescriptor()
        gvd.attributes[0]?.format = .float2; gvd.attributes[0]?.offset = 0;  gvd.attributes[0]?.bufferIndex = 0
        gvd.attributes[1]?.format = .float2; gvd.attributes[1]?.offset = 8;  gvd.attributes[1]?.bufferIndex = 0
        gvd.attributes[2]?.format = .float4; gvd.attributes[2]?.offset = 16; gvd.attributes[2]?.bufferIndex = 0
        gvd.attributes[3]?.format = .float4; gvd.attributes[3]?.offset = 32; gvd.attributes[3]?.bufferIndex = 0
        gvd.layouts[0]?.stride = MemoryLayout<GlyphIn>.stride
        gvd.layouts[0]?.stepFunction = .perInstance
        gp.vertexDescriptor = gvd
        glyphPipeline = try d.makeRenderPipelineState(descriptor: gp)

        let st = MTLSamplerDescriptor()
        st.minFilter = .linear; st.magFilter = .linear
        st.sAddressMode = .clampToEdge; st.tAddressMode = .clampToEdge
        sampler = d.makeSamplerState(descriptor: st)!

        // 初始放 ASCII 基础字符（数字/代码/符号），中文由 prepareGlyphs 按需扩充
        let base = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+-.% ")
        let built = Self.buildGlyphAtlas(device: d, chars: base, cols: atlasCols, cell: atlasCell)
        glyphTexture = built.texture
        glyphUV = built.uv
        atlasRows = built.rows
        atlasSignature = Self.signature(base)
    }

    public enum RendererError: Error {
        case noDevice, shader, texture
    }

    // MARK: - 动态 Unicode 字形图集（CoreText 按需光栅化中文+ASCII）

    /// 字符集合的确定性签名（排序后拼接），用于判断是否需重建纹理。
    private static func signature(_ chars: Set<Character>) -> String {
        chars.map(String.init).sorted().joined()
    }

    /// 按当前 tiles 所需字符重建图集（中文公司名 + 代码 + 数字符号）。
    /// 相同字符集合会跳过，避免每帧重建。
    public func prepareGlyphs(for tiles: [HeatmapTile]) {
        var chars = Set<Character>()
        chars.formUnion("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+-.% ")
        for t in tiles {
            chars.formUnion(t.stock.name)
            chars.formUnion(t.stock.code)
            chars.formUnion(t.stock.sector)   // 行业聚类标签
        }
        let sig = Self.signature(chars)
        if sig == atlasSignature { return }
        let built = Self.buildGlyphAtlas(device: device, chars: chars,
                                         cols: atlasCols, cell: atlasCell)
        glyphTexture = built.texture
        glyphUV = built.uv
        atlasRows = built.rows
        atlasSignature = sig
    }

    /// 把给定字符集合光栅化到一张 r8 纹理，返回纹理、UV 映射与行数。
    /// 中文用 PingFang SC，ASCII 用 Menlo（等宽，代码对齐好看）。
    private static func buildGlyphAtlas(device: MTLDevice, chars: Set<Character>,
                                        cols: Int, cell: CGFloat)
        -> (texture: MTLTexture, uv: [Character: SIMD4<Float>], rows: Int) {
        let ordered = chars.map(String.init).sorted()
        let rows = max(1, (ordered.count + cols - 1) / cols)
        let w = cols * Int(cell), h = rows * Int(cell)
        var pixels = [UInt8](repeating: 0, count: w * h)
        let cs = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8,
                           bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                           bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        cs.setFillColor(CGColor(colorSpace: CGColorSpaceCreateDeviceGray(), components: [0, 1])!)
        cs.fill(CGRect(x: 0, y: 0, width: w, height: h))

        let asciiFont = CTFontCreateWithName("Menlo" as CFString, cell * 0.72, nil)
        let cjkFont = CTFontCreateWithName("PingFangSC-Medium" as CFString, cell * 0.72, nil)
        let white = CGColor(colorSpace: CGColorSpaceCreateDeviceGray(), components: [1, 1])!
        var uv: [Character: SIMD4<Float>] = [:]
        let cw = 1.0 / Float(cols), ch = 1.0 / Float(rows)

        for (i, s) in ordered.enumerated() {
            let isASCII = s.unicodeScalars.allSatisfy { $0.value < 0x80 }
            let font = isASCII ? asciiFont : cjkFont
            let attr = CFAttributedStringCreate(kCFAllocatorDefault, s as CFString,
                [kCTFontAttributeName: font, kCTForegroundColorAttributeName: white] as CFDictionary)!
            let line = CTLineCreateWithAttributedString(attr)
            let bounds = CTLineGetTypographicBounds(line, nil, nil, nil)
            let col = i % cols, row = i / cols
            let cx = CGFloat(col) * cell
            let cy = CGFloat(rows - 1 - row) * cell   // CG 原点左下，翻转行
            cs.textPosition = CGPoint(x: cx + (cell - bounds) / 2, y: cy + cell * 0.14)
            CTLineDraw(line, cs)
            // texture v=0 = 图集视觉顶行，row=0 在顶部 → v0=row*ch（与已验证配置一致）
            let u0 = Float(col) * cw
            let v0 = Float(row) * ch
            uv[s.first!] = SIMD4<Float>(u0, v0, u0 + cw, v0 + ch)
        }
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm,
                                                          width: w, height: h, mipmapped: false)
        td.usage = [.shaderRead]
        let tex = device.makeTexture(descriptor: td)!
        pixels.withUnsafeBytes { raw in
            tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0,
                        withBytes: raw.baseAddress!, bytesPerRow: w)
        }
        return (tex, uv, rows)
    }

    // MARK: - 顶点构造（归一化坐标 → NDC）

    /// 把 treemap tiles 转成矩形实例。viewSize 用于把像素边框宽度换算为 NDC。
    public func rectInstances(for tiles: [HeatmapTile],
                              hovered: HeatmapTile? = nil,
                              viewSize: CGSize) -> [RectIn] {
        var out: [RectIn] = []
        out.reserveCapacity(tiles.count + 1)
        let pad = 1.0 / Float(max(viewSize.width, 1)) * 2.0
        for t in tiles {
            let r = t.rect
            let x0 = Float(r.x) * 2 - 1 + pad
            let y1top = 1 - Float(r.y) * 2
            let y0 = y1top - Float(r.h) * 2 + pad
            let w = Float(r.w) * 2 - pad * 2
            let h = Float(r.h) * 2 - pad * 2
            guard w > 0, h > 0 else { continue }
            out.append(RectIn(origin: SIMD2(x0, y0), size: SIMD2(w, h),
                              color: SIMD4(Float(t.color.r), Float(t.color.g), Float(t.color.b), 1),
                              flags: SIMD4(0, 0, 0, 0)))
        }
        if let hv = hovered {
            let r = hv.rect
            let x0 = Float(r.x) * 2 - 1
            let y1top = 1 - Float(r.y) * 2
            let y0 = y1top - Float(r.h) * 2
            // 双层加粗悬停框：外层深色描边(5px) + 内层白色亮边(2.5px)，参考 TradingView hover。
            let bwOuter = 5.0 / Float(max(viewSize.width, 1)) * 2.0
            let bwInner = 2.5 / Float(max(viewSize.width, 1)) * 2.0
            out.append(RectIn(origin: SIMD2(x0, y0), size: SIMD2(Float(r.w) * 2, Float(r.h) * 2),
                              color: SIMD4(0.05, 0.06, 0.08, 0.9), flags: SIMD4(bwOuter, 0, 0, 0)))
            out.append(RectIn(origin: SIMD2(x0, y0), size: SIMD2(Float(r.w) * 2, Float(r.h) * 2),
                              color: SIMD4(1, 1, 1, 1.0), flags: SIMD4(bwInner, 0, 0, 0)))
        }
        return out
    }

    /// 行业聚类块的分隔边框（细线），参考 TradingView grouping=sector 的板块边界。
    /// flags.x=边框宽度，color=半透明浅灰。
    public func groupBorderInstances(for groups: [HeatmapGroup], viewSize: CGSize) -> [RectIn] {
        var out: [RectIn] = []
        let bw = 2.0 / Float(max(viewSize.width, 1)) * 2.0
        for g in groups {
            let r = g.rect
            let x0 = Float(r.x) * 2 - 1
            let y1top = 1 - Float(r.y) * 2
            let y0 = y1top - Float(r.h) * 2
            out.append(RectIn(origin: SIMD2(x0, y0), size: SIMD2(Float(r.w) * 2, Float(r.h) * 2),
                              color: SIMD4(0.85, 0.87, 0.9, 0.85), flags: SIMD4(bw, 0, 0, 0)))
        }
        return out
    }

    /// v2.45：hover 个股时高亮其所属**整个行业板块**——板块内每个色块叠加轻微提亮 +
    /// 白色描边。与单只股票的 hover 双层边框叠加显示，能同时看清「个股 + 所属板块」。
    /// 只生成描边/提亮矩形，不改原始色块颜色，移出 hover 后不传这批实例即可恢复。
    public func sectorHighlightInstances(for tiles: [HeatmapTile],
                                         sector: String,
                                         viewSize: CGSize) -> [RectIn] {
        var out: [RectIn] = []
        out.reserveCapacity(tiles.count * 2)
        let bw = 2.0 / Float(max(viewSize.width, 1)) * 2.0
        for t in tiles where t.stock.sector == sector {
            let r = t.rect
            let x0 = Float(r.x) * 2 - 1
            let y1top = 1 - Float(r.y) * 2
            let y0 = y1top - Float(r.h) * 2
            let origin = SIMD2(x0, y0)
            let size = SIMD2(Float(r.w) * 2, Float(r.h) * 2)
            // 轻微提亮（白色 8% 叠加），保持原涨跌幅颜色可读性
            out.append(RectIn(origin: origin, size: size,
                              color: SIMD4(1, 1, 1, 0.08), flags: SIMD4(0, 0, 0, 0)))
            // 白色描边勾出板块内每个色块
            out.append(RectIn(origin: origin, size: size,
                              color: SIMD4(1, 1, 1, 0.92), flags: SIMD4(bw, 0, 0, 0)))
        }
        return out
    }

    /// 行业聚类名标签：在行业块左上角绘制「行业名 · N只」。
    /// 返回实心标签条矩形（带底色的 RectIn）与文字实例两部分。
    ///
    /// v2.44：字号 13→19（加大两号，与色块代码字号一致）；重构标签条/文字的对齐——
    /// 文字在深色条内**上下居中、靠左对齐**，四边留白由 padX/padY 显式控制。
    /// 修复旧实现 `ny` 用 (barHpx - fs)/2 的几何 bug：glyph quad 的 origin 是**左下角**，
    /// 该公式把文字「顶部」当成了 quad 底边，使文字整体上移 fs、顶边被裁切。
    /// 正确：quad 底边应落在 oy + (barHpx + fs)/2（屏幕坐标 y 向下），文字中心与条中心重合。
    public func groupLabelInstances(for groups: [HeatmapGroup], viewSize: CGSize,
                                    labelFontSize: Float = 19)
        -> (bars: [RectIn], glyphs: [GlyphIn]) {
        var bars: [RectIn] = []
        var glyphs: [GlyphIn] = []
        let fs = labelFontSize
        let padX: Float = 6          // 条内左右留白（文字距条左右边缘）
        let padY: Float = 5          // 条内上下留白（条高 = fs + 2*padY）
        let barHpx: Float = fs + padY * 2
        // 标签条相对行业块的留白：下移让贴顶块不裁切，右缩避免压住行业分隔线。
        let insetY: Float = 5
        let insetX: Float = 3
        let adv = fs * 0.62
        for g in groups {
            let r = g.rect
            let wPix = Float(r.w) * Float(viewSize.width)
            let hPix = Float(r.h) * Float(viewSize.height)
            guard wPix >= 64, hPix >= barHpx + insetY + 6 else { continue }  // 太小不画标签
            let text = "\(g.sector) · \(g.count)"
            let chars = Array(text)
            let textW = Float(chars.count) * adv
            let ox = Float(r.x) * Float(viewSize.width) + insetX
            let oy = Float(r.y) * Float(viewSize.height) + insetY
            // 条宽由文字决定（TradingView 悬浮标签风格），只受画布右边界约束：
            // 旧实现 min(块宽, 文字宽) 会让窄块的文字溢出深色条、与底层涨跌幅数字重叠。
            // 现在深色条始终完整包住文字，靠高不透明度盖住底层数字，保证可读性。
            let barW = min(textW + padX * 2, Float(viewSize.width) - ox - 4)

            // 标签条（深色近实心底，遮住底层色块文字）
            let bx0 = ox / Float(viewSize.width) * 2 - 1
            let by1 = 1 - oy / Float(viewSize.height) * 2
            let by0 = by1 - barHpx / Float(viewSize.height) * 2
            bars.append(RectIn(origin: SIMD2(bx0, by0),
                               size: SIMD2(barW / Float(viewSize.width) * 2,
                                           barHpx / Float(viewSize.height) * 2),
                               color: SIMD4(0.055, 0.065, 0.08, 0.95), flags: SIMD4(0, 0, 0, 0)))

            // 标签文字：靠左（ox + padX），垂直居中于条内。
            // quad origin=NDC 左下，底边屏幕 y = oy + (barHpx + fs)/2，
            // 顶边则为 oy + (barHpx - fs)/2 —— 与条中心 oy + barHpx/2 完全对齐。
            let glyphBottomY = oy + (barHpx + fs) / 2
            for (ci, ch) in chars.enumerated() {
                guard let uv = glyphUV[ch] else { continue }
                let px = ox + padX + Float(ci) * adv
                let nx = px / Float(viewSize.width) * 2 - 1
                let ny = 1 - glyphBottomY / Float(viewSize.height) * 2
                let gw = fs / Float(viewSize.width) * 2
                let gh = fs / Float(viewSize.height) * 2
                glyphs.append(GlyphIn(origin: SIMD2(nx, ny), size: SIMD2(gw, gh),
                                      uv: uv, color: SIMD4(1, 1, 1, 0.95)))
            }
        }
        return (bars, glyphs)
    }

    /// 把 tile 标签转成文字实例（公司名 + 代码 + 涨跌幅，字号 v2.36 调大两号）。
    /// 按色块尺寸自适应行数：
    ///  - 大块(h>=3行)：公司名 / 代码 / 涨跌幅 三行
    ///  - 中块(h>=2行)：代码 / 涨跌幅 两行
    ///  - 小块(h>=1行)：仅涨跌幅
    public func glyphInstances(for tiles: [HeatmapTile], viewSize: CGSize) -> [GlyphIn] {
        var out: [GlyphIn] = []
        let big = labelFontSize          // 代码/涨跌幅（大）
        let small = nameFontSize         // 公司名（略小）
        let stepBig = big * 1.06
        let stepSmall = small * 1.10

        // 绘制单行：chars 为字符数组，fontPx 为该行字号，返回是否成功
        func emit(_ chars: [Character], x startX: Float, y yTop: Float,
                  fontPx: Float, color: SIMD4<Float>, into out: inout [GlyphIn]) {
            let advance = fontPx * 0.62     // 等宽步进（中文略宽，此处统一近似）
            for (ci, ch) in chars.enumerated() {
                guard let uv = glyphUV[ch] else { continue }
                let px = startX + Float(ci) * advance
                let nx = px / Float(viewSize.width) * 2 - 1
                let ny = 1 - (yTop + fontPx) / Float(viewSize.height) * 2
                let gw = fontPx / Float(viewSize.width) * 2
                let gh = fontPx / Float(viewSize.height) * 2
                out.append(GlyphIn(origin: SIMD2(nx, ny), size: SIMD2(gw, gh),
                                   uv: uv, color: color))
            }
        }

        let textColor = SIMD4<Float>(1, 1, 1, 0.95)
        let nameColor = SIMD4<Float>(1, 1, 1, 0.80)

        for t in tiles {
            let r = t.rect
            let wPix = Float(r.w) * Float(viewSize.width)
            let hPix = Float(r.h) * Float(viewSize.height)
            let originX = Float(r.x) * Float(viewSize.width)
            let originY = Float(r.y) * Float(viewSize.height)

            let pct = String(format: "%+.1f%%", t.stock.changePct)
            let code = t.stock.code
            let name = t.stock.name

            // 每行可容纳字符数（按字号）
            let charsBig = max(1, Int(wPix / (big * 0.62)))
            let charsSmall = max(1, Int(wPix / (small * 0.62)))

            let needThree = hPix >= stepBig * 2 + stepSmall + 8
            let needTwo = hPix >= stepBig * 2 + 6
            let canOne = hPix >= big + 4 && wPix >= 34

            if needThree && charsBig >= 4 {
                // 三行：公司名 / 代码 / 涨跌幅
                let nameLine = Array(name.prefix(charsSmall))
                let nameW = Float(nameLine.count) * small * 0.62
                let codeLine = Array(code.prefix(charsBig))
                let codeW = Float(codeLine.count) * big * 0.62
                let pctLine = Array(pct.prefix(charsBig))
                let pctW = Float(pctLine.count) * big * 0.62
                let totalH = stepSmall + stepBig * 2
                var y = originY + max(2, (hPix - totalH) / 2)
                emit(nameLine, x: originX + (wPix - nameW) / 2, y: y,
                     fontPx: small, color: nameColor, into: &out); y += stepSmall
                emit(codeLine, x: originX + (wPix - codeW) / 2, y: y,
                     fontPx: big, color: textColor, into: &out); y += stepBig
                emit(pctLine, x: originX + (wPix - pctW) / 2, y: y,
                     fontPx: big, color: textColor, into: &out)
            } else if needTwo && charsBig >= 3 {
                // 两行：代码 / 涨跌幅（公司名在 tooltip）
                let codeLine = Array(code.prefix(charsBig))
                let codeW = Float(codeLine.count) * big * 0.62
                let pctLine = Array(pct.prefix(charsBig))
                let pctW = Float(pctLine.count) * big * 0.62
                let totalH = stepBig * 2
                var y = originY + max(2, (hPix - totalH) / 2)
                emit(codeLine, x: originX + (wPix - codeW) / 2, y: y,
                     fontPx: big, color: textColor, into: &out); y += stepBig
                emit(pctLine, x: originX + (wPix - pctW) / 2, y: y,
                     fontPx: big, color: textColor, into: &out)
            } else if canOne {
                // 一行：仅涨跌幅
                let pctLine = Array(pct.prefix(charsBig))
                let pctW = Float(pctLine.count) * big * 0.62
                emit(pctLine, x: originX + (wPix - pctW) / 2,
                     y: originY + max(1, (hPix - big) / 2),
                     fontPx: big, color: textColor, into: &out)
            }
        }
        return out
    }

    // MARK: - 绘制

    private func encode(_ enc: MTLRenderCommandEncoder, rects: [RectIn], glyphs: [GlyphIn]) {
        if !rects.isEmpty, let buf = device.makeBuffer(bytes: rects,
                length: rects.count * MemoryLayout<RectIn>.stride, options: .storageModeShared) {
            enc.setRenderPipelineState(rectPipeline)
            enc.setVertexBuffer(buf, offset: 0, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6,
                               instanceCount: rects.count)
        }
        if !glyphs.isEmpty, let buf = device.makeBuffer(bytes: glyphs,
                length: glyphs.count * MemoryLayout<GlyphIn>.stride, options: .storageModeShared) {
            enc.setRenderPipelineState(glyphPipeline)
            enc.setVertexBuffer(buf, offset: 0, index: 0)
            enc.setFragmentTexture(glyphTexture, index: 0)
            enc.setFragmentSamplerState(sampler, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6,
                               instanceCount: glyphs.count)
        }
    }

    public func draw(rects: [RectIn], glyphs: [GlyphIn], into view: MTKView) {
        guard let drawable = view.currentDrawable,
              let pass = view.currentRenderPassDescriptor,
              let cmd = queue.makeCommandBuffer() else { return }
        pass.colorAttachments[0].clearColor = MTLClearColor(red: Double(bgColor.x),
            green: Double(bgColor.y), blue: Double(bgColor.z), alpha: 1)
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { return }
        encode(enc, rects: rects, glyphs: glyphs)
        enc.endEncoding()
        cmd.present(drawable)
        cmd.commit()
    }

    /// 诊断：导出字形图集纹理本身（灰度），确认字形在纹理里的朝向。
    public func exportAtlasPNG(to url: URL) throws {
        let w = atlasCols * Int(atlasCell), h = atlasRows * Int(atlasCell)
        let bpr = w
        var pixels = [UInt8](repeating: 0, count: bpr * h)
        glyphTexture.getBytes(&pixels, bytesPerRow: bpr,
                              from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        for i in 0..<(w * h) {
            rgba[i * 4] = pixels[i]; rgba[i * 4 + 1] = pixels[i]
            rgba[i * 4 + 2] = pixels[i]; rgba[i * 4 + 3] = 255
        }
        guard let cg = CGContext(data: &rgba, width: w, height: h, bitsPerComponent: 8,
                                 bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
        else { throw RendererError.texture }
        let rep = NSBitmapImageRep(cgImage: cg)
        guard let png = rep.representation(using: .png, properties: [:]) else { throw RendererError.texture }
        try png.write(to: url)
    }

    /// 离屏渲染导出 PNG（验证管线 / 生成预览图用，与屏幕渲染共用 shader）。
    @discardableResult
    public func exportPNG(tiles: [HeatmapTile], hovered: HeatmapTile? = nil,
                          groups: [HeatmapGroup] = [], showGroups: Bool = true,
                          hoveredSector: String? = nil,
                          width: Int, height: Int, to url: URL) throws -> Int {
        let sz = CGSize(width: width, height: height)
        prepareGlyphs(for: tiles)
        var rects = rectInstances(for: tiles, hovered: hovered, viewSize: sz)
        var glyphs = glyphInstances(for: tiles, viewSize: sz)
        if showGroups && !groups.isEmpty {
            // v2.45：行业分隔线常驻；行业标签只在 hover 某行业时浮动显示，与窗口 draw 一致。
            rects.append(contentsOf: groupBorderInstances(for: groups, viewSize: sz))
            if let sec = hoveredSector, let g = groups.first(where: { $0.sector == sec }) {
                rects.append(contentsOf: sectorHighlightInstances(for: tiles,
                                                                   sector: sec, viewSize: sz))
                let labels = groupLabelInstances(for: [g], viewSize: sz)
                rects.append(contentsOf: labels.bars)
                glyphs.append(contentsOf: labels.glyphs)
            }
        }

        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: width, height: height, mipmapped: false)
        td.usage = [.renderTarget, .shaderRead]
        td.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: td) else { throw RendererError.texture }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = tex
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: Double(bgColor.x),
            green: Double(bgColor.y), blue: Double(bgColor.z), alpha: 1)
        guard let cmd = queue.makeCommandBuffer(),
              let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { throw RendererError.texture }
        encode(enc, rects: rects, glyphs: glyphs)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()

        // BGRA → RGBA
        let bpr = width * 4
        var pixels = [UInt8](repeating: 0, count: bpr * height)
        pixels.withUnsafeMutableBytes { raw in
            tex.getBytes(raw.baseAddress!, bytesPerRow: bpr,
                         from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        var i = 0
        while i < pixels.count {
            let b = pixels[i]; pixels[i] = pixels[i + 2]; pixels[i + 2] = b; i += 4
        }
        guard let cg = CGContext(data: &pixels, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: bpr, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
        else { throw RendererError.texture }
        let rep = NSBitmapImageRep(cgImage: cg)
        rep.size = NSSize(width: width, height: height)
        guard let png = rep.representation(using: .png, properties: [:]) else { throw RendererError.texture }
        try png.write(to: url)
        return rects.count
    }
}
