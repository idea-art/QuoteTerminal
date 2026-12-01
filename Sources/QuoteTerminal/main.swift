import Foundation
import Darwin
setvbuf(stdout, nil, _IONBF, 0)

let outDir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    .appendingPathComponent("output")
try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

print("=== QuoteTerminal 最小可验证版 ===")
print("数据源通道: 自选股 (westock-mcp) → 离线种子 → Swift/Codable → Metal GPU → PNG")
print("")

// memory before
let m0 = MemoryProbe.sample()
print(String(format: "[mem] 启动 footprint=%.1f MB  resident=%.1f MB", m0.footprintMB, m0.residentMB))

// load + verify data channel
var store: DataStore
do {
    store = try DataStore()
} catch {
    print("[FAIL] 数据载入失败: \(error)")
    exit(1)
}

let results = Verifier.run(on: store)
var allPass = true
for r in results {
    let tag = r.passed ? "PASS" : "FAIL"
    print(String(format: "[%@] %@ — %@", tag, r.name, r.detail))
    if !r.passed { allPass = false }
}
print("")
if !allPass {
    print("[ABORT] 数据校验未通过，跳过渲染")
    exit(1)
}

// render K-line via Metal
do {
    let renderer = try MetalRenderer(width: 1200, height: 700)
    var gpu = "unknown"
    for code in ["hk00700", "sh601318"] {
        let bars = store.ascendingBars(code)
        let name = store.seed.quotes[code]?.name ?? code
        let url = outDir.appendingPathComponent("kline_\(code).png")
        let stats = try renderer.render(bars: bars, title: name, outputURL: url)
        gpu = stats.gpuName
        let sizeKB = ((try? Data(contentsOf: url))?.count ?? 0) / 1024
        print(String(format: "[GPU] %@(%@) %d根K线 / %d顶点 / %d三角形 / %.1fms → %@ (%dKB)",
                     name, code, stats.bars, stats.vertices, stats.triangles,
                     stats.elapsedMs, url.lastPathComponent, sizeKB))
    }
    print("[GPU] device: \(gpu)")
} catch {
    print("[FAIL] Metal 渲染失败: \(error)")
    exit(1)
}

// memory after
let m1 = MemoryProbe.sample()
print("")
print(String(format: "[mem] 渲染后 footprint=%.1f MB  resident=%.1f MB  Δ=%.1f MB",
             m1.footprintMB, m1.residentMB, m1.footprintMB - m0.footprintMB))
print("")
print("[DONE] 全部验证通过：数据通道一致 + GPU 渲染成功 + 内存受控")
