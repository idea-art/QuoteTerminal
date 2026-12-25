import Foundation
import Core
import MetalKit

let projectRoot = ProjectPaths.root() ?? ProjectPaths.fallbackRoot()
let bridgeURL = projectRoot.appendingPathComponent("bridge/bridge.json")
let outDir = projectRoot.appendingPathComponent("output")

print("=== Core smoke: 实时桥接 → 几何 → GPU ===")
let m0 = MemoryProbe.sample()

// 1. load bridge JSON directly (full decoder: offline verification needs all K-lines)
// v2.56：生产路径的 `Bridge` 默认跳过 K 线解析（K 线改走 SQLite 按需读取）；
// 离线校验必须比对 K 线内容，故用 `BridgeWithKlines` 做全量解码。
let data = try Data(contentsOf: bridgeURL)
let bridge = try JSONDecoder().decode(BridgeWithKlines.self, from: data).bridge
print("[OK] bridge: \(bridge.source) @ \(bridge.captured_at)")
print("[OK] \(bridge.quotes.count) 快照 / \(bridge.minutes.count) 分时 / \(bridge.watchlist.count) 自选")

// 新闻解析校验：news 字段可解码，腾讯控股应有 10 条带超链接的合法新闻
let tencentNews = bridge.news["hk00700"] ?? []
let newsOK = !tencentNews.isEmpty && tencentNews.count <= 10
    && tencentNews.allSatisfy { !$0.title.isEmpty && $0.url.hasPrefix("http") }
print("[\(newsOK ? "PASS" : "FAIL")] 个股新闻解析 — 标的\(bridge.news.count) / 腾讯\(tencentNews.count)条 / 首=\(tencentNews.first?.title.prefix(20) ?? "-")")
if !newsOK { exit(6) }

// ---- v3.19 稳定性前置断言（放在中段已知 SIGSEGV 之前，确保可执行）----
// 1) 解码闸门：放行 / busy 记 pending / 成功补跑 / 已解码去重
do {
    var gate = DecodeGate()
    let p1 = gate.begin("fp-A")
    let dup = gate.begin("fp-A")          // in-flight 中同版本 → busy
    let busy = gate.begin("fp-B")         // in-flight 中新版本 → busy 且记 pending=fp-B
    let retry = gate.end("fp-A", success: true)   // fp-B 在飞期间到达 → 返回补跑延迟
    let afterDup = gate.begin("fp-A")     // fp-A 已成功解码 → duplicate
    let gateOK = p1 == .proceed && dup == .busy && busy == .busy
        && retry != nil && afterDup == .duplicate
    print("[\(gateOK ? "PASS" : "FAIL")] v3.19 解码闸门 — 放行/busy记pending/成功补跑/已解码去重")
    if !gateOK { exit(60) }

    // 2) 失败不记指纹 → 同版本可重试；退避递增
    var gf = DecodeGate()
    _ = gf.begin("bad-fp")
    let noRetry = gf.end("bad-fp", success: false)   // 无 pending → 本次不补跑
    let canRetry = gf.begin("bad-fp")                // 坏版本未记为已解码 → 放行
    let d1 = gf.retryDelay
    _ = gf.end("bad-fp", success: false)
    let d2 = gf.retryDelay
    let failOK = noRetry == nil && canRetry == .proceed && d2 > d1
    print("[\(failOK ? "PASS" : "FAIL")] v3.19 解码失败自愈 — 可重试/退避 \(d1)s→\(d2)s")
    if !failOK { exit(61) }

    // 3) 指纹抗碰撞：同 size 同 mtime、不同 inode → 指纹必须不同
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("qtfp-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    let f1 = tmp.appendingPathComponent("a.json"), f2 = tmp.appendingPathComponent("b.json")
    try? Data("{\"x\":1}".utf8).write(to: f1)
    try? Data("{\"x\":2}".utf8).write(to: f2)   // 同字节数，内容不同
    let sameTime = Date(timeIntervalSince1970: 1_700_000_000)
    try? FileManager.default.setAttributes([.modificationDate: sameTime], ofItemAtPath: f1.path)
    try? FileManager.default.setAttributes([.modificationDate: sameTime], ofItemAtPath: f2.path)
    let fp1 = BridgeStore.fingerprint(of: f1), fp2 = BridgeStore.fingerprint(of: f2)
    let fpOK = fp1 != nil && fp2 != nil && fp1 != fp2
    print("[\(fpOK ? "PASS" : "FAIL")] v3.19 指纹抗碰撞 — 同大小同mtime不同inode → 指纹不同")
    if !fpOK { exit(62) }
    try? FileManager.default.removeItem(at: tmp)
}

// 2. bridge integrity checks
for r in Verifier.runBridge(bridge) {
    print("[\(r.passed ? "PASS" : "FAIL")] \(r.name) — \(r.detail)")
    if !r.passed { exit(1) }
}

// 2.5 周期聚合单元测试（周/月/季/年 OHLC 规则）
let daily = bridge.klines["hk00700"] ?? []
print("[周期聚合] 日K \(daily.count) 根")
var aggOK = true
for p in BarPeriod.allCases where p != .day {
    let bars = BarAggregator.aggregate(daily, period: p)
    let sortedOK = bars == bars.sorted { $0.date < $1.date }
    let ohlcOK = bars.allSatisfy { $0.high >= max($0.open, $0.close) && $0.low <= min($0.open, $0.close) && $0.volume > 0 }
    let ok = sortedOK && ohlcOK && !bars.isEmpty
    aggOK = aggOK && ok
    let label = bars.first?.date ?? "-"
    print("[\(ok ? "PASS" : "FAIL")] \(p.rawValue) → \(bars.count) 根, 首=\(label), 末=\(bars.last?.date ?? "-")")
}
if !aggOK { exit(2) }

// 2.6 均线计算校验：独立算法交叉验证 6 条 MA，且配色数量与周期一一对应。
let maCloses = daily.map(\.close)
var maOK = ChartGeometry.maPeriods.count == 6
let paletteForMA = ChartPalette.dark
maOK = maOK && paletteForMA.maColors.count == ChartGeometry.maPeriods.count
for p in ChartGeometry.maPeriods {
    let series = MA.average(maCloses, period: p)
    guard let v = series.last.flatMap({ $0 }), maCloses.count >= p else {
        maOK = false
        print("[FAIL] MA\(p) — 数据不足或末尾无值")
        continue
    }
    // 独立算法：末尾 p 根收盘的算术平均
    let expected = maCloses.suffix(p).reduce(0, +) / Double(p)
    let ok = abs(v - expected) < 1e-6
    maOK = maOK && ok
    print("[\(ok ? "PASS" : "FAIL")] MA\(p) — 值 \(String(format: "%.2f", v)) / 独立校验 \(String(format: "%.2f", expected))")
}
// 图例数值与直接计算一致（取最新一根）
let legendVals = ChartGeometry.maValues(daily, at: daily.count - 1)
maOK = maOK && legendVals.count == 6
    && zip(legendVals, ChartGeometry.maPeriods).allSatisfy { pair, p in
        pair.period == p && pair.value != nil
    }
print("[\(maOK ? "PASS" : "FAIL")] 均线图例 — 6 周期数值齐备、配色数量匹配")
if !maOK { exit(7) }

// 3. geometry + offscreen render for both modes
let canvas = try MetalCanvas()
var f = DateFormatter(); f.dateFormat = "HH:mm:ss"

for code in ["hk00700", "sh601318", "hk01810"] {
    // K-line
    let kverts = ChartGeometry.candles(bridge.klines[code] ?? [], viewport: ChartViewport())
    let kurl = outDir.appendingPathComponent("live_kline_\(code).png")
    let ktri = try canvas.exportPNG(kverts, width: 1200, height: 620, to: kurl)

    // intraday
    let pts = bridge.minutes[code] ?? []
    let prev = bridge.quotes[code]?.prev_close ?? 0
    let mverts = ChartGeometry.minutes(pts, prevClose: prev, viewport: ChartViewport())
    let murl = outDir.appendingPathComponent("live_minute_\(code).png")
    let mtri = try canvas.exportPNG(mverts, width: 1200, height: 620, to: murl)

    let q = bridge.quotes[code]
    print(String(format: "[GPU] %@ %@ %.2f (%+.2f%%) | K线 %d三角 | 分时 %d点/%d三角",
                 code, q?.name ?? "", q?.price ?? 0, q?.change_percent ?? 0,
                 ktri, pts.count, mtri))
}

// 3b. 三分区几何断言：折叠布局边界合法、成交额柱/持仓折线顶点非空且不越界。
do {
    let bars = bridge.klines["hk00700"] ?? []
    let vp = ChartViewport()
    let combos = [(true, true), (true, false), (false, true), (false, false)]
    var layoutOK = true
    for (sv, sh) in combos {
        let L = PanelLayout.compute(showVolume: sv, showHolding: sh)
        if L.klineTop <= L.klineBottom { layoutOK = false }
        if sv, let t = L.volumeTop, let b = L.volumeBottom, t <= b { layoutOK = false }
        if sh, let t = L.holdingTop, let b = L.holdingBottom, t <= b { layoutOK = false }
        // 各区互不重叠（上一区 bottom > 下一区 top）
        if sv, sh, let vt = L.volumeTop, let vb = L.volumeBottom, let ht = L.holdingTop {
            if L.klineBottom <= vt || vb <= ht { layoutOK = false }
        }
        // 折叠的关键：内容区消失但标题栏（再次展开按钮）常驻。
        if sv { if L.volumeTop == nil || L.volumeHeaderTop == nil { layoutOK = false } }
        else { if L.volumeTop != nil || L.volumeHeaderTop == nil { layoutOK = false } }
        if sh { if L.holdingTop == nil || L.holdingHeaderTop == nil { layoutOK = false } }
        else { if L.holdingTop != nil || L.holdingHeaderTop == nil { layoutOK = false } }
        // 折叠停靠条：顶边必须落在绘图区内，且 K线底不得侵入任何折叠条（蜡烛不穿过停靠条）。
        let headers = [L.volumeHeaderTop, L.holdingHeaderTop].compactMap { $0 }
        let dockFloor = -0.985 + PanelLayout.collapsedH - 0.001
        for hHead in headers {
            // 折叠停靠条贴底：标题顶边最低 dockBottom+collapsedH（≈-0.89）。
            if hHead < dockFloor || hHead > ChartGeometry.plotTop + 0.001 { layoutOK = false }
            if !sv && L.volumeHeaderTop == hHead && L.klineBottom < hHead - 0.001 { layoutOK = false }
            if !sh && L.holdingHeaderTop == hHead && L.klineBottom < hHead - 0.001 { layoutOK = false }
        }
        // X 轴日期标签锚点：内容底边不高于 K线底；折叠停靠条必须位于内容底边之下。
        if L.contentBottom > L.klineBottom + 0.001 { layoutOK = false }
        if !sv, let vh = L.volumeHeaderTop, vh > L.contentBottom + 0.001 { layoutOK = false }
        if !sh, let hh = L.holdingHeaderTop, hh > L.contentBottom + 0.001 { layoutOK = false }
        // 两条折叠条相互紧贴：顶边间距 = collapsedH（无额外 gap）。
        if !sv && !sh, let vh = L.volumeHeaderTop, let hh = L.holdingHeaderTop {
            if abs((vh - hh) - PanelLayout.collapsedH) > 0.002 { layoutOK = false }
        }
        // 日期专用带：内容底边 - 最高折叠条顶边 = dateBand（标签落在绘图区之外）。
        if !sv, let vh = L.volumeHeaderTop,
           abs((L.contentBottom - vh) - PanelLayout.dateBand) > 0.002 { layoutOK = false }
    }
    print("[\(layoutOK ? "PASS" : "FAIL")] 三分区布局 — 4 种折叠组合边界合法/不重叠/标题栏常驻")
    if !layoutOK { exit(70) }

    // 3c. 四区布局（v2.55+）全折叠组合。
    // 历史缺陷：indicatorWeights 对 [.volume,.holding]（指标折叠、成交额与持仓展开）
    // 只返回 [100]，removeFirst 后 heights 为空却被按 slots 索引访问 → 点击「折叠 MACD」越界崩溃。
    // 本组同时验证折叠条从画布底部向上紧贴堆叠（持仓 → 成交额 → 指标），即下沉贴住新闻区。
    do {
        var ok = true
        var cases = 0
        for iOn in [false, true] {
            for sv in [false, true] {
                for sh in [false, true] {
                    for hAvail in [false, true] {
                        let L = PanelLayout.compute(showVolume: sv, showHolding: sh,
                                                    holdingAvailable: hAvail,
                                                    indicatorAvailable: true,
                                                    indicatorExpanded: iOn)
                        cases += 1
                        if L.klineTop <= L.klineBottom { ok = false }
                        if iOn {
                            if let it = L.indicatorTop, let ib = L.indicatorBottom,
                               it > ib, L.indicatorHeaderTop != nil { /* OK */ }
                            else { ok = false }
                        } else if L.indicatorTop != nil || L.indicatorBottom != nil
                                    || L.indicatorHeaderTop == nil { ok = false }
                        if sv, let vt = L.volumeTop, let vb = L.volumeBottom, vt > vb { /* OK */ }
                        else if !sv, L.volumeTop != nil { ok = false }
                        let hOn = sh && hAvail
                        if hOn, let ht = L.holdingTop, let hb = L.holdingBottom, ht > hb { /* OK */ }
                        else if !hOn, L.holdingTop != nil { ok = false }
                        if L.contentBottom > L.klineBottom + 0.001 { ok = false }

                        // 折叠停靠条：自底向上 持仓 → 成交额 → 指标，彼此紧贴且贴住画布底边。
                        var docks: [Float] = []
                        if !hOn && hAvail, let hh = L.holdingHeaderTop { docks.append(hh) }
                        if !sv, let vh = L.volumeHeaderTop { docks.append(vh) }
                        if !iOn, let ih = L.indicatorHeaderTop { docks.append(ih) }
                        for (idx, d) in docks.enumerated() {
                            let expected = -0.985 + PanelLayout.collapsedH * Float(idx + 1)
                            if abs(d - expected) > 0.002 { ok = false }
                        }
                    }
                }
            }
        }
        print("[\(ok ? "PASS" : "FAIL")] 四区布局 — \(cases) 种折叠组合边界合法/折叠条紧贴新闻区/无越界")
        if !ok { exit(71) }
    }

    // 非港股通个股：持仓区与持仓标题栏均不存在，但成交额标题栏不受影响。
    let noHK = PanelLayout.compute(showVolume: true, showHolding: true, holdingAvailable: false)
    let noHKOK = noHK.holdingTop == nil && noHK.holdingHeaderTop == nil
        && noHK.volumeTop != nil && noHK.volumeHeaderTop != nil
    print("[\(noHKOK ? "PASS" : "FAIL")] 非港股通 — 持仓区+标题栏均隐藏，成交额区正常")
    if !noHKOK { exit(72) }

    let L = PanelLayout.compute(showVolume: true, showHolding: true)
    let kv = ChartGeometry.candles(bars, viewport: vp, palette: .dark,
                                   top: L.klineTop, bottom: L.klineBottom)
    let vv = PanelGeometry.volumeBars(bars, viewport: vp, palette: .dark, layout: L)
    let dates = ChartGeometry.visibleSliceDates(bars, viewport: vp)
    let hv = PanelGeometry.holdingLine(bridge.holdings["hk00700"] ?? [],
                                       visibleDates: dates, viewport: vp,
                                       palette: .dark, layout: L)
    // 顶点数：K线区/成交额区非空；持仓区有数据也应非空
    let geoOK = !kv.isEmpty && !vv.isEmpty && !hv.isEmpty
    // 所有顶点 y 落在 [-1, 1]（NDC 不越界）
    let allInNDC = (kv + vv + hv).allSatisfy { $0.y >= -1.001 && $0.y <= 1.001 }
    print("[\(geoOK && allInNDC ? "PASS" : "FAIL")] 三分区顶点 — K\(kv.count/6)/额\(vv.count/6)/持\(hv.count/6)三角, NDC内=\(allInNDC)")
    if !(geoOK && allInNDC) { exit(71) }

    // 顶部留白：成交额柱/持仓折线的最高点必须低于各自分区上沿（标题栏下沿之下），不被标题栏遮挡。
    let vTopLimit = (L.volumeTop ?? 0) - PanelGeometry.volumeHeadroom * ((L.volumeTop ?? 0) - (L.volumeBottom ?? 0))
    let hTopLimit = (L.holdingTop ?? 0) - PanelGeometry.holdingHeadroom * ((L.holdingTop ?? 0) - (L.holdingBottom ?? 0))
    let vMaxY = vv.map(\.y).max() ?? -1
    let hMaxY = hv.map(\.y).max() ?? -1
    let headroomOK = vMaxY <= vTopLimit + 0.002 && hMaxY <= hTopLimit + 0.002
    print("[\(headroomOK ? "PASS" : "FAIL")] 副图顶部留白 — 额柱max\(String(format:"%.3f",vMaxY))≤\(String(format:"%.3f",vTopLimit)), 持线max\(String(format:"%.3f",hMaxY))≤\(String(format:"%.3f",hTopLimit))")
    if !headroomOK { exit(73) }

    // 持仓区竖直高亮线必须随十字光标槽位移动，不能固定在可见末端。
    func holdingCursorX(_ vpx: ChartViewport) -> Float? {
        let pts = PanelGeometry.holdingLine(bridge.holdings["hk00700"] ?? [],
                                            visibleDates: dates, viewport: vpx,
                                            palette: .dark, layout: L)
        let c = ChartPalette.dark.cursor
        let line = pts.filter { abs($0.r - c.0) < 0.01 && abs($0.g - c.1) < 0.01 && abs($0.b - c.2) < 0.01 }
        return line.map(\.x).max()
    }
    var vpLeft = ChartViewport(); vpLeft.cursor = 0
    var vpMid = ChartViewport(); vpMid.cursor = max((dates.count - 1) / 2, 1)
    let hxLeft = holdingCursorX(vpLeft), hxMid = holdingCursorX(vpMid)
    let cursorLinked = hxLeft != nil && hxMid != nil && abs(hxLeft! - hxMid!) > 0.05
    print("[\(cursorLinked ? "PASS" : "FAIL")] 持仓竖线联动 — 左\(String(format:"%.3f",hxLeft ?? -9)) → 中\(String(format:"%.3f",hxMid ?? -9))")
    if !cursorLinked { exit(74) }

    // v2.54：K线键盘导航纯逻辑（键位映射 / 光标移动钳制 / 缩放钳制 / 垂直偏移边界）
    let keyMapOK = ChartKeyMap.action(forKeyCode: 123) == .moveCursor(-1)
        && ChartKeyMap.action(forKeyCode: 124) == .moveCursor(1)
        && ChartKeyMap.action(forKeyCode: 126) == .moveVertical(1)
        && ChartKeyMap.action(forKeyCode: 125) == .moveVertical(-1)
        && ChartKeyMap.action(forKeyCode: 6) == .zoomIn     // Z 放大
        && ChartKeyMap.action(forKeyCode: 7) == .zoomOut    // X 缩小
        && ChartKeyMap.action(forKeyCode: 29) == .reset
        && ChartKeyMap.action(forKeyCode: 82) == .reset
        && ChartKeyMap.action(forKeyCode: 99) == nil        // 无关键
    print("[\(keyMapOK ? "PASS" : "FAIL")] 键盘键位映射 — ←→↑↓/Z X/0 全命中，无关键忽略")
    if !keyMapOK { exit(75) }

    let n = dates.count
    let vpNav = ChartViewport()
    let cnt = vpNav.window(n).count
    var vpEdge = ChartViewport(); vpEdge.cursor = 0
    let cLeft = vpEdge.moveCursor(-1, barCount: n)   // 左边界钳制
    vpEdge.cursor = cnt - 1
    let cRight = vpEdge.moveCursor(1, barCount: n)   // 右边界钳制
    var vpStep = ChartViewport(); vpStep.cursor = 10
    let s1 = vpStep.moveCursor(1, barCount: n)
    let s2 = vpStep.moveCursor(-1, barCount: n)
    let stepOK = s1 == 11 && s2 == 9 && cLeft == 0 && cRight == cnt - 1
    print("[\(stepOK ? "PASS" : "FAIL")] 光标逐根移动+边界钳制 — 基准10: +1→11 -1→9, 左钳0 右钳\(cnt - 1)")
    if !stepOK { exit(76) }

    let vpZoom = ChartViewport()
    let zIn = vpZoom.zoomed(1.15), zOut = vpZoom.zoomed(1 / 1.15)
    var vpClamp = ChartViewport(); vpClamp.zoom = 8
    let zMax = vpClamp.zoomed(2), zMin = vpClamp.zoomed(0.01)
    let zoomOK = zIn > 1 && zOut < 1 && zMax == 8 && zMin == 0.25
    print("[\(zoomOK ? "PASS" : "FAIL")] Z/X 缩放钳制 — 放大\(String(format:"%.2f",zIn)) 缩小\(String(format:"%.2f",zOut)) 边界0.25…8")
    if !zoomOK { exit(77) }

    // 垂直微调：横线 y 必须随 cursorYOffset 改变，且被 clamp 在绘图区内。
    // 横线顶点位于 plotLeft(-0.82) 处且为 cursor 色；竖线在中段 cx，据此区分。
    let kline60 = Array(bridge.klines["hk00700"]?.suffix(60) ?? [])
    func cursorHorizY(_ offset: Float) -> Float? {
        var vpx = ChartViewport(); vpx.cursor = cnt / 2; vpx.cursorYOffset = offset
        let vs = ChartGeometry.candles(kline60, viewport: vpx, palette: .dark)
        let c = ChartPalette.dark.cursor
        var sum: Float = 0, num: Float = 0
        for p in vs {
            let sameColor = abs(p.r - c.0) < 0.02 && abs(p.g - c.1) < 0.02 && abs(p.b - c.2) < 0.02
            if sameColor && p.x < -0.80 { sum += p.y; num += 1 }
        }
        return num > 0 ? sum / num : nil
    }
    let yA = cursorHorizY(0), yB = cursorHorizY(0.3), yC = cursorHorizY(99)
    let vertOK = yA != nil && yB != nil && yC != nil && yB! > yA! + 0.01 && yC! <= ChartGeometry.plotTop
    print("[\(vertOK ? "PASS" : "FAIL")] ↑↓ 横线微调+钳制 — y \(String(format:"%.3f",yA ?? -9))→\(String(format:"%.3f",yB ?? -9)), 越界钳\(String(format:"%.3f",yC ?? -9))")
    if !vertOK { exit(78) }
}

// 3.5 自选股增删持久化验证（独立 UserDefaults suite + 临时 bridge 副本，避免污染真实数据/刷新进程）
let testSuite = UserDefaults(suiteName: "QuoteTerminal.smoke.\(UUID().uuidString)")!
let testBridgeURL = outDir.appendingPathComponent("_watchlist_test_bridge.json")
try? Data(contentsOf: projectRoot.appendingPathComponent("bridge/bridge.json")).write(to: testBridgeURL)
let testSignalURL = outDir.appendingPathComponent("_refresh_signal.json")
try? FileManager.default.removeItem(at: testSignalURL)
let store = BridgeStore(fileURL: testBridgeURL, defaults: testSuite)
let baseCount = store.watchlist.count
store.addWatch(code: "usTSLA", name: "特斯拉", market: nil)
let afterAdd = store.watchlist.count
let hasAdded = store.watchlist.contains { $0.code == "ustsla" }
// 即时刷新信号：addWatch 应写 _refresh_signal.json，且 reason=codes 含新 code
var signalOK = false
if let sd = try? Data(contentsOf: testSignalURL),
   let sj = try? JSONSerialization.jsonObject(with: sd) as? [String: Any] {
    let codes = sj["codes"] as? [String] ?? []
    signalOK = (sj["reason"] as? String) == "add" && codes.contains("ustsla")
}
testSuite.synchronize()
// 重新构造同一 suite 的 store，验证持久化
let store2 = BridgeStore(fileURL: testBridgeURL, defaults: testSuite)
let persisted = store2.watchlist.contains { $0.code == "ustsla" }
// 删除一个基线项
let firstCode = store2.watchlist.first!.code
store2.removeWatch(code: firstCode)
let afterRemove = store2.watchlist.count
let watchOK = afterAdd == baseCount + 1 && hasAdded && persisted && afterRemove == baseCount
print("[\(watchOK && signalOK ? "PASS" : "FAIL")] 自选增删持久化+即时信号 — 基线\(baseCount) → 加\(afterAdd) → 持久化\(persisted) → 删\(afterRemove) → 信号\(signalOK)")
try? FileManager.default.removeItem(at: testBridgeURL)
try? FileManager.default.removeItem(at: testSignalURL)
if !watchOK || !signalOK { exit(3) }

// 3.5b v3.39：CLI 隐藏组代码显式加入自选后必须从隐藏集撤销并出现在侧栏。
// 典型场景：先 CLI 查过 hk01910（新秀丽）登记进隐藏缓存，再点候选加入自选。
let hiddenSuite = UserDefaults(suiteName: "QuoteTerminal.smoke.\(UUID().uuidString)")!
hiddenSuite.set(["hk01910", "usmu"], forKey: "QuoteTerminal.cliHiddenCodes")
try? Data(contentsOf: projectRoot.appendingPathComponent("bridge/bridge.json")).write(to: testBridgeURL)
let hiddenStore = BridgeStore(fileURL: testBridgeURL, defaults: hiddenSuite)
let hiddenBefore = hiddenStore.watchlist.contains { $0.code == "hk01910" }
hiddenStore.addWatch(code: "hk01910", name: "新秀丽", market: "HK")
let hiddenAfter = hiddenStore.watchlist.contains { $0.code == "hk01910" }
let hiddenCleared = !(hiddenSuite.stringArray(forKey: "QuoteTerminal.cliHiddenCodes") ?? []).contains("hk01910")
let hiddenNameOK = hiddenStore.watchlist.first { $0.code == "hk01910" }?.name == "新秀丽"
let hiddenOK = !hiddenBefore && hiddenAfter && hiddenCleared && hiddenNameOK
print("[\(hiddenOK ? "PASS" : "FAIL")] CLI 隐藏代码加入自选后可见 — 前\(hiddenBefore)/后\(hiddenAfter)/撤销\(hiddenCleared)/名称\(hiddenNameOK)")
if !hiddenOK { exit(4) }

// 5b. v3.40 分时真实时间轴 + 成交量量纲验证
// 旧实现 X 轴按点数均分（盘中 10 点也铺满全天）、均价 ca/cv 未除量纲，
// 导致 A 股均价放大 100 倍撑爆 Y 轴、价格线被压平。这里同时守住三件事。
let aSession = ChartGeometry.MinuteSession.aShare
let hkSession = ChartGeometry.MinuteSession.hk
let map0930 = aSession.fraction("0930"), map1130 = aSession.fraction("1130")
let map1300 = aSession.fraction("1300"), map1500 = aSession.fraction("1500")
let mapHK1200 = hkSession.fraction("1200"), mapHK1600 = hkSession.fraction("1600")
let map0939 = aSession.fraction("0939")
let timeMapOK = abs(map0930 - 0) < 0.001
    && abs(map1130 - 0.5) < 0.001
    && abs(map1300 - 0.5) < 0.001
    && abs(map1500 - 1) < 0.001
    && abs(mapHK1200 - Float(150.0 / 330.0)) < 0.001
    && abs(mapHK1600 - 1) < 0.001
    && map0939 < 0.05   // 盘中 10 点只占全天很小一段，不铺满
let marksOK = ChartGeometry.minuteTimeMarks(
    bridge.minutes["sh601318"] ?? [], session: aSession).count == 5
func minuteAvgSample(_ code: String, _ s: ChartGeometry.MinuteSession) -> (Double, Double)? {
    guard let p = bridge.minutes[code]?.last else { return nil }
    return (ChartGeometry.minuteAverage(p, session: s), p.p)
}
var unitOK = false
var unitDetail = "缺少样本"
if let a = minuteAvgSample("sh601318", aSession), let h = minuteAvgSample("hk00700", hkSession) {
    unitOK = a.0 > a.1 * 0.8 && a.0 < a.1 * 1.2
        && h.0 > h.1 * 0.8 && h.0 < h.1 * 1.2
    unitDetail = String(format: "A均价%.2f/价%.2f 港均价%.2f/价%.2f", a.0, a.1, h.0, h.1)
}
let minuteGeoOK = timeMapOK && marksOK && unitOK
print("[\(minuteGeoOK ? "PASS" : "FAIL")] v3.40 分时时间轴/量纲 — "
    + "时间\(timeMapOK)/刻度\(marksOK)/均价\(unitOK) \(unitDetail)")
if !minuteGeoOK { exit(6) }

// 5c. v3.43 K线三档复权模型（纯函数，前置到 GPU 崩溃段之前）
let modesOK = KlineAdjustMode.allCases.count == 3
    && KlineAdjustMode.qfq.fqt == 1 && KlineAdjustMode.hfq.fqt == 2
    && KlineAdjustMode.raw.fqt == 0
    && KlineAdjustMode(rawValueSafely: "HFQ") == .hfq
    && KlineAdjustMode(rawValueSafely: "bogus") == .qfq
let _tmpModeDir = FileManager.default.temporaryDirectory
    .appendingPathComponent("qt_kline_mode_test_\(UUID().uuidString)", isDirectory: true)
try? FileManager.default.createDirectory(at: _tmpModeDir, withIntermediateDirectories: true)
let _modeFile = _tmpModeDir.appendingPathComponent(".kline_mode")
let modeStoreOK = KlineAdjustStore.read(fileURL: _modeFile) == .qfq
    && KlineAdjustStore.write(.hfq, to: _modeFile)
    && KlineAdjustStore.read(fileURL: _modeFile) == .hfq
try? FileManager.default.removeItem(at: _tmpModeDir)
let klineModeOK = modesOK && modeStoreOK
print("[\(klineModeOK ? "PASS" : "FAIL")] v3.43 三档复权模型 — "
    + "枚举\(modesOK)/文件读写\(modeStoreOK)")
if !klineModeOK { exit(7) }


// 3.6 双通道轻量补丁校验：live.json 可解码 + patch 只换动态字段、保留 klines。
let liveURL = ProjectPaths.livePatchFile()
var livePatchOK = false
var liveDetail = "live.json 缺失"
if let liveData = try? Data(contentsOf: liveURL),
   let patch = try? JSONDecoder().decode(LivePatch.self, from: liveData) {
    // 用真实 bridge 做 patch 演练（值语义，不影响全局 bridge）
    var merged = store2.bridge!
    let klinesBefore = merged.klines
    merged.quotes = patch.quotes
    merged.minutes = patch.minutes
    merged.news = patch.news
    merged.captured_at = patch.captured_at
    // 验证：quotes 来自补丁、klines 原样保留、补丁体积远小于全量
    let quotesFromPatch = merged.quotes.count == patch.quotes.count
    let klinesIntact = merged.klines.count == klinesBefore.count
    let liveSize = (try? FileManager.default.attributesOfItem(atPath: liveURL.path)[.size] as? NSNumber)?.intValue ?? 0
    let fullSize = (try? FileManager.default.attributesOfItem(atPath: projectRoot.appendingPathComponent("bridge/bridge.json").path)[.size] as? NSNumber)?.intValue ?? 1
    livePatchOK = quotesFromPatch && klinesIntact && patch.quotes.count >= 5 && liveSize > 0 && liveSize < fullSize / 5
    liveDetail = "补丁 \(liveSize/1024)KB vs 全量 \(fullSize/1024)KB, quotes \(patch.quotes.count), klines保留 \(klinesIntact)"
}
print("[\(livePatchOK ? "PASS" : "FAIL")] 双通道轻量补丁 — \(liveDetail)")
if !livePatchOK { exit(8) }

// 3.8 股票池模糊搜索验证（代码 / 中文名 / 拼音全拼 / 首字母缩写）
let pool = StockUniverse.pool(bridge: bridge)
func checkSearch(_ q: String, expectCode: String) -> Bool {
    let hits = StockUniverse.search(q, in: pool, limit: 5)
    return hits.contains { $0.code == expectCode } && hits.count <= 5
}
let searches: [(String, String, String)] = [
    ("代码前缀", "00700", "hk00700"),
    ("中文名", "腾讯", "hk00700"),
    ("拼音全拼", "tengxun", "hk00700"),
    ("首字母缩写", "txkg", "hk00700"),
    ("query tx", "tx", "hk00700"),
    ("平安缩写", "zgpa", "sh601318"),
    ("茅台中文", "茅台", "sh600519"),
    // 美股：苹果三类查询（用户反馈场景）
    ("苹果中文", "苹果", "usAAPL"),
    ("苹果缩写pg", "pg", "usAAPL"),
    ("苹果代码aapl", "aapl", "usAAPL"),
    ("苹果全拼", "pingguo", "usAAPL"),
    // 美股：中概 / 半导体（用户长期跟踪）
    ("携程代码", "tcom", "usTCOM"),
    ("美光缩写", "mgkj", "usMU"),
    ("微软中文", "微软", "usMSFT"),
    // 港股/A股：长期跟踪标的
    ("招金缩写", "zjky", "hk01818"),
    ("安克中文", "安克创新", "sz300866"),
    // 新上市标的（用户反馈 ANT/Anthropic 无法匹配）
    ("Anthropic代码", "ANT", "usANT"),
    ("Anthropic名称", "anthropic", "usANT"),
    // LVMH（用户反馈 louis 无法匹配出 LVMH）
    ("LVMH代码", "lvmh", "usLVMUY"),
]
var searchOK = true
for (label, q, code) in searches {
    let ok = checkSearch(q, expectCode: code)
    searchOK = searchOK && ok
    let hits = StockUniverse.search(q, in: pool, limit: 5)
    print("[\(ok ? "PASS" : "FAIL")] 搜索\(label) '\(q)' → \(hits.map(\.code).joined(separator: ","))")
}
if !searchOK { exit(4) }

// 3.9 联网搜索解析专项（离线样本）：smartbox 文本 → 候选；\uXXXX 解码；代码规范化。
// 样本取自腾讯 smartbox 真实返回，覆盖美股新股/hk/a股 + 中文转义。
let hintSample = #"v_hint="us~ant.oq~anthropic~anthropic~GP^hk~02020~\u5b89\u8e0f\u4f53\u80b2~atty~GP^sh~600519~\u8d35\u5dde\u8305\u53f0~gzmt~GP-A""#
let parsed = SymbolSearch.parse(hintSample)
let parseOK = parsed.count == 3
    && parsed[0].code == "usant" && parsed[0].name == "anthropic" && parsed[0].market == "US"
    && parsed[1].code == "hk02020" && parsed[1].name == "安踏体育" && parsed[1].market == "HK"
    && parsed[2].code == "sh600519" && parsed[2].name == "贵州茅台" && parsed[2].market == "A"
print("[\(parseOK ? "PASS" : "FAIL")] smartbox解析 — \(parsed.map { "\($0.code)/\($0.name)/\($0.market)" }.joined(separator: " "))")
if !parseOK { exit(9) }
// 裸代码规范化：ANT→usant，带前缀保持小写，交易所后缀去除
let normOK = SymbolSearch.normalize("ANT") == "usant"
    && SymbolSearch.normalize("ant.oq") == "usant"
    && SymbolSearch.normalize("usANT") == "usant"
    && SymbolSearch.normalize("hk02020") == "hk02020"
    && SymbolSearch.normalize("600519") == "600519"
print("[\(normOK ? "PASS" : "FAIL")] 裸代码规范化 — ANT→\(SymbolSearch.normalize("ANT")) ant.oq→\(SymbolSearch.normalize("ant.oq"))")
if !normOK { exit(10) }

// 3.10 别名匹配专项（用户报 louis 匹配不出 LVMH）：品牌名/中文俗称 → 官方代码。
// smartbox 只按名称开头匹配，louis→Louisiana Pacific、路易威登→N，必须靠别名层。
let aliasQueries = ["louis", "lvmh", "vuitton", "路易威登", "酩悦轩尼诗", "moet"]
var aliasOK = true
for q in aliasQueries {
    let hits = SymbolSearch.matchAliases(q)
    let ok = hits.contains { $0.code == "uslvmuy" }
    aliasOK = aliasOK && ok
    print("[\(ok ? "PASS" : "FAIL")] 别名 '\(q)' → \(hits.map { "\($0.code)/\($0.name)" }.joined(separator: ","))")
}
if !aliasOK { exit(11) }

// 3.11 右键菜单 stockanalysis.com 映射：港股保留 4 位零填充、美股小写 ticker、A股 sha/she 前缀。
let stockAnalysisCases: [(String, String)] = [
    ("hk00700", "https://stockanalysis.com/quote/hkg/0700/"),   // 腾讯控股（用户实测失败）
    ("hk00388", "https://stockanalysis.com/quote/hkg/0388/"),   // 香港交易所（用户实测失败）
    ("hk01810", "https://stockanalysis.com/quote/hkg/1810/"),   // 小米集团（用户实测正常）
    ("hk06862", "https://stockanalysis.com/quote/hkg/6862/"),   // 海底捞（用户原始样例）
    ("hk700",   "https://stockanalysis.com/quote/hkg/0700/"),   // 短码自动补齐 4 位
    ("uspdd",   "https://stockanalysis.com/stocks/pdd/"),        // 拼多多
    ("usPDD",   "https://stockanalysis.com/stocks/pdd/"),        // 代码大小写不敏感
    ("sh601318", "https://stockanalysis.com/quote/sha/601318/"), // 中国平安
    ("sz000001", "https://stockanalysis.com/quote/she/000001/"), // 平安银行
]
var saOK = true
for (code, expected) in stockAnalysisCases {
    let got = StockAnalysisLink.url(for: code)?.absoluteString ?? "-"
    let ok = got == expected
    saOK = saOK && ok
    print("[\(ok ? "PASS" : "FAIL")] stockanalysis 映射 \(code) → \(got)")
}
let saUnsupported = StockAnalysisLink.url(for: "hkHSCEI") == nil
saOK = saOK && saUnsupported
print("[\(saUnsupported ? "PASS" : "FAIL")] stockanalysis 不支持标的禁用 — hkHSCEI")

// v3.31 雪球个股页映射：A股 SH/SZ/BJ + 6位，港股 5位数字/已实测指数，美股大写 ticker。
let xueqiuCases: [(String, String)] = [
    ("hk00700",  "https://xueqiu.com/S/00700"),
    ("hk700",    "https://xueqiu.com/S/00700"),
    ("hkHSCEI",  "https://xueqiu.com/S/HKHSCEI"),
    ("sh601318", "https://xueqiu.com/S/SH601318"),
    ("sh000001", "https://xueqiu.com/S/SH000001"),
    ("sz000001", "https://xueqiu.com/S/SZ000001"),
    ("bj430047", "https://xueqiu.com/S/BJ430047"),
    ("usAAPL",   "https://xueqiu.com/S/AAPL"),
    ("usBRK.B",  "https://xueqiu.com/S/BRK.B"),
    ("usIXIC",   "https://xueqiu.com/S/.IXIC"),
]
var xqOK = true
for (code, expected) in xueqiuCases {
    let got = XueqiuLink.url(for: code)?.absoluteString ?? "-"
    let ok = got == expected
    xqOK = xqOK && ok
    print("[\(ok ? "PASS" : "FAIL")] 雪球映射 \(code) → \(got)")
}
// 大宗 cmbtc 对应的是 Grayscale BTC ETF，不是比特币现货；未知港指不拼 URL。
let xqUnsupported = XueqiuLink.url(for: "cmbtc") == nil && XueqiuLink.url(for: "hkUNKNOWN") == nil
xqOK = xqOK && xqUnsupported
print("[\(xqUnsupported ? "PASS" : "FAIL")] 雪球不支持标的禁用 — cmbtc / hkUNKNOWN")
if !xqOK { exit(13) }
// v3.32：悬停代码暂存 + CLI Tab 补全（前置到既有 SIGSEGV 崩溃点之前，确保能执行到）。
// 只接受 CLI 可识别的规范码；空行补 q、已有命令替换符号位并保留选项、无符号命令不补全。
let hoverNormOK = CliHoverCode.normalized("hk00700") == "hk00700"
    && CliHoverCode.normalized("usAAPL") == "usaapl"   // CLI resolve 大小写不敏感
    && CliHoverCode.normalized("cmbtc") == "cmbtc"
    && CliHoverCode.normalized("  sh600036  ") == "sh600036"
    && CliHoverCode.normalized("腾讯") == nil            // 中文名不是代码
    && CliHoverCode.normalized("hk 00700") == nil        // 含空格非法
    && CliHoverCode.normalized("") == nil
let staged = CliHoverCode.shared.store("hk01810")
let storeOK = staged == "hk01810" && CliHoverCode.shared.current() == "hk01810"
    && CliHoverCode.shared.store("腾讯") == nil
    && CliHoverCode.shared.current() == "hk01810"        // 非法码不覆盖有效值
let compOK = CliCompletion.applying(input: "", hoverCode: "hk00700") == "q hk00700 "
    && CliCompletion.applying(input: "q ", hoverCode: "hk00700") == "q hk00700 "
    && CliCompletion.applying(input: "val sh600036", hoverCode: "hk00700") == "val hk00700 "
    && CliCompletion.applying(input: "kline hk00700 --limit 20", hoverCode: "usAAPL")
        == "kline usaapl --limit 20 "
    && CliCompletion.applying(input: "hk00", hoverCode: "hk00700") == "hk00700 "
    && CliCompletion.applying(input: "watch", hoverCode: "hk00700") == nil
    && CliCompletion.applying(input: "q", hoverCode: nil) == nil
    && CliCompletion.applying(input: "q", hoverCode: "腾讯") == nil
let tabHelpOK = CliHelp.text.contains { $0.contains("Tab") && $0.contains("悬停") }
print("[\(hoverNormOK && storeOK && compOK && tabHelpOK ? "PASS" : "FAIL")] CLI 悬停代码暂存 + Tab 补全 — 规范码/非法拦截/空行补q/符号位替换/选项保留/help提示")
if !(hoverNormOK && storeOK && compOK && tabHelpOK) { exit(14) }
// 替代 GuruFocus summary 的 statistics 页：四套代码规则 + 不支持标的。
let saStatsCases: [(String, String)] = [
    ("hk00700",  "https://stockanalysis.com/quote/hkg/0700/statistics/"),
    ("hk01810",  "https://stockanalysis.com/quote/hkg/1810/statistics/"),
    ("usAAPL",   "https://stockanalysis.com/stocks/aapl/statistics/"),
    ("sh600519", "https://stockanalysis.com/quote/sha/600519/statistics/"),
    ("sz000001", "https://stockanalysis.com/quote/she/000001/statistics/"),
]
var saStatsOK = true
for (code, expected) in saStatsCases {
    let got = StockAnalysisLink.statisticsURL(for: code)?.absoluteString ?? "-"
    let ok = got == expected
    saStatsOK = saStatsOK && ok
    print("[\(ok ? "PASS" : "FAIL")] 基本面 statistics \(code) → \(got)")
}
let saStatsUnsupported = StockAnalysisLink.statisticsURL(for: "cmbtc") == nil
saStatsOK = saStatsOK && saStatsUnsupported
print("[\(saStatsUnsupported ? "PASS" : "FAIL")] 基本面 statistics 不支持标的禁用 — cmbtc")

// v2.78：美股 ETF 走 /etf/ 而非 /stocks/（后者会把 MAGS 302 到无关个股 SNT）。
let saETFCases: [(String, String)] = [
    ("usmags", "https://stockanalysis.com/etf/mags/"),
    ("usSPY",  "https://stockanalysis.com/etf/spy/"),
    ("usQQQ",  "https://stockanalysis.com/etf/qqq/"),
]
var saETFOK = true
for (code, expected) in saETFCases {
    let got = StockAnalysisLink.url(for: code)?.absoluteString ?? "-"
    let ok = got == expected
    saETFOK = saETFOK && ok
    print("[\(ok ? "PASS" : "FAIL")] stockanalysis ETF 分流 \(code) → \(got)")
}
let etfNoStats = StockAnalysisLink.statisticsURL(for: "usmags") == nil
let stockIntact = StockAnalysisLink.url(for: "usAAPL")?.absoluteString
    == "https://stockanalysis.com/stocks/aapl/"
let etfFlagOK = StockAnalysisLink.isETF("usmags") && !StockAnalysisLink.isETF("usAAPL")
saETFOK = saETFOK && etfNoStats && stockIntact && etfFlagOK
print("[\(etfNoStats && stockIntact && etfFlagOK ? "PASS" : "FAIL")] ETF 无 statistics 页 / 个股路径不受影响")
if !saOK || !saStatsOK || !saETFOK { exit(12) }

// 3.11d 基本面本地化：HTML 解析 / 中文化 / 分组顺序 / 缓存增量（2026-11-24 v2.75）。
let fixture = """
<html><body>{data:[{id:"roe",title:"Return on Equity (ROE)",value:"18.89%",hover:"18.886%"},\
{id:"roce",title:"Return on Capital Employed (ROCE)",value:"14.32%",hover:"14.318%"},\
{id:"pe",title:"PE Ratio",value:"11.48",hover:"11.483"},\
{id:"analystRatings",title:"Analyst Consensus",value:"Strong Buy",hover:"Strong Buy"},\
{id:"lynchFairValue",title:"Lynch Fair Value",value:null,hover:null,proOnly:true}]}</body></html>
"""
if let snap = FundamentalsData.parse(html: fixture, code: "hk00700", name: "腾讯控股", currency: "HKD") {
    let roeOK = snap.field("roe") == "18.89%" && snap.field("roce") == "14.32%"
    let proSkipped = snap.field("lynchFairValue") == nil
    let cnOK = snap.fields.first { $0.id == "roe" }?.titleCN == "净资产收益率 (ROE)"
    let ratingOK = FundamentalsData.localizedValue("Strong Buy") == "强烈买入"
    let secs = FundamentalsData.sections(snap)
    let orderOK = secs.first?.key == "valuation" && secs.count >= 2
    let groupsOK = secs.contains { $0.key == "valuation" && $0.fields.contains { $0.id == "pe" } } &&
                   secs.contains { $0.key == "efficiency" && $0.fields.contains { $0.id == "roce" } }
    let allOK = roeOK && proSkipped && cnOK && ratingOK && orderOK && groupsOK
    print("[\(allOK ? "PASS" : "FAIL")] 基本面解析/中文转译/分组 — 4组字段+付费字段跳过+估值优先")
    if !allOK { exit(12) }
} else {
    print("[FAIL] 基本面解析 — 无法解析 HTML fixture")
    exit(12)
}

// v2.76：右键「基本面」菜单可用性 — 大宗无股票基本面，四市场股票保留。
let fundamentalMenuCases: [(String, Bool)] = [
    ("cmbtc", false), ("cmoil", false), ("cmgold", false), ("cmusdcny", false),
    ("hk00700", true), ("usAAPL", true), ("sh600519", true), ("sz000001", true),
    ("hkHSCEI", false),
]
let menuOK = fundamentalMenuCases.allSatisfy { FundamentalsData.isAvailable(for: $0.0) == $0.1 }
print("[\(menuOK ? "PASS" : "FAIL")] 基本面右键菜单可见性 — 大宗/指数隐藏，四市场股票保留")
if !menuOK { exit(12) }

// v2.80：侧栏键盘导航 — 展平顺序 / 逐行移动钳制 / 右键菜单命令表。
let navItems: [WatchItem] = [
    WatchItem(code: "usAAPL", name: "苹果", market: "US"),      // 美股在后（展平顺序）
    WatchItem(code: "hk00700", name: "腾讯", market: "HK"),     // 港股居中
    WatchItem(code: "sh600519", name: "茅台", market: "SH"),    // A股在前
    WatchItem(code: "cmbtc", name: "比特币", market: "BULK"),   // 大宗最后
]
let flat = WatchlistNav.flattenedCodes(from: navItems)
let flatOK = flat == ["sh600519", "hk00700", "usAAPL", "cmbtc"]
print("[\(flatOK ? "PASS" : "FAIL")] 键盘导航展平顺序 — A股→港股→美股→大宗")
let navCases: [(String?, Int, String?)] = [
    (nil, 1, "sh600519"),          // 无焦点 + 下 → 首行
    ("sh600519", 1, "hk00700"),    // 下 → 下一行
    ("hk00700", -1, "sh600519"),   // 上 → 上一行
    ("cmbtc", 1, "cmbtc"),         // 末行 + 下 → 钳制
    ("sh600519", -1, "sh600519"),  // 首行 + 上 → 钳制
    ("usAAPL", 1, "cmbtc"),
]
let moveOK = navCases.allSatisfy { WatchlistNav.move(from: $0.0, codes: flat, delta: $0.1) == $0.2 }
print("[\(moveOK ? "PASS" : "FAIL")] 键盘上下逐行移动 — 首尾钳制不回绕")
// 菜单命令表：股票 MSN/雪球/stockanalysis/基本面 + 笔记/复制/删除（7项，TV 仅大宗兜底）；
// 大宗无雪球/基本面/无 stockanalysis，仅有 MSN/TV/笔记/复制/删除（5项）。
let stockCmds = WatchlistNav.menuCommands(for: "hk00700").map { $0.action }
let stockMenuOK = stockCmds == [.openMSN, .openXueqiu, .openStockAnalysis, .openFundamentals, .openNotes, .copyCode, .removeWatch]
let bulkCmds = WatchlistNav.menuCommands(for: "cmbtc").map { $0.action }
let bulkMenuOK = bulkCmds == [.openMSN, .openTradingView, .openNotes, .copyCode, .removeWatch]
let cmdOK = stockMenuOK && bulkMenuOK
print("[\(cmdOK ? "PASS" : "FAIL")] 键盘菜单命令表 — 股票7项/大宗5项，与右键同源")
// v3.49：笔记文件名归一化与菜单入口
let notesNameOK = StockNotes.sanitizedCode("HK09980") == "hk09980"
    && StockNotes.sanitizedCode("cmUSD/CNY") == "cmusdcny"
    && WatchlistNav.menuCommands(for: "hk09980").first(where: { $0.action == .openNotes })?.title == "笔记"
print("[\(notesNameOK ? "PASS" : "FAIL")] 笔记代码归一化与右键入口")
// v3.36：基本面菜单项标注 Space 快捷键（v3.35 曾用 F10，因冲突改键）。
let spaceHintOK = WatchlistNav.menuCommands(for: "hk00700")
    .first(where: { $0.action == .openFundamentals })?.title.contains("Space") == true
print("[\(spaceHintOK ? "PASS" : "FAIL")] 基本面菜单标注 Space 快捷键")

// v2.88：滚动窗口决策 — 焦点触底下移5行 / 触顶上移5行 / 远距离跳跃重定位 / 中部不滚。
// 20 行列表，可见 6 行，步长 5。
let scrollCases: [(Int, Int, Int, Int)] = [
    // (focusIndex, windowTop, visibleCount, expectedTop)
    (3,  0, 6, 0),   // 焦点在可见窗口中部 → 不滚
    (5,  0, 6, 0),   // 焦点=末可见行(top+5) → 不滚（避免抖动）
    (6,  0, 6, 5),   // 焦点越过末行 → 下移 5
    (11, 5, 6, 10),  // 再次越界 → 继续下移 5
    (9,  10, 6, 5),  // 焦点越过首行(top=10) → 上移 5
    (4,  5, 6, 0),   // 再上 → 到顶钳制
    (18, 0, 6, 14),  // 远距离跳跃（首次 hover 中部）：重定位让焦点靠下（18-6+2=14）
    (1,  14, 6, 0),  // 远距离向上跳跃：重定位让焦点靠上（1-2<0 → 0）
    (19, 15, 6, 14), // 接近列表末尾 → 窗口钳制在 maxTop=14
]
let scrollOK = scrollCases.allSatisfy {
    WatchlistNav.scrollWindowTop(focusIndex: $0.0, windowTop: $0.1, visibleCount: $0.2, total: 20) == $0.3
}
print("[\(scrollOK ? "PASS" : "FAIL")] 键盘滚动窗口 — 触底下移5行，远距离重定位，末尾钳制")

// v3.03：上键提前滚动 — 距窗口顶部只剩 3 行就整体上移 5 行（可见 12 行、总 40 行，贴近实际侧栏）。
let topEdgeCases: [(Int, Int, Int)] = [
    // (focusIndex, windowTop, expectedTop)
    (23, 20, 15), // 焦点 = top+3 → 提前上移 5
    (22, 20, 15), // 焦点 = top+2 → 提前上移 5
    (24, 20, 20), // 焦点 = top+4 → 不滚
    (27, 20, 20), // 焦点在可见中部 → 不滚（避免抖动）
    (7,  4,  0),  // 临近顶部 → 上移钳制到 0
]
let topEdgeOK = topEdgeCases.allSatisfy {
    WatchlistNav.scrollWindowTop(focusIndex: $0.0, windowTop: $0.1, visibleCount: 12, total: 40) == $0.2
}
print("[\(topEdgeOK ? "PASS" : "FAIL")] 上键提前滚动 — 距顶 3 行即上移 5 行，中部不抖动")
if !flatOK || !moveOK || !cmdOK || !scrollOK || !topEdgeOK { exit(12) }

// v2.77：CLI 缓存优先 — 常用字段格式化 + 来源标注 + 缓存可用性判定。
let cliFieldData: [(String, String)] = [
    ("marketcap", "2.43T"), ("pe", "11.48"), ("peForward", "12.30"), ("pb", "3.21"),
    ("roe", "18.89%"), ("roce", "14.32%"), ("roic", "12.10%"),
    ("grossMargin", "52.30%"), ("profitMargin", "30.10%"),
    ("dividendYield", "3.20%"), ("analystRatings", "Strong Buy"),
    ("ch1y", "+25.60%"), ("priceTargetChange", "+12.30%"),
    ("zScore", "5.20"), ("fScore", "7"),
]
let cliSnap = FundamentalsData.Snapshot(
    code: "hk00700", name: "腾讯控股", currency: "HKD",
    fetchedAt: Date(timeIntervalSince1970: 1763978400),
    source: "stockanalysis.com/statistics",
    fields: cliFieldData.map { FundamentalsData.Field(
        id: $0.0, titleEN: $0.0, titleCN: FundamentalsData.chinese[$0.0] ?? $0.0,
        value: $0.1, precise: nil) })
let cliLines = CliFundamentalsFormat.fundamentals(cliSnap, name: "腾讯控股")
let cliText = cliLines.map { $0.text }.joined(separator: "\n")
let cliShapeOK = cliLines.count >= 8 && cliLines.count <= 12
let cliFieldsOK = cliText.contains("ROE 18.89%") && cliText.contains("ROCE 14.32%")
    && cliText.contains("市值 2.43T") && cliText.contains("股息率 3.20%")
    && cliText.contains("评级 强烈买入") && cliText.contains("52周涨跌 +25.60%")
    && cliText.contains("共 15 项字段")
let cliSourceOK = CliFundamentalsFormat.source(cliSnap.fetchedAt).contains("StockAnalysis 本地缓存")
    && cliText.contains("StockAnalysis 本地缓存")
let cliROEOK = CliFundamentalsFormat.roe(cliSnap, name: "腾讯控股", derived: "15.20%")
    .contains { $0.text.contains("18.89%") }
let cliROCEOK = CliFundamentalsFormat.roce(cliSnap, name: "腾讯控股")
    .contains { $0.text.contains("14.32%") }
let cliUsableOK = CliFundamentalsFormat.isUsable(cliSnap) && !CliFundamentalsFormat.isUsable(nil)
    && CliFundamentalsFormat.hasROCE(cliSnap)
let cliNoROCEOK = !CliFundamentalsFormat.hasROCE(FundamentalsData.Snapshot(
    code: "usAAPL", name: "苹果", currency: "USD", fetchedAt: Date(),
    source: "stockanalysis.com/statistics",
    fields: [FundamentalsData.Field(id: "roe", titleEN: "ROE", titleCN: "ROE", value: "n/a", precise: nil)]))
let cliOK = cliShapeOK && cliFieldsOK && cliSourceOK && cliROEOK && cliROCEOK && cliUsableOK && cliNoROCEOK
print("[\(cliOK ? "PASS" : "FAIL")] CLI 缓存优先输出 — 常用字段编号/来源标注/降级可用性判定")
if !cliOK { exit(12) }

// 3.11b GuruFocus 基本面 summary 映射：三市场 + 不支持标的 + 净化脚本不误伤主体。
let guruCases: [(String, String)] = [
    ("hk00700",  "https://www.gurufocus.com/stock/HKSE:00700/summary"),
    ("usAAPL",   "https://www.gurufocus.com/stock/AAPL/summary"),
    ("sh600519", "https://www.gurufocus.com/stock/SHSE:600519/summary"),
    ("sz000001", "https://www.gurufocus.com/stock/SZSE:000001/summary"),
]
var guruOK = true
for (code, expected) in guruCases {
    let got = GuruFocusLink.url(for: code)?.absoluteString ?? "-"
    let ok = got == expected
    guruOK = guruOK && ok
    print("[\(ok ? "PASS" : "FAIL")] GuruFocus 映射 \(code) → \(got)")
}
let guruNoCm  = GuruFocusLink.url(for: "cmbtc") == nil      // 数字商品无页面
let guruNoIdx = GuruFocusLink.url(for: "hkHSCEI") == nil    // 指数无页面
guruOK = guruOK && guruNoCm && guruNoIdx
print("[\(guruNoCm && guruNoIdx ? "PASS" : "FAIL")] GuruFocus 不支持标的禁用 — cmbtc / hkHSCEI")
// 净化脚本：判定域名正确、两套脚本已注入、CSS 不含会误伤数据表格的宽泛 ad 规则。
if let gfURL = URL(string: "https://www.gurufocus.com/stock/HKSE:00700/summary") {
    guruOK = guruOK && GuruFocusLink.isGuruFocus(gfURL)
}
if let saURL = URL(string: "https://stockanalysis.com/stocks/aapl/") {
    guruOK = guruOK && !GuruFocusLink.isGuruFocus(saURL)
}
let guruCSS = GuruFocusLink.noiseCSSRules.joined()
let guruBroadAd = guruCSS.contains("[class*=\"ad\"]") || guruCSS.contains("[class*='ad']")
let guruHasDialog = guruCSS.contains("dialog") && guruCSS.contains("cookie")
let guruHasObserver = GuruFocusLink.cleanupScript.contains("MutationObserver")
let guruHasAccept = GuruFocusLink.cleanupScript.contains("Accept all")
// 滚动触发的深色遮罩净化：计算样式指纹 + 滚动监听 + body 解锁 + 模糊层识别。
let guruHasCurtain = GuruFocusLink.cleanupScript.contains("isDarkCurtain") &&
                     GuruFocusLink.cleanupScript.contains("killDarkCurtains")
let guruHasScroll = GuruFocusLink.cleanupScript.contains("addEventListener('scroll'") &&
                    GuruFocusLink.cleanupScript.contains("lastScrollSweep")
let guruHasUnlock = GuruFocusLink.cleanupScript.contains("unlockScroll") &&
                    GuruFocusLink.cleanupScript.contains("style.overflow = 'auto'")
let guruHasBlur = GuruFocusLink.cleanupScript.contains("backdropFilter")
// 重开白屏修复：CF 验证页豁免 + 去破坏化（不 remove 节点，只 display:none）
let guruHasCFGuard = GuruFocusLink.cleanupScript.contains("isCFChallenge") &&
                     GuruFocusLink.cleanupScript.contains("if (isCFChallenge()) { return; }")
let guruHasHide = GuruFocusLink.cleanupScript.contains("function hide(el)") &&
                  GuruFocusLink.cleanupScript.contains("setProperty('display', 'none', 'important')")
let guruNoRemove = !GuruFocusLink.cleanupScript.contains(".remove()")
// 2026-11-24 半屏空白修复：付费墙必须是「去模糊」而不是「隐藏内容」。
let guruNoPaywallHide = !guruCSS.contains("[class*=\"paywall\" i] { display:none")
let guruHasRevealCSS = guruCSS.contains("filter:none !important") && guruCSS.contains("opacity:1 !important") &&
                      guruCSS.contains("display:revert !important")
let guruScript = GuruFocusLink.cleanupScript
let guruHasRevealJS = guruScript.contains("isContentNode") &&
                     guruScript.contains("function reveal(el)") &&
                     guruScript.contains("function revealOrHide(el)") &&
                     guruScript.contains("function revealLockedContent(root)") &&
                     guruScript.contains("fullSweep(root)")
// 绝不移除 inline display:none —— 会把站点 mega-menu 误展开（2026-11-24 实测）。
let guruMenuSafe = !guruScript.contains("removeProperty('display')") &&
                   !guruScript.contains("function rescueHiddenData()")
let guruSweepSafe = !guruScript.contains("[class*=\"subscribe-modal\" i],[class*=\"paywall\" i]")
guruOK = guruOK && !guruBroadAd && guruHasDialog && guruHasObserver && guruHasAccept
         && guruHasCurtain && guruHasScroll && guruHasUnlock && guruHasBlur
         && guruHasCFGuard && guruHasHide && guruNoRemove
         && guruNoPaywallHide && guruHasRevealCSS && guruHasRevealJS && guruSweepSafe && guruMenuSafe
print("[\(!guruBroadAd && guruHasDialog && guruHasObserver && guruHasAccept ? "PASS" : "FAIL")] GuruFocus 净化脚本 — 域名判定/注入/无误伤宽泛规则")
print("[\(guruHasCurtain && guruHasScroll && guruHasUnlock && guruHasBlur ? "PASS" : "FAIL")] GuruFocus 滚动深色遮罩净化 — 样式指纹/滚动监听/body解锁/模糊层")
print("[\(guruHasCFGuard && guruHasHide && guruNoRemove ? "PASS" : "FAIL")] GuruFocus 重开白屏修复 — CF验证页豁免/非破坏性隐藏/无remove")
print("[\(guruNoPaywallHide && guruHasRevealCSS && guruHasRevealJS && guruSweepSafe && guruMenuSafe ? "PASS" : "FAIL")] GuruFocus 半屏空白修复 — 内容容器只去模糊不隐藏/内容主体保护/菜单不误展开")
if !guruOK { exit(13) }

// 3.11c WebView 窗口尺寸记忆：站点级归一化键（按 host 共享、忽略 path/query/fragment）+ 尺寸夹取。
var frameOK = true
func frameKey(_ s: String) -> String { (URL(string: s).flatMap { WebWindowFrameKey.normalize($0) }) ?? "-" }
let frameKeyCases: [(String, String)] = [
    ("https://www.gurufocus.com/stock/HKSE:00700/summary?x=1#top", "https://www.gurufocus.com"),
    ("https://www.gurufocus.com/stock/AAPL/summary/", "https://www.gurufocus.com"),
    ("https://WWW.MSN.CN/zh-cn/money/stockdetails/700-hk-stock/fi-a?ocid=abc", "https://www.msn.cn"),
]
for (raw, expect) in frameKeyCases {
    let got = frameKey(raw)
    let ok = got == expect
    frameOK = frameOK && ok
    print("[\(ok ? "PASS" : "FAIL")] 窗口尺寸键 \(raw) → \(got)")
}
// 站点内共享：同站不同标的页必须同 key（用户诉求）
let sameSiteGF = frameKey("https://www.gurufocus.com/stock/HKSE:00700/summary") == frameKey("https://www.gurufocus.com/stock/AAPL/summary")
let sameSiteMSN = frameKey("https://www.msn.cn/zh-cn/money/stockdetails/700-hk-stock/fi-a?ocid=a") == frameKey("https://www.msn.cn/zh-cn/money/stockdetails/388-hk-stock/fi-b?ocid=b")
frameOK = frameOK && sameSiteGF && sameSiteMSN
print("[\(sameSiteGF && sameSiteMSN ? "PASS" : "FAIL")] 站点内共享 — GF 腾讯=苹果 / MSN 两标的同 key")
// 跨站隔离：不同站点必须不同 key
let crossSite = frameKey("https://www.gurufocus.com/stock/HKSE:00700/summary") != frameKey("https://www.msn.cn/zh-cn/money/stockdetails/700-hk-stock/fi-a")
frameOK = frameOK && crossSite
print("[\(crossSite ? "PASS" : "FAIL")] 跨站隔离 — GF 与 MSN 不同 key")
frameOK = frameOK && (URL(string: "about:blank").flatMap { WebWindowFrameKey.normalize($0) } == nil)
// 端口参与区分
let portAware = frameKey("http://localhost:8080/a") != frameKey("http://localhost:9090/a")
frameOK = frameOK && portAware
print("[\(portAware ? "PASS" : "FAIL")] 端口区分 — localhost:8080 vs :9090")
let c1 = WebWindowFrameKey.clamped(width: 900, height: 700, minWidth: 640, minHeight: 460, maxWidth: 1800, maxHeight: 1000)
frameOK = frameOK && (c1?.w == 900 && c1?.h == 700)
let c2 = WebWindowFrameKey.clamped(width: 100, height: 99999, minWidth: 640, minHeight: 460, maxWidth: 1800, maxHeight: 1000)
frameOK = frameOK && (c2?.w == 640 && c2?.h == 1000)
frameOK = frameOK && (WebWindowFrameKey.clamped(width: .nan, height: 700, minWidth: 640, minHeight: 460, maxWidth: 1800, maxHeight: 1000) == nil)
print("[\(frameOK ? "PASS" : "FAIL")] 窗口尺寸记忆 — 归一化/异常键/尺寸夹取")
if !frameOK { exit(14) }

// 3.11b v3.04 CLI 隐藏缓存组：任意代码（未入自选）也能查询。
// 用临时目录 + 独立 UserDefaults suite 完全隔离，绝不污染真实偏好/bridge。
do {
    let tmp = FileManager.default.temporaryDirectory
        .appendingPathComponent("qt_clicache_test_\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    // 复制一份真实 bridge 作为基线（保证 watchlist 解码成功）。
    try FileManager.default.copyItem(at: bridgeURL, to: tmp.appendingPathComponent("bridge.json"))
    let suite = "qt.clicache.test.\(UUID().uuidString)"
    let testDefaults = UserDefaults(suiteName: suite)!
    let store = BridgeStore(fileURL: tmp.appendingPathComponent("bridge.json"),
                            defaults: testDefaults, sqlitePath: tmp.appendingPathComponent("t.sqlite3"))

    // (a) 裸代码推导：02015 → hk02015；0700 → hk00700；600036 → sh600036。
    let c1 = CliLocalExecutor.resolve("02015", store: store)
    let c2 = CliLocalExecutor.resolve("0700", store: store)
    let c3 = CliLocalExecutor.resolve("600036", store: store)
    let deriveOK = c1 == "hk02015" && c2 == "hk00700" && c3 == "sh600036"
    print("[\(deriveOK ? "PASS" : "FAIL")] CLI裸码推导 — 02015→\(c1 ?? "-") / 0700→\(c2 ?? "-") / 600036→\(c3 ?? "-")")
    if !deriveOK { exit(15) }

    // (b) 登记前：未入自选、非已知代码。
    let before = store.isKnownCode("hk02015")
    let inWatchBefore = store.watchlist.contains { $0.code == "hk02015" }
    let regOK0 = !before && !inWatchBefore
    print("[\(regOK0 ? "PASS" : "FAIL")] 隐藏组登记前 — isKnown=\(before) / 在侧栏=\(inWatchBefore)")
    if !regOK0 { exit(16) }

    // (c) 登记后：isKnown=true，但侧栏 watchlist 仍不含该代码（隐藏），displayName 可读。
    _ = store.registerCliCache(code: "hk02015", name: "理想汽车-W", market: "hk")
    let after = store.isKnownCode("hk02015")
    let inWatchAfter = store.watchlist.contains { $0.code == "hk02015" }
    let name = store.displayName(for: "hk02015")
    let regOK = after && !inWatchAfter && name == "理想汽车-W"
    print("[\(regOK ? "PASS" : "FAIL")] 隐藏组登记后 — isKnown=\(after) / 在侧栏=\(inWatchAfter) / 名称=\(name ?? "-")")
    if !regOK { exit(17) }

    // (d) 重复登记不重复写入（幂等）：返回 false 表示已登记。
    let again = store.registerCliCache(code: "hk02015", name: nil, market: nil)
    let idemOK = again == false && store.watchlist.contains { $0.code == "hk02015" } == false
    print("[\(idemOK ? "PASS" : "FAIL")] 隐藏组幂等 — 重复登记返回 \(again)")
    if !idemOK { exit(18) }

    // (e) v3.15 防线：中文名/非 ASCII 假代码不得进入代码通道。
    //     2026-11-27 事故：CLI 查询中文名被当代码写入 → 刷新器 URL 编码失败 → 全部行情停更。
    let badCodes = ["小鹏", "赛力斯", "新秀丽", "腾讯控股 A", "hk00700 "]
    let plausibleOK = badCodes.allSatisfy { !CliLocalExecutor.isPlausibleCode($0) }
        && CliLocalExecutor.isPlausibleCode("hk00700")
        && CliLocalExecutor.isPlausibleCode("usant")
        && CliLocalExecutor.isPlausibleCode("cmau9999")
    print("[\(plausibleOK ? "PASS" : "FAIL")] 非法代码识别 — 中文/空格被拒，合法码通过")
    if !plausibleOK { exit(19) }

    let regBad = store.registerCliCache(code: "小鹏", name: nil, market: nil)
    let badIsKnown = store.isKnownCode("小鹏")
    let inHidden = (testDefaults.stringArray(forKey: "QuoteTerminal.cliHiddenCodes") ?? []).contains("小鹏")
    let guardOK = regBad == false && !badIsKnown && !inHidden
    print("[\(guardOK ? "PASS" : "FAIL")] 中文名拒绝登记 — 返回=\(regBad) isKnown=\(badIsKnown) 在隐藏组=\(inHidden)")
    if !guardOK { exit(20) }

    testDefaults.removePersistentDomain(forName: suite)
    try? FileManager.default.removeItem(at: tmp)
}

// 3.12 MSN 财经映射：自选股逐条实测 URL（symbol-country-type/fi-secId）。
let msnCases: [(String, String)] = [
    ("hk00700", "https://www.msn.cn/zh-cn/money/stockdetails/700-hk-stock/fi-ah5lh7?ocid=ansMSNMoney11"),
    ("hk00388", "https://www.msn.cn/zh-cn/money/stockdetails/388-hk-stock/fi-ah4ovh?ocid=ansMSNMoney11"),
    ("hk01810", "https://www.msn.cn/zh-cn/money/stockdetails/1810-hk-stock/fi-bgnyp2?ocid=ansMSNMoney11"),
    ("hk03690", "https://www.msn.cn/zh-cn/money/stockdetails/3690-hk-stock/fi-bgpeqh?ocid=ansMSNMoney11"),
    ("hk09618", "https://www.msn.cn/zh-cn/money/stockdetails/9618-hk-stock/fi-busxgh?ocid=ansMSNMoney11"),
    ("hk06862", "https://www.msn.cn/zh-cn/money/stockdetails/6862-hk-stock/fi-bgqe1h?ocid=ansMSNMoney11"),
    ("sh601318", "https://www.msn.cn/zh-cn/money/stockdetails/601318-cn-stock/fi-ad99yc?ocid=ansMSNMoney11"),
    ("sh600489", "https://www.msn.cn/zh-cn/money/stockdetails/600489-cn-stock/fi-ad86im?ocid=ansMSNMoney11"),
    ("sh513050", "https://www.msn.cn/zh-cn/money/stockdetails/513050-cn-etf/fi-ad79im?ocid=ansMSNMoney11"),
    ("sh000001", "https://www.msn.cn/zh-cn/money/stockdetails/000001-cn-index/fi-adfh77?ocid=ansMSNMoney11"),
    ("sz000001", "https://www.msn.cn/zh-cn/money/stockdetails/000001-cn-stock/fi-adaimw?ocid=ansMSNMoney11"),
    ("sh601398", "https://www.msn.cn/zh-cn/money/stockdetails/601398-cn-stock/fi-ad9b1h?ocid=ansMSNMoney11"),
    ("uspdd", "https://www.msn.cn/zh-cn/money/stockdetails/pdd-us-stock/fi-bjojk2?ocid=ansMSNMoney11"),
]
var msnOK = true
for (code, expected) in msnCases {
    let got = MsnFinanceLink.url(for: code)?.absoluteString ?? "-"
    let ok = got == expected
    msnOK = msnOK && ok
    print("[\(ok ? "PASS" : "FAIL")] MSN映射 \(code) → \(got)")
}
// autosuggest 离线解析：外层 stocks[] 是「JSON 字符串」，需二次反序列化；
// 用不在 known 表里的新标的验证联网兜底路径可正确拼 URL。
let inner: [String: Any] = [
    "RT00S": "AAPL", "RT0EC": "US", "OS010": "ST", "SecId": "abcd12",
    "RT00E": "126", "FullInstrument": "126.1.AAPL.NAS",
]
let innerJSON = String(data: try JSONSerialization.data(withJSONObject: inner), encoding: .utf8)!
let outerJSON = try JSONSerialization.data(withJSONObject: ["count": 1, "data": ["stocks": [innerJSON]]])
let parsedMSN = MsnFinanceLink.parse(outerJSON, code: "usAAPL")?.absoluteString ?? "-"
let parseMSNOK = parsedMSN == "https://www.msn.cn/zh-cn/money/stockdetails/aapl-us-stock/fi-abcd12?ocid=ansMSNMoney11"
msnOK = msnOK && parseMSNOK
print("[\(parseMSNOK ? "PASS" : "FAIL")] MSN autosuggest解析 → \(parsedMSN)")
if !msnOK { exit(13) }

// 3.13b 自选股按上市地区分组：代码前缀判定（指数按代码归位）+ 真实清单分组
var groupOK = true
let groupCases: [(String, WatchGroup)] = [
    ("sh601318", .aShare), ("sz000001", .aShare), ("sh000001", .aShare),   // A股 + 上证指数
    ("bj430047", .aShare),                                                  // 北交所
    ("hk00700", .hk), ("hkHSCEI", .hk), ("hkHSI", .hk),                    // 港股 + 国企/恒生指数
    ("uspdd", .us), ("usIXIC", .us),                                        // 美股 + 纳斯达克指数
    ("cmoil", .bulk), ("cmUSDCNY", .bulk), ("cmgc001", .bulk),              // 大宗（★优先于 us/hk 前缀）
    ("unknown", .other),
]
for (code, expect) in groupCases {
    let got = WatchGroup.forCode(code)
    let ok = got == expect
    groupOK = groupOK && ok
    print("[\(ok ? "PASS" : "FAIL")] 分组判定 \(code) → \(got.rawValue)")
}
// 真实 watchlist 分组：只含港股+A股（当前清单），顺序 A股→港股，组内数量守恒
let grouped = WatchGroup.grouped(bridge.watchlist)
let totalInGroups = grouped.reduce(0) { $0 + $1.items.count }
let countOK = totalInGroups == bridge.watchlist.count
let orderOK = grouped.map { $0.group } == WatchGroup.ordered.filter { g in grouped.contains { $0.group == g } }
groupOK = groupOK && countOK && orderOK
print("[\(countOK ? "PASS" : "FAIL")] 分组数量守恒: \(totalInGroups)/\(bridge.watchlist.count)")
print("[\(orderOK ? "PASS" : "FAIL")] 分组顺序 A股→港股→美股→大宗→其他: \(grouped.map { $0.group.rawValue })")
if !groupOK { exit(15) }

// 3.13c 分组标题 → TradingView 热力图链接 + 红涨绿跌反转脚本
var heatOK = true
// dataSource 映射：港股 HSCEI / A股 AllCN / 美股 AllUSA / 其他 nil
let dsCases: [(WatchGroup, String?)] = [
    (.hk, "HSCEI"), (.aShare, "AllCN"), (.us, "AllUSA"), (.other, nil),
]
for (g, expect) in dsCases {
    let got = HeatmapLink.dataSource(for: g)
    let ok = got == expect
    heatOK = heatOK && ok
    print("[\(ok ? "PASS" : "FAIL")] 热力图数据源 \(g.rawValue) → \(got ?? "nil")")
}
// URL 三要素：host 正确 / fragment 含对应 dataSource / group=sector（红涨绿跌脚本靠此复刻官方）
for (g, ds) in dsCases where ds != nil {
    guard let u = HeatmapLink.url(for: g), let frag = u.fragment else {
        heatOK = false; continue
    }
    let ok = u.host == "cn.tradingview.com"
        && u.path.contains("/heatmap/stock")
        && frag.contains("dataSource%22%3A%22\(ds!)")
        && frag.contains("blockColor%22%3A%22change")
        && frag.contains("grouping%22%3A%22sector")
    heatOK = heatOK && ok
    print("[\(ok ? "PASS" : "FAIL")] 热力图URL \(g.rawValue): \(u.absoluteString.prefix(78))…")
}
// 「其他」组无热力图链接
heatOK = heatOK && (HeatmapLink.url(for: .other) == nil)
// 注入脚本命中：Cookie 屏蔽 + Canvas SVG feColorMatrix 精确矩阵 + DOM 涨跌识别 + 动态重渲染
// （DOM 实测：色块画在 Web Worker 的 canvas 上，需用滤镜；图例是 DOM 需内联同矩阵）
let flip = HeatmapLink.colorFlipScript
for token in ["feColorMatrix", "0.2649 1.83 -1.0953",    // 对齐自选股的精确矩阵
              "1.0132 -0.0397 0.0266", "0.1887 -0.6187 1.4267",
              "qtFlipRG", "filter:url(#qtFlipRG)",         // canvas 滤镜
              "tagName === 'CANVAS'",                       // canvas 交滤镜、DOM 单独处理
              "0.2649*r + 1.8300*g - 1.0953*b",            // DOM 用同一矩阵
              "g > r * 1.10", "r > g * 1.10",              // 涨跌色识别
              "acceptAll", "toastGroup", "qt-cookie-css",  // Cookie 横幅屏蔽
              "MutationObserver"] {                         // 动态重渲染
    let has = flip.contains(token)
    heatOK = heatOK && has
    print("[\(has ? "PASS" : "FAIL")] 反转脚本关键逻辑: \(token)")
}
// isHeatmap 域名/路径判定（热力图注入用），非热力图 TV 页面不注入
let tvHeat = URL(string: "https://cn.tradingview.com/heatmap/stock/#abc")!
let tvChart = URL(string: "https://cn.tradingview.com/chart/")!
heatOK = heatOK && HeatmapLink.isHeatmap(tvHeat) && !HeatmapLink.isHeatmap(tvChart)
        && !HeatmapLink.isHeatmap(saURL)
print("[\(heatOK ? "PASS" : "FAIL")] 热力图页面判定 — heatmap=true, chart/其他=false")
if !heatOK { exit(16) }

// ===== v2.58 TradingView 品种页链接（大宗自选股兜底） =====
do {
    var tvOK = true
    let tvCases: [(String, String)] = [
        ("TVC:UKOIL", "/symbols/TVC-UKOIL/"),
        ("NYMEX:CL1!", "/symbols/NYMEX-CL1!/"),
        ("OANDA:XAUUSD", "/symbols/OANDA-XAUUSD/"),
        ("FX_IDC:USDCNY", "/symbols/FX_IDC-USDCNY/"),
    ]
    for (sym, wantPath) in tvCases {
        guard let u = TradingViewLink.url(forSymbol: sym) else {
            tvOK = false
            print("[FAIL] TradingView 符号 \(sym) → nil")
            continue
        }
        // 注意：Foundation 的 URL.path 会规范化去掉末尾斜杠，故用 absoluteString 比对。
        let ok = u.host == "cn.tradingview.com"
            && u.absoluteString == "https://cn.tradingview.com" + wantPath
        tvOK = tvOK && ok
        print("[\(ok ? "PASS" : "FAIL")] TradingView符号 \(sym) → \(u.absoluteString)")
    }
    // 畸形/注入符号必须被拒绝（否则会拼出无效页面或半截 URL）
    for bad in ["", "UKOIL", "TVC:", ":UKOIL", "T VC:UKOIL", "TVC:UK OIL",
                "TVC:UK/OIL", "http://evil"] {
        let ok = TradingViewLink.url(forSymbol: bad) == nil
        tvOK = tvOK && ok
        if !ok { print("[FAIL] 非法 TradingView 符号未被拒绝: \(bad)") }
    }
    guard let oil = TradingViewLink.url(forCode: "cmoil") else {
        print("[FAIL] 大宗码 cmoil 未映射 TradingView 页面")
        exit(17)
    }
    let oilOK = oil.path.contains("UKOIL")
    tvOK = tvOK && oilOK
    print("[\(oilOK ? "PASS" : "FAIL")] 大宗码 cmoil → TradingView 品种页")
    let stockNone = TradingViewLink.url(forCode: "hk00700") == nil
    tvOK = tvOK && stockNone
    print("[\(stockNone ? "PASS" : "FAIL")] 股票码不误命中 TradingView 映射")
    let bulkCodes = BulkCatalog.all.filter { !$0.tv.isEmpty }
    let missing = bulkCodes.filter { TradingViewLink.url(forCode: $0.code) == nil }.map(\.code)
    let coverOK = missing.isEmpty
    tvOK = tvOK && coverOK
    print("[\(coverOK ? "PASS" : "FAIL")] TradingView 目录覆盖 \(bulkCodes.count) 个标的，缺失=\(missing)")
    if !tvOK { exit(17) }
}

// 3.13 MSN WebView 净化脚本：域名判定 + CSS/JS 关键选择器存在性 + 禁止误伤主体
var cleanOK = true
let msnURL = URL(string: "https://www.msn.cn/zh-cn/money/stockdetails/700-hk-stock/fi-ah5lh7")!
let saURL = URL(string: "https://stockanalysis.com/quote/hkg/700/")!
let msnSub = URL(string: "https://finance.msn.cn/zh-cn/money/stockdetails/x")!
cleanOK = cleanOK && MsnPageCleaner.isMSN(msnURL)
cleanOK = cleanOK && MsnPageCleaner.isMSN(msnSub)
cleanOK = cleanOK && !MsnPageCleaner.isMSN(saURL)
print("[\(cleanOK ? "PASS" : "FAIL")] 净化域名判定: msn主域/子域=true, stockanalysis=false")

let cssJoined = MsnPageCleaner.noiseCSSRules.joined()
for token in ["cmp-banner-sdk", "consent", "cookie-banner", "adsContainer",
              "rightRailSimpleAd", "fixedCommonHeader", "filmstrip", "leftStickyRail"] {
    let has = cssJoined.contains(token)
    cleanOK = cleanOK && has
    print("[\(has ? "PASS" : "FAIL")] 净化CSS含 \(token)")
}
// 关键保护1：不能出现会误伤 addWatchlist / mainCard 的宽泛规则
let hasBroadAd = cssJoined.contains("[class*=\"ad\"]") || MsnPageCleaner.cleanupScript.contains("[class*=\"ad\"]")
cleanOK = cleanOK && !hasBroadAd
// 关键保护2（v2.16 防回归）：主行情区关键节点绝不能被 display:none。
// v2.15 曾误隐藏 sideContentArea（含整个行情）和 navigationBarContainer（K线周期按钮）导致行情消失。
// 注意：宽度/居中调整（margin/width/display:block）是允许的，只有 display:none 才是致命的。
let hideRules = MsnPageCleaner.noiseCSSRules.filter { $0.contains("display:none") }
var touchedProtected: [String] = []
for p in MsnPageCleaner.protectedSelectors {
    if hideRules.contains(where: { $0.contains(p) }) { touchedProtected.append(p) }
}
let protectOK = touchedProtected.isEmpty
cleanOK = cleanOK && protectOK
print("[\(protectOK ? "PASS" : "FAIL")] 主行情区关键节点未被隐藏: \(MsnPageCleaner.protectedSelectors.count)个, 误伤=\(touchedProtected)")
// v2.20 全宽布局断言：外层拆grid、固定612/580px卡片容器被覆盖、JS inline宽度清理、顶部广告过滤
let cardWidthOK = cssJoined.contains("[class*=\"cardContainer\"]") &&
                  cssJoined.contains("[class*=\"mainCard\"]") &&
                  cssJoined.contains("grid-template-columns:none")
let jsFlattenOK = MsnPageCleaner.cleanupScript.contains("flattenWidths") &&
                  MsnPageCleaner.cleanupScript.contains("killPromo") &&
                  MsnPageCleaner.cleanupScript.contains("normalizeWidths")
let layoutOK = cssJoined.contains("[class*=\"mainSideContentLayout\"]")
               && cssJoined.contains("max-width:none !important; margin:0 !important; padding:0 8px")
               && !cssJoined.contains("max-width:1000px")
               && cssJoined.contains("bannerAds")
               && cardWidthOK && jsFlattenOK
cleanOK = cleanOK && layoutOK
print("[\(layoutOK ? "PASS" : "FAIL")] 全宽布局: 外层拆grid / 612·580px卡片强制全宽 / JS清inline宽度+推广卡 / bannerAds隐藏")
// 关键保护3：左侧"最新访问区"必须被隐藏
let leftHidden = cssJoined.contains("#leftStickyRail")
cleanOK = cleanOK && leftHidden
print("[\(leftHidden ? "PASS" : "FAIL")] 左侧最新访问区(#leftStickyRail)已隐藏")
let jsOK = MsnPageCleaner.cleanupScript.contains("getCookieConsentRequired") == false
           && MsnPageCleaner.cookieOverrideScript.contains("getCookieConsentRequired")
           && MsnPageCleaner.cleanupScript.contains("MutationObserver")
           && MsnPageCleaner.cleanupScript.contains("cmp-banner-sdk")
cleanOK = cleanOK && jsOK
print("[\(jsOK ? "PASS" : "FAIL")] 净化JS: 源头覆盖consent + 动态清理 + 无宽泛ad规则")
if !cleanOK { exit(14) }

// 4. 深浅主题双导出验证：同一批K线分别用 light/dark 调色板渲染
let tBars = BarAggregator.aggregate(bridge.klines["hk00700"] ?? [], period: .day)
for (name, pal) in [("light", ChartPalette.light), ("dark", ChartPalette.dark)] {
    let verts = ChartGeometry.candles(tBars, viewport: ChartViewport(), palette: pal)
    let url = outDir.appendingPathComponent("theme_\(name)_kline.png")
    let tri = try canvas.exportPNG(verts, width: 1000, height: 560,
                                   to: url, background: pal.background)
    print("[主题] \(name): \(tri)三角 → theme_\(name)_kline.png")
}

// 5. 新增自选股行情落地验证（用户加入 hk00883 / hk00668 / hk01818 / hk09992 场景）
for addedCode in ["hk00883", "hk00668", "hk01818", "hk09992"] {
    let q = bridge.quotes[addedCode]
    let bars = bridge.klines[addedCode] ?? []
    let mins = bridge.minutes[addedCode] ?? []
    let addedOK = q != nil && bars.count >= 30 && !mins.isEmpty
    // 分时末点与快照是不同时刻采样（快照可能停在更早的无成交时点），
    // 高波动股盘中偏离可达 2~4%，放宽到 5% 仅用于拦截空数据/日期错配。
    // 分时自身的新鲜度（跨日/TTL）已在 fetch_live.py 数据层保证。
    let drift = (q?.price ?? 0) > 0 ? abs((mins.last?.p ?? 0) - (q?.price ?? 0)) / (q?.price ?? 1) : 1
    let crossOK = mins.isEmpty || drift <= 0.05
    let pass = addedOK && crossOK
    print("[\(pass ? "PASS" : "FAIL")] 新增自选 \(addedCode) 行情落地 — "
        + "快照\(q?.price ?? 0) / K线\(bars.count)根 / 分时\(mins.count)点 / 交叉\(crossOK ? "OK" : "FAIL") 偏离\(String(format: "%.1f%%", drift * 100))")
    if !pass { exit(5) }
}

// 6. 合成兜底验证：构造一个「有K线、无quote」的 bridge，确认 displayQuote 能合成行情
// 通过 JSON 变形构造「有K线、无quote」的 bridge（Bridge 成员级 init 跨 module 不可见）
var syntheticJSON = try JSONSerialization.jsonObject(with: data) as! [String: Any]
if var q = syntheticJSON["quotes"] as? [String: Any] {
    q.removeValue(forKey: "hk00883")     // 模拟刚加入、快照还没拉到
    syntheticJSON["quotes"] = q
}
let syntheticData = try JSONSerialization.data(withJSONObject: syntheticJSON)
let tmpURL = outDir.appendingPathComponent("_synthetic_test_bridge.json")
try syntheticData.write(to: tmpURL)
let syntheticStore = BridgeStore(fileURL: tmpURL, defaults: UserDefaults(suiteName: "qt.smoke.synthetic")!)
let dq = syntheticStore.displayQuote("hk00883")
let synthOK = dq != nil && dq!.synthetic && dq!.quote.price > 0 && syntheticStore.hasData("hk00883")
print("[\(synthOK ? "PASS" : "FAIL")] 无快照合成兜底 — "
    + "合成价\(dq?.quote.price ?? 0) 标注\(dq?.synthetic ?? false) 日期\(dq?.asOf ?? "-")")
try? FileManager.default.removeItem(at: tmpURL)

// 7. 导出新增自选股的真实K线图 + 分时图，供目视确认图形存在
for code in ["hk00883", "hk00668", "hk01818"] {
    let bars = BarAggregator.aggregate(bridge.klines[code] ?? [], period: .day)
    let verts = ChartGeometry.candles(bars, viewport: ChartViewport(), palette: .light)
    let url = outDir.appendingPathComponent("added_\(code)_kline.png")
    let tri = try canvas.exportPNG(verts, width: 1000, height: 560,
                                   to: url, background: ChartPalette.light.background)
    let pts = bridge.minutes[code] ?? []
    let mv = ChartGeometry.minutes(pts, prevClose: bridge.quotes[code]?.prev_close ?? 0,
                                   viewport: ChartViewport(), palette: .light)
    let murl = outDir.appendingPathComponent("added_\(code)_minute.png")
    let mtri = try canvas.exportPNG(mv, width: 1000, height: 560,
                                    to: murl, background: ChartPalette.light.background)
    print("[导出] 新增自选 \(code): K线 \(tri)三角 / 分时 \(mtri)三角")
}

let m1 = MemoryProbe.sample()
print(String(format: "[mem] footprint %.1f→%.1f MB (Δ%.1f)",
             m0.footprintMB, m1.footprintMB, m1.footprintMB - m0.footprintMB))
print("[DONE] 实时链路验证通过，数据时间 \(f.string(from: Date()))")
// ==================== 8. 原生 Metal 热力图 Core 层验证（v2.35） ====================
print("")
print("=== 原生热力图 Core 验证 ===")

// 8a. 东财 41 级色阶完整性 + 红涨绿跌方向
let pal = HeatmapPalette.eastmoney
let palOK = pal.count == 41
    && pal[0].r > 0.8 && pal[0].g < 0.4 && pal[0].b < 0.4   // 最强涨=红 #f63538
    && pal[40].g > 0.7 && pal[40].r < 0.4                   // 最强跌=绿 #30cc5a
    && abs(pal[20].r - pal[20].g) < 0.1                     // 中间=灰紫 #414554
print("[\(palOK ? "PASS" : "FAIL")] 东财色阶41级 — 红#f63538→灰#414554→绿#30cc5a 方向\(palOK ? "正确" : "错误")")
if !palOK { exit(7) }

// 8b. 涨跌幅→色值映射：+10%偏红 / -10%偏绿 / 0灰
let cUp = HeatmapPalette.color(for: 10, range: 10)
let cDn = HeatmapPalette.color(for: -10, range: 10)
let cFlat = HeatmapPalette.color(for: 0, range: 10)
let mappingOK = cUp.r > cUp.g && cDn.g > cDn.r && abs(cFlat.r - cFlat.g) < 0.25
print("[\(mappingOK ? "PASS" : "FAIL")] 涨跌幅色映射 — +10%→(\(String(format:"%.2f",cUp.r)),\(String(format:"%.2f",cUp.g))) -10%→(\(String(format:"%.2f",cDn.r)),\(String(format:"%.2f",cDn.g)))")
if !mappingOK { exit(8) }

// 8c. clist 响应解析（用真实抓到的字段格式构造）
let sampleJSON = """
{"data":{"total":3,"diff":[
{"f12":"601398","f14":"工商银行","f3":3.3,"f20":3350218816637,"f100":"银行Ⅱ"},
{"f12":"000001","f14":"平安银行","f3":-1.2,"f20":300000000000,"f100":"银行Ⅱ"},
{"f12":"300750","f14":"宁德时代","f3":0,"f20":0,"f100":"电池"}
]}}
""".data(using: .utf8)!
let hmParsed = HeatmapParser.parse(sampleJSON)
let hmParseOK = hmParsed.count == 2 && hmParsed[0].name == "工商银行"
    && hmParsed[0].changePct == 3.3 && hmParsed[0].sector == "银行Ⅱ"
print("[\(hmParseOK ? "PASS" : "FAIL")] clist解析 — \(hmParsed.count)只(过滤掉市值0) 首=\(hmParsed.first?.name ?? "-")")
if !hmParseOK { exit(9) }

// 8d. treemap 布局：面积守恒 + 全覆盖 + 无重叠 + 行业分组
let tileStocks = [
    HeatmapStock(code:"600519",name:"贵州茅台",changePct:2,marketCap:2e12,sector:"白酒"),
    HeatmapStock(code:"000858",name:"五粮液",changePct:-1,marketCap:8e11,sector:"白酒"),
    HeatmapStock(code:"601318",name:"中国平安",changePct:0.5,marketCap:1e12,sector:"保险"),
    HeatmapStock(code:"000001",name:"平安银行",changePct:-3,marketCap:3e11,sector:"银行"),
]
let tiles = Treemap.layout(tileStocks)
let areaSum = tiles.reduce(0){ $0 + $1.rect.w * $1.rect.h }
let areaOK = tiles.count == 4 && abs(areaSum - 1.0) < 0.02
print("[\(areaOK ? "PASS" : "FAIL")] treemap布局 — \(tiles.count)块 面积和\(String(format:"%.4f",areaSum))(应≈1.0)")
if !areaOK { exit(10) }

// 8e. 命中测试：中心点能命中，空白点返回 nil
let centerTile = Treemap.hitTest(tiles, at: (0.02, 0.02))
let outsideTile = Treemap.hitTest(tiles, at: (1.5, 1.5))
let hitOK = centerTile != nil && outsideTile == nil
print("[\(hitOK ? "PASS" : "FAIL")] 命中测试 — 块内命中\(centerTile != nil) / 界外nil\(outsideTile == nil)")
if !hitOK { exit(11) }

// 8f. URL 构造 + 分组映射 + 去重
let urlA = HeatmapLoader.pageURL(.a, page: 1)
let urlOK = urlA?.host == "push2.eastmoney.com"
    && urlA?.absoluteString.contains("fid=f20") == true
    && urlA?.absoluteString.contains("pz=100") == true
    && HeatmapLink.market(for: .aShare) == .a
    && HeatmapLink.market(for: .hk) == .hk
    && HeatmapLink.market(for: .other) == nil
print("[\(urlOK ? "PASS" : "FAIL")] 接口URL+分组映射 — \(urlA?.absoluteString.prefix(48) ?? "-")…")
if !urlOK { exit(12) }

let dupes = [tileStocks[0], tileStocks[0], tileStocks[1]]
let deduped = HeatmapLoader.dedupe(dupes)
print("[\(deduped.count == 2 ? "PASS" : "FAIL")] 去重 — 3只→\(deduped.count)只")

// 8g. 真实数据端到端（可选：QT_LIVE_HEATMAP=1 时联网拉取，默认跳过以免 CI 依赖网络）
if ProcessInfo.processInfo.environment["QT_LIVE_HEATMAP"] == "1" {
    print("")
    print("=== 热力图真实数据端到端（联网）===")
    let t0 = Date()
    print("[LIVE] 测试URL: \(HeatmapLoader.pageURL(.a, page: 1)?.absoluteString ?? "nil")")
    if let snap = HeatmapLoader.shared.loadSync(.a, top: HeatmapLoader.displayTop(.a)) {
        let elapsed = Date().timeIntervalSince(t0)
        let sectors = Set(snap.stocks.map { $0.sector })
        let tiles = Treemap.layout(Array(snap.stocks.prefix(HeatmapLoader.displayTop(.a))))
        let area = tiles.reduce(0) { $0 + $1.rect.w * $1.rect.h }
        print("[LIVE] A股 \(snap.stocks.count)只 / 报告总数\(snap.reportedTotal) / 行业\(sectors.count) / 耗时\(String(format:"%.2f",elapsed))s")
        print("[LIVE] treemap \(tiles.count)块 面积和\(String(format:"%.4f",area)) / 缓存\(HeatmapLoader.shared.cached(.a)?.stocks.count ?? 0)只")
        let up = snap.stocks.filter { $0.changePct > 0 }.count
        let down = snap.stocks.filter { $0.changePct < 0 }.count
        print("[LIVE] 涨\(up) 跌\(down) 平\(snap.stocks.count - up - down) / 首=\(snap.stocks.first?.name ?? "-")")
        if let c = HeatmapLoader.shared.cached(.a) { _ = c }
    } else {
        print("[LIVE] FAIL 拉取失败")
    }
}

// 8h. 离屏渲染导出热力图 PNG（验证 Metal 管线 + 生成可视预览，不依赖网络）
if let hr = try? HeatmapMetalRenderer() {
    let demo = [
        HeatmapStock(code:"600519",name:"贵州茅台",changePct:3.2,marketCap:2.1e12,sector:"白酒"),
        HeatmapStock(code:"000858",name:"五粮液",changePct:-1.5,marketCap:8e11,sector:"白酒"),
        HeatmapStock(code:"601318",name:"中国平安",changePct:0.8,marketCap:1.1e12,sector:"保险"),
        HeatmapStock(code:"601398",name:"工商银行",changePct:-0.3,marketCap:2.0e12,sector:"银行"),
        HeatmapStock(code:"300750",name:"宁德时代",changePct:5.6,marketCap:9e11,sector:"电池"),
        HeatmapStock(code:"002594",name:"比亚迪",changePct:-2.4,marketCap:7e11,sector:"汽车"),
        HeatmapStock(code:"00700",name:"腾讯控股",changePct:1.9,marketCap:3.0e12,sector:"互联网"),
        HeatmapStock(code:"09988",name:"阿里巴巴",changePct:-0.9,marketCap:1.8e12,sector:"互联网"),
        HeatmapStock(code:"AAPL",name:"苹果",changePct:0.4,marketCap:2.5e12,sector:"科技"),
        HeatmapStock(code:"NVDA",name:"英伟达",changePct:-3.1,marketCap:3.2e12,sector:"科技"),
    ]
    let demoDetailed = Treemap.layoutDetailed(demo)
    let demoTiles = demoDetailed.tiles
    let pngURL = outDir.appendingPathComponent("heatmap_native_preview.png")
    let instances = (try? hr.exportPNG(tiles: demoTiles, groups: demoDetailed.groups,
                                       width: 1000, height: 640, to: pngURL)) ?? 0
    let fileOK = (try? Data(contentsOf: pngURL).count) ?? 0 > 5000
    print("[\(fileOK ? "PASS" : "FAIL")] Metal离屏渲染 — \(demoTiles.count)块 \(demoDetailed.groups.count)行业 \(instances)实例 → heatmap_native_preview.png")
    if !fileOK { exit(13) }
} else {
    print("[FAIL] Metal 渲染器初始化失败")
    exit(13)
}

// ==================== 9. v2.36 数据源切换 + 大字体中文名 验证 ====================
print("")
print("=== v2.36 数据源/中文名验证 ===")

// 9a. 并发已调低到 4
let concOK = HeatmapLoader.maxConcurrency == 4
print("[\(concOK ? "PASS" : "FAIL")] 页并发上限=4 — 实际 \(HeatmapLoader.maxConcurrency)")
if !concOK { exit(14) }

// 9b. 新浪 A股解析（mktcap 万元 → 元 ×1e4；代码前缀兜底行业）
let sinaA = """
[{"code":"601398","name":"工商银行","changepercent":3.3,"mktcap":335021881.66},
{"code":"000001","name":"平安银行","changepercent":-1.2,"mktcap":30000000},
{"code":"300750","name":"宁德时代","changepercent":0,"mktcap":0}]
""".data(using: .utf8)!
let sinaAParsed = SinaParser.parse(sinaA, market: .a)
let sinaAOK = sinaAParsed.count == 2
    && sinaAParsed[0].name == "工商银行"
    && abs(sinaAParsed[0].marketCap - 335021881.66e4) < 1
    && sinaAParsed[0].sector == "沪市主板"
    && sinaAParsed[1].sector == "深市主板"
print("[\(sinaAOK ? "PASS" : "FAIL")] 新浪A股解析 — \(sinaAParsed.count)只(过滤市值0) 首=\(sinaAParsed.first?.name ?? "-") 行业=\(sinaAParsed.first?.sector ?? "-") 市值元=\(String(format:"%.3e", sinaAParsed.first?.marketCap ?? 0))")
if !sinaAOK { exit(15) }

// 9c. 新浪港股解析（market_value=0 时用 amount 作权重）
let sinaHK = """
[{"symbol":"00700","name":"腾讯控股","changepercent":1.9,"market_value":0,"amount":14089992865},
{"symbol":"00001","name":"长和","changepercent":-1.5,"market_value":0,"amount":0}]
""".data(using: .utf8)!
let hkParsed = SinaParser.parse(sinaHK, market: .hk)
let hkOK = hkParsed.count == 1 && hkParsed[0].name == "腾讯控股"
    && hkParsed[0].marketCap == 14089992865 && hkParsed[0].code == "00700"
print("[\(hkOK ? "PASS" : "FAIL")] 新浪港股解析 — \(hkParsed.count)只(成交额权重) 首=\(hkParsed.first?.name ?? "-")")
if !hkOK { exit(16) }

// 9d. 新浪美股 JSONP 解析（cname 中文名 / chg 涨跌幅 / mktcap 美元 / category 行业）
let sinaUS = """
/*x*/var _USCategory=({"count":"2","data":[{"symbol":"AAPL","cname":"苹果公司","name":"Apple Inc","chg":"-1.90","mktcap":"4982285902420","category":"科技"},{"symbol":"ZERO","cname":"零","chg":"0","mktcap":"0","category":""}]});
""".data(using: .utf8)!
let usParsed = SinaParser.parseUSJSONP(sinaUS)
let usOK = usParsed.count == 1 && usParsed[0].name == "苹果公司"
    && usParsed[0].changePct == -1.90 && usParsed[0].sector == "科技"
print("[\(usOK ? "PASS" : "FAIL")] 新浪美股JSONP解析 — \(usParsed.count)只 首=\(usParsed.first?.name ?? "-") 行业=\(usParsed.first?.sector ?? "-")")
if !usOK { exit(17) }

// 9e. 新浪三市场 URL 构造
let sinaUrlA = HeatmapLoader.sinaURL(.a, page: 1)?.absoluteString ?? ""
let sinaUrlHK = HeatmapLoader.sinaURL(.hk, page: 1)?.absoluteString ?? ""
let sinaUrlUS = HeatmapLoader.sinaURL(.us, page: 1)?.absoluteString ?? ""
let urlsOK = sinaUrlA.contains("getHQNodeData") && sinaUrlA.contains("node=hs_a")
    && sinaUrlHK.contains("getHKStockData") && sinaUrlHK.contains("qbgg_hk")
    && sinaUrlUS.contains("US_CategoryService.getList")
print("[\(urlsOK ? "PASS" : "FAIL")] 新浪三市场URL — A:\(sinaUrlA.contains("hs_a")) 港:\(sinaUrlHK.contains("qbgg_hk")) 美:\(sinaUrlUS.contains("getList"))")
if !urlsOK { exit(18) }

// 9f. 中文字形图集：prepareGlyphs 后代码+中文名都能取到 UV，且字号已调大
if let hr2 = try? HeatmapMetalRenderer() {
    let cnStocks = [HeatmapStock(code:"600519",name:"贵州茅台",changePct:2,marketCap:1e12,sector:"白酒"),
                    HeatmapStock(code:"00700",name:"腾讯控股",changePct:-1,marketCap:9e11,sector:"互联网")]
    let cnTiles = Treemap.layout(cnStocks)
    hr2.prepareGlyphs(for: cnTiles)
    let glyphs = hr2.glyphInstances(for: cnTiles, viewSize: CGSize(width: 900, height: 600))
    let hasGlyphs = !glyphs.isEmpty
    let fontOK = hr2.labelFontSize >= 19 && hr2.nameFontSize >= 15
    print("[\(hasGlyphs && fontOK ? "PASS" : "FAIL")] 中文图集+大字体 — \(glyphs.count)字形 代码字号\(hr2.labelFontSize) 名字号\(hr2.nameFontSize)")
    if !(hasGlyphs && fontOK) { exit(19) }
} else {
    print("[FAIL] 中文图集渲染器初始化失败"); exit(19)
}

// ==================== 10. v2.37 TradingView 备源 + 行业聚类 + hover 加粗框 ====================
print("")
print("=== v2.37 TradingView备源/行业聚类/悬停框验证 ===")

// 10a. TradingView scanner 解析（列式 d 数组，description 中文名，sector 业务类型）
let tvJSON = """
{"totalCount":3,"data":[
{"s":"NASDAQ:AAPL","d":["AAPL","苹果",1.25,3.2e12,"电子技术","消费电子"]},
{"s":"NASDAQ:MSFT","d":["MSFT","微软",-0.8,2.9e12,"技术服务","软件"]},
{"s":"HKEX:00700","d":["00700","",2.1,3.0e12,"","互联网"]}
]}
""".data(using: .utf8)!
let tvParsed = TradingViewParser.parse(tvJSON)
let tvOK = tvParsed.count == 3
    && tvParsed[0].name == "苹果" && tvParsed[0].code == "AAPL"
    && tvParsed[0].changePct == 1.25 && tvParsed[0].sector == "电子技术"
    && tvParsed[1].changePct == -0.8
    && tvParsed[2].name == "00700" && tvParsed[2].sector == "互联网"  // description空→ticker, sector空→industry
print("[\(tvOK ? "PASS" : "FAIL")] TradingView列式解析 — \(tvParsed.count)只 首=\(tvParsed.first?.name ?? "-")/业务=\(tvParsed.first?.sector ?? "-")")
if !tvOK { exit(20) }

// 10b. TradingView 请求构造：POST + zh_CN + columns 顺序 + range
let tvReq = HeatmapLoader.tradingViewRequest(.us, top: 500)
let tvReqBody = tvReq.flatMap { String(data: $0.httpBody ?? Data(), encoding: .utf8) } ?? ""
let tvReqOK = tvReq?.url?.host == "scanner.tradingview.com"
    && tvReq?.url?.path.contains("/america/scan") == true
    && tvReq?.httpMethod == "POST"
    && tvReqBody.contains("zh_CN") && tvReqBody.contains("market_cap_basic")
    && tvReqBody.contains("range") && tvReqBody.contains("sector")
print("[\(tvReqOK ? "PASS" : "FAIL")] TradingView请求 — POST \(tvReq?.url?.path ?? "-") zh_CN+行业列")
if !tvReqOK { exit(21) }

// 10c. 三市场映射 + 显示数量收敛（不再是 1500）
let tvMktsOK = HeatmapLoader.tradingViewMarket(.a) == "china"
    && HeatmapLoader.tradingViewMarket(.hk) == "hongkong"
    && HeatmapLoader.tradingViewMarket(.us) == "america"
let topsOK = HeatmapLoader.displayTop(.a) == 600
    && HeatmapLoader.displayTop(.hk) == 400
    && HeatmapLoader.displayTop(.us) == 500
    && HeatmapLoader.displayTop(.a) < 1500
print("[\(tvMktsOK && topsOK ? "PASS" : "FAIL")] 市场映射+数量收敛 — china/hongkong/america · A\(HeatmapLoader.displayTop(.a))/港\(HeatmapLoader.displayTop(.hk))/美\(HeatmapLoader.displayTop(.us))")
if !(tvMktsOK && topsOK) { exit(22) }

// 10d. 行业聚类布局：group 数=行业数，行业块覆盖全画布，大行业优先
let detailed = Treemap.layoutDetailed(tileStocks)
let groupArea = detailed.groups.reduce(0) { $0 + $1.rect.w * $1.rect.h }
let sectorGroupOK = detailed.groups.count == 3   // 白酒/保险/银行
    && abs(groupArea - 1.0) < 0.02
    && (detailed.groups.first?.sector == "白酒")   // 白酒组总市值 2.8e12 最大 → 排首位
    && detailed.groups.first?.count == 2
print("[\(sectorGroupOK ? "PASS" : "FAIL")] 行业聚类 — \(detailed.groups.count)板块 面积和\(String(format:"%.4f",groupArea)) 首位=\(detailed.groups.first?.sector ?? "-")")
if !sectorGroupOK { exit(23) }

// 10e. hover 双层加粗框：无hover=底色块数，有hover=+2描边实例
if let hr3 = try? HeatmapMetalRenderer() {
    let sz = CGSize(width: 1000, height: 640)
    let base = hr3.rectInstances(for: tiles, viewSize: sz)
    let hovered = hr3.rectInstances(for: tiles, hovered: tiles[0], viewSize: sz)
    let hoverOK = hovered.count == base.count + 2   // 外层+内层两条描边
    print("[\(hoverOK ? "PASS" : "FAIL")] hover双层加粗框 — 基础\(base.count)实例 +hover\(hovered.count)实例(+2)")
    if !hoverOK { exit(24) }
    // 10f. 行业标签实例（条+字）在足够大的块上生成
    hr3.prepareGlyphs(for: tiles)
    let labels = hr3.groupLabelInstances(for: detailed.groups, viewSize: sz)
    let borders = hr3.groupBorderInstances(for: detailed.groups, viewSize: sz)
    let labelOK = !labels.bars.isEmpty && !labels.glyphs.isEmpty && borders.count == detailed.groups.count
    print("[\(labelOK ? "PASS" : "FAIL")] 行业标签+分隔 — \(labels.bars.count)条 \(labels.glyphs.count)字 \(borders.count)边框")
    if !labelOK { exit(25) }
    // 10g. v2.44 行业标签字号 + 垂直居中几何：用单个足够大的 group 精确验证。
    // 默认字号 19（加大两号）；条高 = fs+2*padY = 19+10=29px；
    // 文字 quad 顶边距条顶 = padY(5px)、底边距条底 = padY(5px) → 上下留白相等=居中。
    let oneGroup = [HeatmapGroup(sector: "金融", rect: HMRect(0.05, 0.05, 0.6, 0.5),
                                 totalCap: 1e12, count: 120)]
    let g1 = hr3.groupLabelInstances(for: oneGroup, viewSize: sz)
    let fsLabel: Float = 19, padYLabel: Float = 5
    let barHPx = fsLabel + padYLabel * 2
    let fontSizeOK = g1.bars.count == 1 && !g1.glyphs.isEmpty
        && abs(g1.bars[0].size.y - barHPx / Float(sz.height) * 2) < 0.0001
    let barTop = g1.bars[0].origin.y + g1.bars[0].size.y   // 条顶 NDC
    let barBottom = g1.bars[0].origin.y                    // 条底 NDC
    let glyph = g1.glyphs[0]
    let glyphTop = glyph.origin.y + glyph.size.y
    let glyphBottom = glyph.origin.y
    let padTopPx = (barTop - glyphTop) / 2 * Float(sz.height)   // NDC→px
    let padBottomPx = (glyphBottom - barBottom) / 2 * Float(sz.height)
    let centered = abs(padTopPx - padYLabel) < 0.1 && abs(padBottomPx - padYLabel) < 0.1
    let labelGeomOK = fontSizeOK && centered
    print("[\(labelGeomOK ? "PASS" : "FAIL")] 行业标签字号19+居中 — 条高\(barHPx)px 上下留白\(String(format: "%.1f", padTopPx))/\(String(format: "%.1f", padBottomPx))px")
    if !labelGeomOK { exit(26) }
    // 10h. v2.45 hover 行业高亮：白酒组 2 只 → 每只「提亮+描边」2 实例 = 4；未知行业返回 0。
    let sectorHL = hr3.sectorHighlightInstances(for: detailed.tiles, sector: "白酒", viewSize: sz)
    let noHL = hr3.sectorHighlightInstances(for: detailed.tiles, sector: "不存在", viewSize: sz)
    let oneGroupLabels = hr3.groupLabelInstances(for: [detailed.groups[0]], viewSize: sz)
    let sectorHLOK = sectorHL.count == 4 && noHL.isEmpty
        && !oneGroupLabels.bars.isEmpty && !oneGroupLabels.glyphs.isEmpty
    print("[\(sectorHLOK ? "PASS" : "FAIL")] hover行业高亮 — 白酒2只→\(sectorHL.count)实例 未知行业\(noHL.count)实例 单行业标签\(oneGroupLabels.bars.count)条")
    if !sectorHLOK { exit(27) }
} else {
    print("[FAIL] 渲染器(hover框)初始化失败"); exit(24)
}

// ==================== 11. v2.38 数据源切换开关 ====================
print("")
print("=== v2.38 数据源切换验证 ===")

// 11a. Source 循环顺序 TV→新浪→东财→TV
let srcCycleOK = HeatmapLoader.Source.tradingview.next() == .sina
    && HeatmapLoader.Source.sina.next() == .eastmoney
    && HeatmapLoader.Source.eastmoney.next() == .tradingview
let srcLabelsOK = HeatmapLoader.Source.tradingview.label == "TradingView"
    && HeatmapLoader.Source.sina.label == "新浪财经"
    && HeatmapLoader.Source.eastmoney.label == "东方财富"
print("[\(srcCycleOK && srcLabelsOK ? "PASS" : "FAIL")] 数据源循环+标签 — TV→新浪→东财→TV, 默认=\(HeatmapLoader.defaultSource.label)")
if !(srcCycleOK && srcLabelsOK) { exit(26) }

// 11b. 降级顺序：指定源优先，其余按枚举顺序补齐
let fbTV = HeatmapLoader.Source.tradingview.fallbackOrder
let fbSina = HeatmapLoader.Source.sina.fallbackOrder
let fbOK = fbTV == [.tradingview, .sina, .eastmoney]
    && fbSina == [.sina, .tradingview, .eastmoney]
    && fbTV.count == 3 && Set(fbTV) == Set(HeatmapLoader.Source.allCases)
print("[\(fbOK ? "PASS" : "FAIL")] 指定源降级顺序 — TV优先\(fbTV.map{$0.rawValue}) / 新浪优先\(fbSina.map{$0.rawValue})")
if !fbOK { exit(27) }

// 11c. 按源分缓存文件名（互不覆盖）
let cacheTV = HeatmapLoader.shared.cacheURL(.a, source: .tradingview).lastPathComponent
let cacheSina = HeatmapLoader.shared.cacheURL(.a, source: .sina).lastPathComponent
let cacheLegacy = HeatmapLoader.shared.cacheURL(.a).lastPathComponent
let cacheOK = cacheTV == "heatmap_a_tradingview.json"
    && cacheSina == "heatmap_a_sina.json"
    && cacheLegacy == "heatmap_a.json"
    && cacheTV != cacheSina
print("[\(cacheOK ? "PASS" : "FAIL")] 按源分缓存 — \(cacheTV) / \(cacheSina) / 旧版\(cacheLegacy)")
if !cacheOK { exit(28) }

// 11d. Snapshot 记录实际数据源（含旧缓存 nil 兼容）
let snapWithSrc = HeatmapSnapshot(market: "a", stocks: tileStocks,
                                  updatedAt: 0, reportedTotal: 4, source: "sina")
let snapLegacy = HeatmapSnapshot(market: "a", stocks: tileStocks,
                                 updatedAt: 0, reportedTotal: 4)
let snapSrcOK = snapWithSrc.source == "sina" && snapLegacy.source == nil
print("[\(snapSrcOK ? "PASS" : "FAIL")] Snapshot数据源字段 — 新=\(snapWithSrc.source ?? "-") 旧缓存=\(snapLegacy.source ?? "nil")")
if !snapSrcOK { exit(29) }

// MARK: - 12. v2.39 新闻原生排版引擎（Core 纯字符串逻辑）
let newsHTML = """
<!doctype html><html><head><title>测试</title></head><body>
<h1>某公司重大公告</h1>
<div class="meta">格隆汇 11:20</div>
<article><div class="news-text"><p data-v-9fe70dae="">正文第一段落<!----></p><p>第二段落<span class="news-stock">腾讯(00700)</span>上涨。</p></div></article>
</body></html>
"""
let newsParsed = NewsHTMLComposer.parts(from: newsHTML)
let newsParseOK = newsParsed?.title == "某公司重大公告"
    && newsParsed?.desc == "格隆汇 11:20"
    && (newsParsed?.body.contains("正文第一段落") ?? false)
    && (newsParsed?.body.contains("腾讯(00700)") ?? false)
print("[\(newsParseOK ? "PASS" : "FAIL")] 新闻快照解析 — title=\(newsParsed?.title ?? "-") desc=\(newsParsed?.desc ?? "-")")
if !newsParseOK { exit(30) }

// 清洗：去 Vue data-v 属性
let dirtyBody = "<p data-v-9fe70dae=\"\" class=\"x\">正文</p>"
let cleanBody = NewsHTMLComposer.sanitize(dirtyBody)
let sanitizeOK = !cleanBody.contains("data-v-") && cleanBody.contains("正文")
print("[\(sanitizeOK ? "PASS" : "FAIL")] 新闻HTML清洗 — \(cleanBody)")
if !sanitizeOK { exit(31) }

// 排版：字号倍率生效 + 深浅色 + 无 media query（TextKit 不支持）
let composedLight = NewsHTMLComposer.compose(title: "标题", desc: "来源 10:00",
                                             bodyHTML: "<p>正文</p>", scale: 1.0, dark: false)
let composedBig = NewsHTMLComposer.compose(title: "标题", desc: "来源 10:00",
                                           bodyHTML: "<p>正文</p>", scale: 1.25, dark: true)
let newsLayoutOK = composedLight.contains("font-size:20px")   // v2.40 正文 20
    && composedLight.contains("font-size:27px")               // 标题 27
    && composedLight.contains("font-size:16px")               // meta 16
    && composedBig.contains("font-size:25px")                 // ×1.25 正文 25
    && composedBig.contains("font-size:34px")                 // ×1.25 标题 34
    && composedBig.contains("#14171c")                        // 深色背景
    && composedLight.contains("#ffffff")                      // 浅色背景
    && !composedLight.contains("prefers-color-scheme")
    && !composedLight.contains("data-v-")
print("[\(newsLayoutOK ? "PASS" : "FAIL")] 新闻字号 — v2.40各加大两号 20/27/16 + 倍率")
if !newsLayoutOK { exit(32) }

// 12e. Apple 排版规范：行距/字距/角色判定（v2.40 新增）
let leadingOK = NewsTypography.leading(.body) == 1.50
    && NewsTypography.leading(.title) == 1.30
    && NewsTypography.leading(.meta) == 1.40
let trackingOK = NewsTypography.tracking(.title) < 0        // 大字收紧
    && NewsTypography.tracking(.meta) > 0                   // 小字放松
let roleOK = NewsTypography.role(fontSize: 27, scale: 1.0) == .title
    && NewsTypography.role(fontSize: 20, scale: 1.0) == .body
    && NewsTypography.role(fontSize: 16, scale: 1.0) == .meta
let appleTypeOK = leadingOK && trackingOK && roleOK
    && composedLight.contains("line-height:1.5")            // 正文行距写进 CSS
    && composedLight.contains("letter-spacing:-0.1px")      // 正文tracking写进 CSS
print("[\(appleTypeOK ? "PASS" : "FAIL")] Apple排版规范 — 行距1.5/1.3/1.4 字距大收小放 角色判定")
if !appleTypeOK { exit(34) }

// 12d. 文章缺少 article 标签时安全返回 nil（不崩）
let brokenParts = NewsHTMLComposer.parts(from: "<html>no article</html>")
let brokenOK = brokenParts == nil
print("[\(brokenOK ? "PASS" : "FAIL")] 新闻解析容错 — 无article返回nil")
if !brokenOK { exit(33) }

// MARK: - v2.41 市场新闻（MSN Feed + Document API）
// 13a. Feed URL 构造：市场财经 feed 关键参数齐全
let mnFeed = MarketNews.feedURL()?.absoluteString ?? ""
let mnFeedOK = mnFeed.contains("Feed/me") && mnFeed.contains("finance-data-feeds")
    && mnFeed.contains("finance_stock") && mnFeed.contains("apikey=")
    && mnFeed.contains("$top=30")
print("[\(mnFeedOK ? "PASS" : "FAIL")] 市场新闻Feed URL — \(mnFeedOK ? "finance-data-feeds/finance_stock" : "缺失关键参数")")
if !mnFeedOK { exit(35) }

// 13b. Feed 解析：过滤 slideshow、去重、上限20、字段映射
let mnFeedJSON = """
{"subCards":[
 {"id":"A1","type":"article","title":"市场新闻一","url":"https://www.msn.cn/zh-cn/money/ar-A1","publishedDateTime":"2026-11-21T07:26:02Z","provider":{"name":"财联社"}},
 {"id":"A2","type":"slideshow","title":"图集不该进列表","url":"https://www.msn.cn/zh-cn/money/ss-A2","publishedDateTime":"2026-11-21T08:00:00Z","provider":{"name":"图虫"}},
 {"id":"A1","type":"article","title":"重复项","url":"https://www.msn.cn/zh-cn/money/ar-A1","publishedDateTime":"2026-11-21T07:26:02Z","provider":{"name":"财联社"}},
 {"id":"A3","type":"article","title":"市场新闻三","url":"https://www.msn.cn/zh-cn/money/ar-A3","publishedDateTime":"2026-11-21T09:30:00Z","provider":{"name":"证券时报"}}
]}
"""
let mnItems = MarketNews.parseFeed(mnFeedJSON.data(using: .utf8)!)
let mnParseOK = mnItems.count == 2
    && mnItems[0].id == "A1" && mnItems[0].src == "财联社"
    && mnItems[0].time == "11-21 07:26"
    && !mnItems.contains { $0.title.contains("图集") }      // slideshow 已过滤
    && !mnItems.contains { $0.title == "重复项" }            // 去重
print("[\(mnParseOK ? "PASS" : "FAIL")] 市场新闻Feed解析 — \(mnItems.count)条 过滤图集/去重/时间格式")
if !mnParseOK { exit(36) }

// 13c. 数量上限 20：构造 25 条 article
let manyCards = (1...25).map { "{\"id\":\"B\($0)\",\"type\":\"article\",\"title\":\"t\($0)\",\"url\":\"https://www.msn.cn/zh-cn/money/ar-B\($0)\",\"publishedDateTime\":\"2026-11-21T07:00:00Z\",\"provider\":{\"name\":\"src\"}}" }.joined(separator: ",")
let manyItems = MarketNews.parseFeed("{\"subCards\":[\(manyCards)]}".data(using: .utf8)!)
let mnCapOK = manyItems.count == MarketNews.maxItems && MarketNews.maxItems == 20
print("[\(mnCapOK ? "PASS" : "FAIL")] 市场新闻数量上限 — \(manyItems.count)/20")
if !mnCapOK { exit(37) }

// 13d. Document API：URL/id 提取/正文解析/空正文容错
let mnDocURL = MarketNews.documentURL(id: "AA2hTHeB")?.absoluteString ?? ""
let mnAID = MarketNews.articleID(from: URL(string: "https://www.msn.cn/zh-cn/money/经济/xxx/ar-AA2hTHeB")!)
let mnIsMarket = MarketNews.isMarketArticle(URL(string: "https://www.msn.cn/zh-cn/money/经济/xxx/ar-AA2hTHeB")!)
let mnDocOK = mnDocURL.contains("/Document/AA2hTHeB") && mnAID == "AA2hTHeB" && mnIsMarket
print("[\(mnDocOK ? "PASS" : "FAIL")] 市场新闻Document路由 — id=\(mnAID ?? "-") isMarket=\(mnIsMarket)")
if !mnDocOK { exit(38) }

let mnDocJSON = "{\"title\":\"测试标题\",\"body\":\"<p>第一段</p><p>第二段<img src=x /></p>\"}".data(using: .utf8)!
let mnDoc = MarketNews.parseDocument(mnDocJSON)
let mnEmptyDoc = MarketNews.parseDocument("{\"body\":\"\"}".data(using: .utf8)!)
let mnDocParseOK = mnDoc?.title == "测试标题" && mnDoc?.body.contains("<p>第一段</p>") == true
    && mnEmptyDoc == nil
print("[\(mnDocParseOK ? "PASS" : "FAIL")] 市场新闻正文解析 — 有body成功/空body返回nil")
if !mnDocParseOK { exit(39) }

// 13e. 快照生成：结构与 NewsHTMLComposer.parts 兼容 + >200字符 + 去图片占位
let mnSnap = MarketNews.snapshotHTML(title: "市场标题", source: "财联社", time: "11-21 07:26", bodyHTML: "<p>正文字段</p><img data-reference=\"image\" />")
let mnParts = NewsHTMLComposer.parts(from: mnSnap)
let mnSnapOK = mnParts?.title == "市场标题"
    && (mnParts?.desc.contains("财联社") ?? false)
    && (mnParts?.body.contains("<p>正文字段</p>") ?? false)
    && !(mnParts?.body.contains("<img") ?? true)             // 图片占位已清洗
    && mnSnap.count > 200                                     // 过缓存门槛
print("[\(mnSnapOK ? "PASS" : "FAIL")] 市场新闻快照 — 排版兼容/\(mnSnap.count)字符/去图片")
if !mnSnapOK { exit(40) }

// MARK: - v2.42 热力图中文化 + 港股双柜台去重
// 14a. 中文名映射：A股/港股命中中文，美股不覆盖
let cnA = HeatmapChineseNames.name(for: "600519", market: .a)      // 贵州茅台
let cnA2 = HeatmapChineseNames.name(for: "601398", market: .a)     // 工商银行
let cnHK = HeatmapChineseNames.name(for: "700", market: .hk)       // 腾讯控股
let cnHKzero = HeatmapChineseNames.name(for: "00700", market: .hk) // 前导零兼容
let cnUS = HeatmapChineseNames.name(for: "AAPL", market: .us)      // 美股应 nil
let cnNameOK = cnA == "贵州茅台" && cnA2 == "工商银行"
    && (cnHK?.contains("腾讯") ?? false) && cnHK == cnHKzero && cnUS == nil
print("[\(cnNameOK ? "PASS" : "FAIL")] 中文名映射 — A股\(cnA ?? "-")/\(cnA2 ?? "-") 港股\(cnHK ?? "-") 美股nil=\(cnUS == nil)")
if !cnNameOK { exit(41) }

// 14b. 行业英译中
let secOK = HeatmapChineseNames.translateSector("Finance") == "金融"
    && HeatmapChineseNames.translateSector("Electronic Technology") == "电子科技"
    && HeatmapChineseNames.translateSector("Technology Services") == "科技服务"
    && HeatmapChineseNames.translateSector("已中文") == "已中文"     // 幂等（新浪源）
    && HeatmapChineseNames.translateSector("Unknown Sector X") == "Unknown Sector X"
print("[\(secOK ? "PASS" : "FAIL")] 行业英译中 — Finance=金融 / 幂等 / 未知回退")
if !secOK { exit(42) }

// 14c. 港股双柜台去重：8xxxx 人民币柜台在港币柜台存在时被丢弃
let dualStocks = [
    HeatmapStock(code: "80700", name: "Tencent RMB", changePct: 1, marketCap: 3e12, sector: "Tech"),
    HeatmapStock(code: "700", name: "Tencent", changePct: 1, marketCap: 3e12, sector: "Tech"),
    HeatmapStock(code: "9988", name: "Alibaba", changePct: 1, marketCap: 2e12, sector: "Retail"),
    HeatmapStock(code: "1299", name: "AIA", changePct: 1, marketCap: 8e11, sector: "Finance"),
]
let hkDeduped = HeatmapChineseNames.filterDualCounter(dualStocks)
let dualOK = hkDeduped.count == 3 && !hkDeduped.contains { $0.code == "80700" }
    && hkDeduped.contains { $0.code == "700" }
print("[\(dualOK ? "PASS" : "FAIL")] 港股双柜台去重 — 4只→\(hkDeduped.count)只 丢弃80700保留700")
if !dualOK { exit(43) }

// 14d. 综合 localize：A股英文名→中文 + 行业翻译；美股保留英文
let tvA = [
    HeatmapStock(code: "600519", name: "Kweichow Moutai Co Ltd", changePct: 3.2, marketCap: 1.8e12, sector: "Consumer Non-Durables"),
    HeatmapStock(code: "601398", name: "Industrial and Commercial Bank", changePct: -0.3, marketCap: 3e12, sector: "Finance"),
]
let locA = HeatmapChineseNames.localize(tvA, market: .a)
let locUS = HeatmapChineseNames.localize([
    HeatmapStock(code: "AAPL", name: "Apple Inc.", changePct: 0.4, marketCap: 5e12, sector: "Electronic Technology")
], market: .us)
let locAOK = locA.first { $0.code == "600519" }?.name == "贵州茅台"
    && locA.first { $0.code == "600519" }?.sector == "非耐用消费品"
    && locA.first { $0.code == "601398" }?.name == "工商银行"
let locUSOK = locUS.first?.name == "Apple Inc." && locUS.first?.sector == "电子科技"
print("[\(locAOK && locUSOK ? "PASS" : "FAIL")] 综合本地化 — A股中文名/行业 美股保留英文名")
if !(locAOK && locUSOK) { exit(44) }

// 14e. 新股名称自学习：代码规范化 / 新浪批量解析 / 运行时学习命中（不写盘）
let nlsNormA = HeatmapNameLearner.normalizedKey("600519", market: .a)
let nlsNormHK = HeatmapNameLearner.normalizedKey("700", market: .hk)
let nlsNormHK5 = HeatmapNameLearner.normalizedKey("00700", market: .hk)
let nlsSymA = HeatmapNameLearner.sinaSymbol("600519", market: .a)
let nlsSymHK = HeatmapNameLearner.sinaSymbol("700", market: .hk)
let nlsNormOK = nlsNormA == "600519" && nlsNormHK == "00700" && nlsNormHK5 == nlsNormHK
    && nlsSymA == "sh600519" && nlsSymHK == "hk00700"
// 港股新浪首字段是英文名、第二字段才是中文名（实测 TENCENT,腾讯控股,...）
let nlsSample = "var hq_str_sh600519=\"新股股份,10.00,11.00\";\nvar hq_str_hk00700=\"NEWCO,新股港股,20.00,21.00\";"
let nlsParsedA = HeatmapNameLearner.parseSinaQuotes(nlsSample, market: .a)
let nlsParsedHK = HeatmapNameLearner.parseSinaQuotes(nlsSample, market: .hk)
let nlsParseOK = nlsParsedA["600519"] == "新股股份" && nlsParsedHK["00700"] == "新股港股"
HeatmapNameLearner.learn(code: "603999", name: "测试新股", market: .a, persist: false)
let nlsLearnOK = HeatmapNameLearner.name(for: "603999", market: .a) == "测试新股"
    && HeatmapChineseNames.name(for: "603999", market: .a) == "测试新股"
let nlsOK = nlsNormOK && nlsParseOK && nlsLearnOK
print("[\(nlsOK ? "PASS" : "FAIL")] 新股名称自学习 — 规范化/新浪批量解析/学习命中")
if !nlsOK { exit(45) }

// v2.46 点击跳转全类别核验：热力图点击复用自选股右键「MSN 财经」入口。
// (1) 各市场代码 → 带前缀 key（MSN 与腾讯兜底共用）。
let v246Cases: [(String, HeatmapMarket, String)] = [
    ("601318", .a, "sh601318"),   // 沪市主板 中国平安
    ("600519", .a, "sh600519"),   // 沪市主板 贵州茅台
    ("900901", .a, "sh900901"),   // 沪市 B 股
    ("000001", .a, "sz000001"),   // 深市主板 平安银行（与 sh000001 上证指数区分）
    ("002594", .a, "sz002594"),   // 深市主板 比亚迪
    ("300750", .a, "sz300750"),   // 创业板 宁德时代
    ("200011", .a, "sz200011"),   // 深市 B 股
    ("430047", .a, "bj430047"),   // 北交所 4 开头
    ("830799", .a, "bj830799"),   // 北交所 8 开头
    ("920819", .a, "bj920819"),   // 北交所 9 开头（新代码段）
    ("00700",  .hk, "hk00700"),   // 港股补零
    ("700",    .hk, "hk00700"),   // 港股短码
    ("3690",   .hk, "hk03690"),   // 港股 4 位
    ("AAPL",   .us, "usAAPL"),    // 美股
    ("AAPL.OQ",.us, "usAAPL"),    // 交易所后缀剥离
    ("BRK.B",  .us, "usBRK.B"),   // share class 必须保留，不能被当成后缀剥掉
]
var v246SymbolOK = true
for (raw, mkt, expected) in v246Cases {
    let got = HeatmapStockLink.symbol(for: raw, market: mkt)
    if got != expected {
        print("  [mismatch] \(raw)@\(mkt.rawValue) → \(got)，期望 \(expected)")
        v246SymbolOK = false
    }
}
// (2) 腾讯兜底 URL（用户示例必须逐字一致）
let v246QQOK = HeatmapStockLink.url(for: "601318", market: .a)?.absoluteString
    == "https://qqmac.gu.qq.com/#/s/?id=sh601318"
// (3) 北交所 MSN 无覆盖 → 必须走腾讯兜底，不能点击无反应
let v246BJOK = !HeatmapStockLink.msnSupported("bj430047")
    && HeatmapStockLink.msnSupported("sh601318")
    && HeatmapStockLink.msnSupported("hk00700")
    && HeatmapStockLink.msnSupported("usAAPL")
    && HeatmapStockLink.url(for: "430047", market: .a)?.absoluteString
        == "https://qqmac.gu.qq.com/#/s/?id=bj430047"
// (4) 真实 autosuggest 样本（curl 实测）离线回归：交易所号区分指数/股票、港股去前导零。
func v246Sample(_ rows: [[String: String]]) -> Data {
    // MSN 真实响应里 stocks[] 每个元素是「JSON 字符串」而非对象：
    //   {"data":{"stocks":["{\"RT00S\":\"601318\",...}", ...]}}
    // 所以内层对象要写成带反斜杠转义的字符序列，外层再用引号包成 JSON 字符串。
    let inner = rows.map { r in
        "{\\\"RT00S\\\":\\\"\(r["s"]!)\\\",\\\"RT0EC\\\":\\\"\(r["c"]!)\\\","
            + "\\\"RT00E\\\":\\\"\(r["e"]!)\\\",\\\"OS010\\\":\\\"\(r["k"]!)\\\","
            + "\\\"SecId\\\":\\\"\(r["id"]!)\\\"}"
    }
    let arr = inner.map { "\"\($0)\"" }.joined(separator: ",")
    return "{\"data\":{\"stocks\":[\(arr)]}}".data(using: .utf8)!
}
let v246Autosuggest = v246Sample([
    ["s":"601318","c":"CN","e":"136","k":"ST","id":"ad99yc"],
    ["s":"000001","c":"CN","e":"136","k":"XI","id":"adfh77"],   // 上证指数
    ["s":"000001","c":"CN","e":"137","k":"ST","id":"adaimw"],   // 平安银行
    ["s":"300750","c":"CN","e":"137","k":"ST","id":"b1a977"],
    ["s":"700","c":"HK","e":"134","k":"ST","id":"ah5lh7"],
    ["s":"AAPL","c":"US","e":"126","k":"ST","id":"a1mou2"],
])
let v246MSNOK =
    MsnFinanceLink.parse(v246Autosuggest, code: "sh601318")?.absoluteString.contains("601318-cn-stock/fi-ad99yc") == true
    && MsnFinanceLink.parse(v246Autosuggest, code: "sz000001")?.absoluteString.contains("000001-cn-stock/fi-adaimw") == true
    && MsnFinanceLink.parse(v246Autosuggest, code: "sh000001")?.absoluteString.contains("000001-cn-index/fi-adfh77") == true
    && MsnFinanceLink.parse(v246Autosuggest, code: "sz300750")?.absoluteString.contains("300750-cn-stock/fi-b1a977") == true
    && MsnFinanceLink.parse(v246Autosuggest, code: "hk00700")?.absoluteString.contains("700-hk-stock/fi-ah5lh7") == true
    && MsnFinanceLink.parse(v246Autosuggest, code: "usAAPL")?.absoluteString.contains("aapl-us-stock/fi-a1mou2") == true
// v3.44：热力图三市场统一 MSN——解析失败时也只落 MSN 域内，不再降级腾讯自选股。
let v344FallbackOK = ["sh600519", "hk00700", "usAAPL", "bj430047"].allSatisfy { code in
    guard let u = MsnFinanceLink.fallbackURL(code: code) else { return false }
    return u.host == "www.msn.cn" && u.path.contains("/zh-cn/money")
}
let v246OK = v246SymbolOK && v246QQOK && v246BJOK && v246MSNOK && v344FallbackOK
if !v246OK {
    print("  [detail] symbol=\(v246SymbolOK) qq=\(v246QQOK) bjFallback=\(v246BJOK) msnParse=\(v246MSNOK) msnOnly=\(v344FallbackOK)")
}
print("[\(v246OK ? "PASS" : "FAIL")] 全类别跳转 — \(v246Cases.count)种代码 symbol / MSN交易所区分 / MSN域内兜底")
if !v246OK { exit(46) }

// v3.45：美股同公司多类别股归并（TradingView 实测 GOOGL/GOOG/GOOGN/GOOGM
// 各带 ~3.47 万亿美元的**公司整体市值**，四格重复计一次公司）。
let v345Cap = 3_496_883_703_079.1074
let v345BrkCap = 1_224_868_312_500.0
let v345Samples: [HeatmapStock] = [
    HeatmapStock(code: "GOOGL", name: "Alphabet Inc. Class A", changePct: 0.83,
                 marketCap: v345Cap, sector: "科技服务"),
    HeatmapStock(code: "GOOG", name: "Alphabet Inc. Class C", changePct: 0.79,
                 marketCap: 3_495_653_990_206.4326, sector: "科技服务"),
    HeatmapStock(code: "GOOGN", name: "Alphabet Inc. Depository Shs Repr 1/20th Conv Pfd Registered Shs",
                 changePct: 0.55, marketCap: 3_468_203_788_086.0, sector: "科技服务"),
    HeatmapStock(code: "GOOGM", name: "Alphabet Inc. Depository Shs Repr 1/20th Conv Pfd Registered Shs",
                 changePct: 0.81, marketCap: 3_468_203_788_086.0, sector: "科技服务"),
    HeatmapStock(code: "META", name: "Meta Platforms Inc Class A", changePct: 3.98,
                 marketCap: 1_663_090_462_157.5884, sector: "科技服务"),
    HeatmapStock(code: "BRK.A", name: "Berkshire Hathaway Inc. Class A", changePct: -0.87,
                 marketCap: v345BrkCap, sector: "金融"),
    HeatmapStock(code: "BRK.B", name: "Berkshire Hathaway Inc. Class B", changePct: -0.97,
                 marketCap: v345BrkCap, sector: "金融"),
]
let v345US = HeatmapCompanyDeduper.dedupe(v345Samples, market: .us)
let v345ByCode = Dictionary(uniqueKeysWithValues: v345US.map { ($0.code, $0) })
let v345AlphabetOK = v345US.count == 3
    && v345ByCode["GOOGL"] != nil
    && v345ByCode["GOOG"] == nil && v345ByCode["GOOGN"] == nil && v345ByCode["GOOGM"] == nil
    && abs((v345ByCode["GOOGL"]?.marketCap ?? 0) - v345Cap) < 1
    && (v345ByCode["GOOGL"]?.name ?? "").lowercased().contains("class") == false
    && (v345ByCode["GOOGL"]?.name ?? "").lowercased().contains("depository") == false
let v345BrkOK = (v345ByCode["BRK.A"] == nil) != (v345ByCode["BRK.B"] == nil)
    && abs(((v345ByCode["BRK.A"] ?? v345ByCode["BRK.B"])?.marketCap ?? 0) - v345BrkCap) < 1
let v345MetaOK = v345ByCode["META"]?.name == "Meta Platforms Inc"
    && abs((v345ByCode["META"]?.marketCap ?? 0) - 1_663_090_462_157.5884) < 1
let v345OtherMarketsOK = HeatmapCompanyDeduper.dedupe(v345Samples, market: .a).count == 7
    && HeatmapCompanyDeduper.dedupe(v345Samples, market: .hk).count == 7
let v345IdempotentOK = HeatmapCompanyDeduper.dedupe(v345US, market: .us).count == 3
let v345RootOK = HeatmapCompanyDeduper.companyRootName("Alphabet Inc. Class C") == "Alphabet Inc."
    && HeatmapCompanyDeduper.companyRootName("Atlas Copco AB Sponsored ADR Class A") == "Atlas Copco AB"
// 真实磁盘缓存（若存在）：归并后谷歌只占一格，且总市值未被放大。
var v345CacheOK = true
if let cd = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
    let p = cd.appendingPathComponent("QuoteTerminal/heatmap/heatmap_us_tradingview.json")
    if let d = try? Data(contentsOf: p),
       let snap = try? JSONDecoder().decode(HeatmapSnapshot.self, from: d) {
        let cleaned = HeatmapCompanyDeduper.dedupe(snap.stocks, market: .us)
        let g = cleaned.filter { ["GOOGL", "GOOG", "GOOGN", "GOOGM"].contains($0.code) }
        v345CacheOK = g.count == 1 && cleaned.count < snap.stocks.count
    }
}
let v345OK = v345AlphabetOK && v345BrkOK && v345MetaOK && v345OtherMarketsOK
    && v345IdempotentOK && v345RootOK && v345CacheOK
if !v345OK {
    print("  [detail] alphabet=\(v345AlphabetOK) brk=\(v345BrkOK) meta=\(v345MetaOK) "
        + "otherMarkets=\(v345OtherMarketsOK) idempotent=\(v345IdempotentOK) "
        + "root=\(v345RootOK) realCache=\(v345CacheOK) count=\(v345US.count)")
}
print("[\(v345OK ? "PASS" : "FAIL")] 美股热力图同公司去重 — 谷歌/伯克希尔各1格、市值取组内最大值不求和")
if !v345OK { exit(47) }

// v2.42 预览：用真实缓存渲染三市场（中文化 + 双柜台去重后），供目视检查。
// 仅在缓存存在时执行，不影响断言结果。
if let rprev = try? HeatmapMetalRenderer() {
    let cacheDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        .appendingPathComponent("QuoteTerminal/heatmap", isDirectory: true)
    for (mk, hm) in [("a", HeatmapMarket.a), ("hk", HeatmapMarket.hk), ("us", HeatmapMarket.us)] {
        let p = cacheDir.appendingPathComponent("heatmap_\(mk)_tradingview.json")
        guard let d = try? Data(contentsOf: p),
              let snap = try? JSONDecoder().decode(HeatmapSnapshot.self, from: d) else { continue }
        let top = HeatmapLoader.displayTop(hm)
        let raw = Array(snap.stocks.prefix(top))
        let loc = HeatmapChineseNames.localize(raw, market: hm)
        let uniq = HeatmapLoader.dedupe(loc).sorted { $0.marketCap > $1.marketCap }
        let final = Array(uniq.prefix(top))
        let det = Treemap.layoutDetailed(final, palette: HeatmapPalette.eastmoney, range: 10)
        let u = outDir.appendingPathComponent("heatmap_v242_\(mk).png")
        _ = try? rprev.exportPNG(tiles: det.tiles, groups: det.groups,
                                 width: 1000, height: 640, to: u)
        // v2.45 hover 态预览：只显示首个行业的标签 + 高亮整个板块（默认图不带标签）
        if let first = det.tiles.first {
            let hu = outDir.appendingPathComponent("heatmap_v245_hover_\(mk).png")
            _ = try? rprev.exportPNG(tiles: det.tiles, hovered: first, groups: det.groups,
                                     hoveredSector: first.stock.sector,
                                     width: 1000, height: 640, to: hu)
        }
        print("[预览] \(mk): \(raw.count)→\(final.count)只 \(det.groups.count)行业 → heatmap_v242_\(mk).png + hover图")
    }
}

// ==== 13. v2.47 大宗/外汇/利率/指数目录 + 搜索 + 分组 ====
// 目录来自共享 bulk_catalog.json（与 Python fetch_live 同源），覆盖截图全部标的。
let bulkAvail = BulkCatalog.isAvailable
print("[\(bulkAvail ? "PASS" : "FAIL")] 大宗目录加载 — \(BulkCatalog.all.count) 个标的")
if !bulkAvail { exit(47) }

// 13-0. 数字商品：比特币（BTC）须在目录中，别名/符号/分组可用
let btcOK = BulkCatalog.normalize("BTC") == "cmbtc"
    && BulkCatalog.normalize("比特币") == "cmbtc"
    && BulkCatalog.symbol(forCode: "cmbtc") == "hf_BTC"
    && BulkCatalog.instrument(forCode: "cmbtc")?.category == "数字商品"
    && !BulkCatalog.instrument(forCode: "cmbtc")!.tv.isEmpty
    && BulkCatalog.instrument(forCode: "cmbtc")?.name.contains("USD") == true  // ★ 美元计价标注
print("[\(btcOK ? "PASS" : "FAIL")] 数字商品目录 — 比特币 BTC/别名/符号/USD计价/TV K线候选")

// 13a. 截图标的全部命中目录：代码/中文名/源符号映射
let bulkExpected: [(String, String, String)] = [
    ("BRNOW", "cmoil", "hf_OIL"),       // 布伦特原油
    ("CNOY", "cma50", "hf_CHA50CFD"),   // 富时A50
    ("@NG0Y", "cmng", "hf_NG"),         // 天然气连续
    ("@HG0Y", "cmcopper", "hf_HG"),     // 纽约铜连续
    ("@CL0W", "cmwti", "hf_CL"),        // 美原油主连
    ("AU9999", "cmau9999", "gds_AU9999"),
    ("XAUUSD", "cmgold", "hf_XAU"),     // 伦敦金
    ("SLV", "cmslv", "usSLV"),          // 白银现货
    ("USDIND", "cmdxy", "100.UDI"),     // 美元指数
    ("NZDCNY", "cmnzdcny", "fx_snzdcny"),
    ("JPYCNY", "cmjpycny", "fx_sjpycny"),
    ("GBPUSD", "cmgbpusd", "fx_sgbpusd"),
    ("USDJPY", "cmusdjpy", "fx_susdjpy"),
    ("USDEUR", "cmusdeur", "fx_susdeur"),
    ("USDCNH", "cmusdcnh", "fx_susdcnh"),
    ("USDCNY", "cmusdcny", "fx_susdcny"),
    ("HKCNY", "cmhkcny", "fx_shkdcny"),
    ("131810", "cmr001", "sz131810"),   // R-001
    ("204001", "cmgc001", "sh204001"),  // GC001
    ("1B0905", "cmcsi500", "sh000905"), // 中证500
    ("000902", "cmcsi902", "sh000902"), // 中证流通
]
var bulkMapOK = true
for (alias, code, symbol) in bulkExpected {
    let got = BulkCatalog.normalize(alias)
    let sym = BulkCatalog.symbol(forCode: code)
    let ok = got == code && sym == symbol
    bulkMapOK = bulkMapOK && ok
    if !ok { print("  [diag] \(alias) → \(got ?? "(nil)") / \(code) sym=\(sym ?? "(nil)") 期望\(symbol)") }
}
print("[\(bulkMapOK ? "PASS" : "FAIL")] 截图标的映射 — \(bulkExpected.count) 个代码/符号全部命中")
if !bulkMapOK { exit(48) }

// 13b. normalize 优先识别大宗，不被误补 us/hk 前缀
let bulkNormOK =
    SymbolSearch.normalize("USDCNY") == "cmusdcny" &&
    SymbolSearch.normalize("BRNOW") == "cmoil" &&
    SymbolSearch.normalize("AU9999") == "cmau9999" &&
    SymbolSearch.normalize("204001") == "cmgc001" &&
    SymbolSearch.normalize("600519") == "600519" &&     // 股票回归：纯数字原样（既有行为）
    SymbolSearch.normalize("00700") == "00700" &&
    SymbolSearch.normalize("ant") == "usant"            // 美股补前缀不受影响
print("[\(bulkNormOK ? "PASS" : "FAIL")] 大宗规范化优先级 — 别名命中cm，股票规则不受影响")
if !bulkNormOK { exit(49) }

// 13c. 模糊匹配：中文名 / 别名 / 拼音 / 首字母 均能命中
let poolWithBulk = StockUniverse.pool(bridge: bridge)
let bulkMatchCases: [(String, String)] = [
    ("布伦特", "cmoil"), ("美元人民币", "cmusdcny"), ("黄金", "cmau9999"),
    ("blt", "cmoil"),                   // 布伦特首字母
    ("USDCNY", "cmusdcny"), ("NG0Y", "cmng"), ("逆回购", "cmgc001"),
]
var bulkMatchOK = true
for (q, expectCode) in bulkMatchCases {
    let hits = StockUniverse.search(q, in: poolWithBulk, limit: 8)
    let aliasHits = BulkCatalog.match(q, limit: 8)
    let ok = (hits.contains { $0.code == expectCode }) || (aliasHits.contains { $0.code == expectCode })
    bulkMatchOK = bulkMatchOK && ok
    if !ok { print("  [diag] 搜索 '\(q)' 未命中 \(expectCode)") }
}
print("[\(bulkMatchOK ? "PASS" : "FAIL")] 大宗模糊匹配 — \(bulkMatchCases.count) 个中文/别名/拼音查询")
if !bulkMatchOK { exit(50) }

// 13d. 分组归属：全部大宗标的归入 .bulk，不串到 A股/港股/美股；热力图映射为 nil
var bulkGroupOK = true
for inst in BulkCatalog.all {
    if WatchGroup.forCode(inst.code) != .bulk { bulkGroupOK = false }
    if HeatmapLink.market(for: .bulk) != nil { bulkGroupOK = false }
}
// grouped 守恒：把一只大宗加入后，大宗组出现在正确顺序位
let bulkItem = WatchItem(code: "cmoil", name: "布伦特原油", market: "BULK")
let groupedWithBulk = WatchGroup.grouped(bridge.watchlist + [bulkItem])
let bulkGroups = groupedWithBulk.map { $0.group }
let hasBulk = bulkGroups.contains(.bulk)
let bulkOrderOK = hasBulk && bulkGroups == WatchGroup.ordered.filter { g in bulkGroups.contains { $0 == g } }
bulkGroupOK = bulkGroupOK && bulkOrderOK
print("[\(bulkGroupOK ? "PASS" : "FAIL")] 大宗分组 — \(BulkCatalog.all.count)只全归bulk，顺序位正确")
if !bulkGroupOK { exit(51) }

// 13e. K线可用性标记（v2.48）：源站原生 + TradingView 补足后，期货/外汇也有K线
let klineOK =
    BulkCatalog.instrument(forCode: "cmgc001")?.source.hasKline == true &&
    BulkCatalog.instrument(forCode: "cmslv")?.source.hasKline == true &&
    BulkCatalog.instrument(forCode: "cmoil")?.source.hasKline == false &&
    BulkCatalog.instrument(forCode: "cmoil")?.effectiveHasKline == true &&
    BulkCatalog.instrument(forCode: "cmusdcny")?.effectiveHasKline == true &&
    BulkCatalog.instrument(forCode: "cmgc001")?.effectiveHasKline == true &&
    BulkCatalog.noKlineCodes.isEmpty
print("[\(klineOK ? "PASS" : "FAIL")] 大宗K线标记 — 源站原生+TV补足，全部标的可分析")
if !klineOK { exit(52) }

// 13f. v2.48 TradingView K线符号映射（与 bridge/bulk_catalog.json 同源）
let tvExpected: [(String, String)] = [
    ("cmoil", "TVC:UKOIL"),       // 布伦特原油
    ("cmwti", "NYMEX:CL1!"),      // 美原油连续
    ("cmng", "NYMEX:NG1!"),       // 美国天然气
    ("cmcopper", "COMEX:HG1!"),   // 纽约铜
    ("cmlmecopper", "LME:CA1!"),  // 伦铜
    ("cmlmenickel", "LME:NI1!"),  // 伦镍
    ("cmlmezinc", "LME:ZS1!"),    // 伦锌
    ("cmgold", "OANDA:XAUUSD"),   // 伦敦金
    ("cmsilver", "OANDA:XAGUSD"), // 伦敦银
    ("cmnygold", "COMEX:GC1!"),   // 纽约黄金
    ("cmnysilver", "COMEX:SI1!"), // 纽约白银
    ("cmau9999", "SGE:AU9999"),   // 黄金9999
    ("cmdxy", "TVC:DXY"),         // 美元指数
    ("cmusdcny", "FX_IDC:USDCNY"),// 在岸人民币
    ("cmusdcnh", "FX_IDC:USDCNH"),// 离岸人民币
    ("cmeurusd", "FX_IDC:EURUSD"),// 欧元美元
    ("cmjpycny", "FX_IDC:JPYCNY"),// 日元人民币
    ("cma50", "TVC:CHINA50"),     // 富时A50
    ("cmsse50", "SSE:000016"),    // 上证50
]
var tvMapOK = true
for (code, sym) in tvExpected {
    let got = BulkCatalog.tvSymbols(forCode: code)
    let hit = got.first == sym
    tvMapOK = tvMapOK && hit
    if !hit { print("  [diag] \(code) 首选TV符号 = \(got.first ?? "nil")，期望 \(sym)") }
}
// 每个候选必须是 EXCHANGE:SYMBOL 格式；国债逆回购无 TV 映射
let tvFormatOK = BulkCatalog.all.allSatisfy { inst in
    inst.tv.allSatisfy { $0.contains(":") && $0.split(separator: ":").count == 2 }
} && BulkCatalog.tvSymbols(forCode: "cmgc001").isEmpty && BulkCatalog.tvSymbols(forCode: "cmr001").isEmpty
tvMapOK = tvMapOK && tvFormatOK
print("[\(tvMapOK ? "PASS" : "FAIL")] TradingView K线映射 — \(tvExpected.count) 个首选符号 + 全部候选格式合法")
if !tvMapOK { exit(53) }

// === v2.50 SQLite 数据源验证 ===
let sqlite = SQLiteStore()
let dbAvailable = sqlite.isAvailable
print("[\(dbAvailable ? "PASS" : "FAIL")] SQLite 可用性 — schema/数据已迁移")
if !dbAvailable { exit(54) }

// 清单：DB 与 bridge+plist effective 一致（含 35 大宗）
if let dbWL = sqlite.watchlist() {
    let dbCodes = Set(dbWL.map(\.code))
    let bridgeBulk = Set(bridge.watchlist.filter { $0.code.hasPrefix("cm") }.map(\.code))
    let dbBulk = dbWL.filter { $0.code.hasPrefix("cm") }
    let watchlistOK = dbWL.count >= 54 && dbBulk.count >= 35
        && dbBulk.allSatisfy { $0.market == "BULK" }
    print("[\(watchlistOK ? "PASS" : "FAIL")] SQLite 清单 — \(dbWL.count) 条，大宗 \(dbBulk.count) 条全部 BULK")
    if !watchlistOK { exit(55) }
    _ = dbCodes; _ = bridgeBulk
} else {
    print("[FAIL] SQLite 清单读取失败"); exit(55)
}

// 按需 K线：DB 取出的标的应与 JSON 完全一致（迁移正确性）。
// 只对两边都有数据的标的逐根比对；大宗标的 DB 数据来自 bundle bridge（工作区 bridge 可能滞后），
// 单独验证 DB 侧有足量 K线即可。
var klineMatch = true
var checked = 0
for code in ["hk00700", "sh601318"] {
    guard let dbBars = sqlite.klines(for: code) else { klineMatch = false; continue }
    let jsonBars = bridge.klines[code] ?? []
    let ok = dbBars.count == jsonBars.count && zip(dbBars, jsonBars).allSatisfy {
        $0.date == $1.date && abs($0.close - $1.close) < 0.0001 && $0.volume == $1.volume
    }
    klineMatch = klineMatch && ok
    checked += 1
}
// 大宗标的：DB 有 K线即可（bundle 数据比工作区 bridge 更新）
var bulkKlineOK = true
for code in ["cmcsi300", "cmgc001"] {
    bulkKlineOK = bulkKlineOK && (sqlite.klines(for: code)?.count ?? 0) >= 100
}
print("[\(klineMatch && checked == 2 && bulkKlineOK ? "PASS" : "FAIL")] SQLite 按需K线 — \(checked) 股票逐根一致 + 大宗标的有数据")
if !klineMatch || checked != 2 || !bulkKlineOK { exit(56) }

// 缺失标的返回 nil（降级触发条件正确）
let missingOK = sqlite.klines(for: "__no_such_code__") == nil
print("[\(missingOK ? "PASS" : "FAIL")] SQLite 缺失标的降级 — 返回 nil 触发 JSON 回退")
if !missingOK { exit(57) }

// meta 元数据可读
let metaOK = (sqlite.capturedAt()?.isEmpty == false) && (sqlite.marketStatus() != nil)
print("[\(metaOK ? "PASS" : "FAIL")] SQLite meta — captured_at / market_status 可读")
if !metaOK { exit(58) }

// 缓存上限与内存压力清理接口存在（编译期验证 + 运行期不崩）
let storeForCache = BridgeStore(fileURL: bridgeURL,
                                defaults: UserDefaults(suiteName: "qt.smoke.cache.\(UUID().uuidString)")!,
                                sqlitePath: URL(fileURLWithPath: "/nonexistent/qt_no_db.sqlite3"))
_ = storeForCache.bars("hk00700", period: .week)
_ = storeForCache.bars("hk00700", period: .month)
storeForCache.releaseMemoryUnderPressure()
print("[PASS] 内存治理 — 聚合缓存上限 + 压力清理接口")

// ===== v2.55 技术指标引擎 + 指标副图 =====
do {
    // 1) EMA 播种(SMA) + 递推：period=3, [1,2,3,4,5]
    //    EMA[2]=SMA(1,2,3)=2；α=2/(N+1)=0.5 → EMA[3]=0.5*4+0.5*2=3；EMA[4]=0.5*5+0.5*3=4
    let ema3 = Indicators.ema([1, 2, 3, 4, 5], period: 3)
    let emaOK = ema3[0] == nil && ema3[1] == nil
        && abs((ema3[2] ?? -9) - 2.0) < 1e-9
        && abs((ema3[3] ?? -9) - 3.0) < 1e-9
        && abs((ema3[4] ?? -9) - 4.0) < 1e-9
    print("[\(emaOK ? "PASS" : "FAIL")] EMA 播种+递推 — \(ema3.compactMap { $0 }.map { String(format: "%.3f", $0) }.joined(separator: "/"))")
    if !emaOK { exit(76) }

    // 2) MACD：预热期(DIF@25、DEA@33)、方向与柱体口径 (hist = 2×(DIF-DEA))
    let up = (0..<60).map { Double(100 + $0) }
    let down = (0..<60).map { Double(100 - $0) }
    let macdUp = Indicators.macd(closes: up)
    let macdDown = Indicators.macd(closes: down)
    let lu = macdUp.compactMap { $0 }.last
    let ld = macdDown.compactMap { $0 }.last
    // 注意：[MACDValue?] 取下标得到双层 Optional，.some(nil) 也满足 `== nil`。
    // MACD 需要 DEA 就绪才有完整值：DEA=EMA(DIF,9)，DIF 从 index25 起，
    // 故第一个完整 MACDValue 出现在 25+9-1 = 33。
    let firstMACD = macdUp.firstIndex { $0 != nil }
    let macdOK = firstMACD == 33
        && macdUp.prefix(33).allSatisfy { $0 == nil }
        && (lu?.dif ?? 0) > 0 && (ld?.dif ?? 0) < 0
        && abs((lu?.hist ?? 0) - 2 * ((lu?.dif ?? 0) - (lu?.dea ?? 0))) < 1e-9
    print("[\(macdOK ? "PASS" : "FAIL")] MACD 预热+方向+柱体口径 — 上涨DIF \(String(format: "%.3f", lu?.dif ?? 0)) 下跌DIF \(String(format: "%.3f", ld?.dif ?? 0))")
    if !macdOK { exit(77) }

    // 3) KDJ：严格单调上涨 → RSV=100 → K=66.667 D=55.556 J=88.889；K/D 恒在 0…100
    let mono = (0..<20).map { Double(10 + $0) }
    let kd = Indicators.kdj(highs: mono, lows: mono, closes: mono)
    let k0 = kd[8]
    let kdOK = k0 != nil
        && abs((k0?.k ?? -9) - 66.6667) < 1e-3
        && abs((k0?.d ?? -9) - 55.5556) < 1e-3
        && abs((k0?.j ?? -9) - 88.8889) < 1e-3
        && kd[7].flatMap { $0 } == nil
        && kd.compactMap { $0 }.allSatisfy { $0.k >= 0 && $0.k <= 100 && $0.d >= 0 && $0.d <= 100 }
    print("[\(kdOK ? "PASS" : "FAIL")] KDJ 递推与取值域 — K\(String(format: "%.3f", k0?.k ?? 0)) D\(String(format: "%.3f", k0?.d ?? 0)) J\(String(format: "%.3f", k0?.j ?? 0))")
    if !kdOK { exit(78) }

    // 4) RSI(Wilder)：单调涨→100，单调跌→0，且恒在 0…100
    let rUp = Indicators.rsi(closes: (0..<40).map { Double(50 + $0) }, period: 14)
    let rDn = Indicators.rsi(closes: (0..<40).map { Double(50 - $0) }, period: 14)
    let rsiOK = rUp[13].flatMap { $0 } == nil && rUp[14].flatMap { $0 } != nil
        && abs((rUp.compactMap { $0 }.last ?? -9) - 100) < 1e-9
        && abs((rDn.compactMap { $0 }.last ?? -9) - 0) < 1e-9
        && rUp.compactMap { $0 }.allSatisfy { $0 >= 0 && $0 <= 100 }
    print("[\(rsiOK ? "PASS" : "FAIL")] RSI Wilder 平滑 — 涨→\(String(format: "%.1f", rUp.compactMap { $0 }.last ?? 0)) 跌→\(String(format: "%.1f", rDn.compactMap { $0 }.last ?? 0))")
    if !rsiOK { exit(79) }
}

// 5) 布局零回归：未启用指标时，三区布局必须与 v2.3x 历史常量逐位一致
do {
    let legacy = PanelLayout.compute(showVolume: true, showHolding: true)
    let legacyOK = abs(legacy.klineBottom - 0.215) < 1e-4
        && abs((legacy.volumeTop ?? 0) - 0.16) < 1e-4
        && abs((legacy.volumeBottom ?? 0) - (-0.245)) < 1e-4
        && abs((legacy.holdingTop ?? 0) - (-0.30)) < 1e-4
        && abs(legacy.contentBottom - (-0.86)) < 1e-4
        && legacy.indicatorTop == nil && legacy.indicatorHeaderTop == nil
    print("[\(legacyOK ? "PASS" : "FAIL")] 布局零回归 — 无指标时与历史常量逐位一致 (k线底 \(String(format: "%.3f", legacy.klineBottom)))")
    if !legacyOK { exit(80) }
}

// 6) 指标副图布局：指标带位于主图与成交额之间，标题栏常驻，不与相邻区重叠
do {
    var ok = true
    for (sv, sh) in [(true, true), (true, false), (false, true), (false, false)] {
        let L = PanelLayout.compute(showVolume: sv, showHolding: sh,
                                     indicatorAvailable: true)
        guard let it = L.indicatorTop, let ib = L.indicatorBottom else { ok = false; continue }
        if it <= ib { ok = false }                       // 上下界合法
        if L.klineBottom <= it { ok = false }           // 不侵入主图
        if L.indicatorHeaderTop == nil { ok = false }   // 标题栏常驻
        if sv, let vt = L.volumeTop, ib <= vt { ok = false }   // 不与成交额重叠
        if sh, let ht = L.holdingTop, ib <= ht { ok = false }
        if L.contentBottom > L.klineBottom + 0.001 { ok = false }
    }
    print("[\(ok ? "PASS" : "FAIL")] 指标副图布局 — 4 种组合下边界合法/不重叠/标题栏常驻")
    if !ok { exit(81) }
}

// 7) 指标几何：顶点非空且全部落在 NDC 内；刻度与值域同映射
do {
    let bars = bridge.klines["hk00700"] ?? []
    guard bars.count > 40 else {
        print("[FAIL] 指标几何 — 无足够 K线样本")
        exit(82)
    }
    let vp = ChartViewport()
    let lay = PanelLayout.compute(showVolume: true, showHolding: false,
                                   indicatorAvailable: true)
    var ok = true
    var counts: [String] = []
    for kind in IndicatorKind.allCases {
        let series = Indicators.series(kind, bars: bars)
        let verts = PanelGeometry.indicatorVertices(series, viewport: vp,
                                                    palette: .dark, layout: lay)
        if verts.isEmpty { ok = false }
        if !verts.allSatisfy({ $0.y >= -1.001 && $0.y <= 1.001 }) { ok = false }
        let ticks = PanelGeometry.indicatorTicks(series, visible: 0..<bars.count)
        if ticks.count != 3 { ok = false }
        if let r = PanelGeometry.indicatorRange(series, visible: 0..<bars.count) {
            if ticks.contains(where: { $0 < r.lo - 1e-6 || $0 > r.hi + 1e-6 }) { ok = false }
        }
        counts.append("\(kind.label):\(verts.count / 6)三角")
    }
    print("[\(ok ? "PASS" : "FAIL")] 指标几何 — \(counts.joined(separator: " "))，刻度与值域一致")
    if !ok { exit(83) }

    // 8) 离屏渲染：主图 + 指标副图 + 成交额副图，输出 PNG 供人工目检
    for kind in IndicatorKind.allCases {
        let series = Indicators.series(kind, bars: bars)
        var v = ChartGeometry.candles(bars, viewport: vp, palette: .dark,
                                      top: lay.klineTop, bottom: lay.klineBottom)
        v += PanelGeometry.indicatorVertices(series, viewport: vp, palette: .dark, layout: lay)
        v += PanelGeometry.volumeBars(bars, viewport: vp, palette: .dark, layout: lay)
        let url = outDir.appendingPathComponent("indicator_\(kind.rawValue).png")
        let tri = try canvas.exportPNG(v, width: 1200, height: 620, to: url)
        counts.append("\(kind.label)PNG:\(tri)三角")
    }
    print("[PASS] 指标离屏渲染 — \(counts.suffix(3).joined(separator: " "))")
    // 诊断：MACD 值域与可见窗口
    let mser = Indicators.series(.macd, bars: bars)
    let (wStart, wCount) = vp.window(bars.count)
    let wEnd = min(wStart + wCount, bars.count)
    if let r = PanelGeometry.indicatorRange(mser, visible: wStart..<wEnd) {
        let difs = mser.lines[0][wStart..<wEnd].compactMap { $0 }
        let hists = mser.bars[wStart..<wEnd].compactMap { $0 }
        print("[诊断] MACD 可见窗口 \(wStart)..<\(wEnd) 值域[\(String(format: "%.2f", r.lo)),\(String(format: "%.2f", r.hi))] DIF[\(String(format: "%.2f", difs.min() ?? 0)),\(String(format: "%.2f", difs.max() ?? 0))] HIST[\(String(format: "%.2f", hists.min() ?? 0)),\(String(format: "%.2f", hists.max() ?? 0))]")
    }
}

// ===== v2.56 差量渲染：光标叠加与内嵌光标必须逐顶点一致 =====
do {
    func makeBars(_ n: Int) -> [Bar] {
        (0..<n).map { i in
            let base = 100.0 + Double(i) * 0.37
            return Bar(date: String(format: "2026-01-%02d", (i % 28) + 1),
                       open: base, close: base + 0.4, high: base + 1.2, low: base - 0.9,
                       volume: 1000 + i)
        }
    }
    let sample = makeBars(120)
    var vp = ChartViewport()
    vp.baseCount = 60
    vp.cursor = 17
    vp.cursorYOffset = 0.02

    func same(_ a: [Vertex], _ b: [Vertex]) -> Bool {
        guard a.count == b.count else { return false }
        for i in 0..<a.count {
            if abs(a[i].x - b[i].x) > 1e-6 || abs(a[i].y - b[i].y) > 1e-6 { return false }
            if a[i].r != b[i].r || a[i].g != b[i].g || a[i].b != b[i].b || a[i].a != b[i].a { return false }
        }
        return true
    }

    // 主图：内嵌光标 vs 拆分后叠加
    let embedded = ChartGeometry.candles(sample, viewport: vp, palette: .dark,
                                         top: 0.88, bottom: 0.215)
    let split = ChartGeometry.candles(sample, viewport: vp, palette: .dark,
                                      top: 0.88, bottom: 0.215, includeCursor: false)
        + ChartGeometry.cursorOverlay(bars: sample, viewport: vp, palette: .dark,
                                      top: 0.88, bottom: 0.215)
    let mainOK = same(embedded, split)

    // 指标区：内嵌光标 vs 拆分后叠加
    let series = Indicators.series(.macd, bars: sample)
    let lay = PanelLayout.compute(showVolume: true, showHolding: false, holdingAvailable: false,
                                  indicatorAvailable: true, indicatorExpanded: true)
    let iEmbedded = PanelGeometry.indicatorVertices(series, viewport: vp, palette: .dark, layout: lay)
    let iSplit = PanelGeometry.indicatorVertices(series, viewport: vp, palette: .dark, layout: lay,
                                                 includeCursor: false)
        + PanelGeometry.indicatorCursor(series, viewport: vp, palette: .dark, layout: lay)
    let indOK = same(iEmbedded, iSplit)

    // 无光标时拆分结果应与内嵌一致（都不含光标顶点）
    var vpNone = vp
    vpNone.cursor = nil
    let noneEmbedded = ChartGeometry.candles(sample, viewport: vpNone, palette: .dark,
                                             top: 0.88, bottom: 0.215)
    let noneSplit = ChartGeometry.candles(sample, viewport: vpNone, palette: .dark,
                                          top: 0.88, bottom: 0.215, includeCursor: false)
        + ChartGeometry.cursorOverlay(bars: sample, viewport: vpNone, palette: .dark,
                                      top: 0.88, bottom: 0.215)
    let noneOK = same(noneEmbedded, noneSplit)

    // v2.57：成交额 / 持仓区光标同样拆到动态层（此前嵌在静态几何里 → 悬停不联动）。
    // 断言 1：拆分后与原内嵌版本逐顶点完全一致（零视觉回归）。
    let lay3 = PanelLayout.compute(showVolume: true, showHolding: true, holdingAvailable: true,
                                   indicatorAvailable: false)
    let holdPts = sample.map { HoldingPoint(date: $0.date, ratio: 1.0, shares: 100, cap: 100) }
    let visibleDates = ChartGeometry.visibleSliceDates(sample, viewport: vp)
    let visCount = vp.window(sample.count).count
    // makeBars 不带 amount（成交额区会整体早退）。真实 bridge 数据一定有 amount，
    // 这里补上才能让「内嵌 vs 拆分」的成交额比较真正覆盖到光标顶点。
    let volSample = sample.map {
        Bar(date: $0.date, open: $0.open, close: $0.close, high: $0.high, low: $0.low,
            volume: $0.volume, amount: Double($0.volume) * $0.close)
    }
    let vEmbedded = PanelGeometry.volumeBars(volSample, viewport: vp, palette: .dark, layout: lay3)
    let vSplit = PanelGeometry.volumeBars(volSample, viewport: vp, palette: .dark, layout: lay3,
                                          includeCursor: false)
        + PanelGeometry.volumeCursor(viewport: vp, palette: .dark, layout: lay3, visibleCount: visCount)
    let volOK = same(vEmbedded, vSplit)
    let hEmbedded = PanelGeometry.holdingLine(holdPts, visibleDates: visibleDates, viewport: vp,
                                              palette: .dark, layout: lay3)
    let hSplit = PanelGeometry.holdingLine(holdPts, visibleDates: visibleDates, viewport: vp,
                                           palette: .dark, layout: lay3, includeCursor: false)
        + PanelGeometry.holdingCursor(visibleCount: visCount, viewport: vp,
                                      palette: .dark, layout: lay3)
    let holdOK = same(hEmbedded, hSplit)

    // 断言 2：核心回归 —— cursor 改变时静态几何必须逐顶点不变，动态叠加必须跟着变。
    var vp2 = vp
    vp2.cursor = 29
    let sv1 = PanelGeometry.volumeBars(volSample, viewport: vp, palette: .dark, layout: lay3, includeCursor: false)
    let sv2 = PanelGeometry.volumeBars(volSample, viewport: vp2, palette: .dark, layout: lay3, includeCursor: false)
    let sh1 = PanelGeometry.holdingLine(holdPts, visibleDates: visibleDates, viewport: vp,
                                        palette: .dark, layout: lay3, includeCursor: false)
    let sh2 = PanelGeometry.holdingLine(holdPts, visibleDates: visibleDates, viewport: vp2,
                                        palette: .dark, layout: lay3, includeCursor: false)
    let staticStable = same(sv1, sv2) && same(sh1, sh2)
    let dv1 = PanelGeometry.volumeCursor(viewport: vp, palette: .dark, layout: lay3, visibleCount: visCount)
    let dv2 = PanelGeometry.volumeCursor(viewport: vp2, palette: .dark, layout: lay3, visibleCount: visCount)
    let dh1 = PanelGeometry.holdingCursor(visibleCount: visCount, viewport: vp, palette: .dark, layout: lay3)
    let dh2 = PanelGeometry.holdingCursor(visibleCount: visCount, viewport: vp2, palette: .dark, layout: lay3)
    let dynamicFollows = !same(dv1, dv2) && !same(dh1, dh2)

    // 光标顶点数量应远小于主几何（差量渲染的前提）
    let cursorOnly = ChartGeometry.cursorOverlay(bars: sample, viewport: vp, palette: .dark,
                                                 top: 0.88, bottom: 0.215)
    let ratioOK = cursorOnly.count * 10 < split.count

    let ok = mainOK && indOK && noneOK && ratioOK && volOK && holdOK && staticStable && dynamicFollows
    print("[\(ok ? "PASS" : "FAIL")] 光标差量拆分 — 主图\(mainOK ? "一致" : "不一致")/指标\(indOK ? "一致" : "不一致")/成交额\(volOK ? "一致" : "不一致")/持仓\(holdOK ? "一致" : "不一致")/静态稳定\(staticStable ? "是" : "否")/联动\(dynamicFollows ? "是" : "否")，光标\(cursorOnly.count)顶点 vs 全图\(split.count)")
    if !ok { exit(92) }
}

// ===== v2.55 市场排行榜 =====
do {
    // 1) URL 构造：排序键 + 方向 + 市场节点
    let uA = MarketRank.sinaURL(market: .a, dimension: .gainers, limit: 30)
    let uAL = MarketRank.sinaURL(market: .a, dimension: .losers, limit: 30)
    let uAT = MarketRank.sinaURL(market: .a, dimension: .turnover, limit: 30)
    let uHK = MarketRank.sinaURL(market: .hk, dimension: .amount, limit: 30)
    let uUS = MarketRank.sinaURL(market: .us, dimension: .gainers, limit: 30)
    let uUSL = MarketRank.sinaURL(market: .us, dimension: .losers, limit: 30)
    let uUSCap = MarketRank.sinaURL(market: .us, dimension: .marketCap, limit: 30)
    let urlOK = (uA?.absoluteString.contains("node=hs_a") == true)
        && (uA?.absoluteString.contains("sort=changepercent") == true)
        && (uA?.absoluteString.contains("asc=0") == true)
        && (uAL?.absoluteString.contains("asc=1") == true)
        && (uAT?.absoluteString.contains("sort=turnoverratio") == true)
        && (uHK?.absoluteString.contains("node=qbgg_hk") == true)
        && (uHK?.absoluteString.contains("sort=amount") == true)
        && (uUS?.absoluteString.contains("US_CategoryService.getList") == true)
        && (uUS?.absoluteString.contains("sort=chg") == true)
        && (uUS?.absoluteString.contains("asc=0") == true)
        && (uUSL?.absoluteString.contains("asc=1") == true)
        && (uUSCap?.absoluteString.contains("sort=mktcap") == true)
    print("[\(urlOK ? "PASS" : "FAIL")] 榜单URL构造 — A升/A降/换手/港股额/美股chg升/降/mktcap")
    if !urlOK { exit(84) }

    // 2) 维度支持矩阵（数据源字段能力差异）
    let dimOK = RankDimension.supported(for: .a).count == 4
        && RankDimension.supported(for: .hk).count == 3
        && RankDimension.supported(for: .us).count == 3
        && !RankDimension.supported(for: .hk).contains(.turnover)
        && !RankDimension.supported(for: .us).contains(.amount)
    print("[\(dimOK ? "PASS" : "FAIL")] 榜单维度矩阵 — A\(RankDimension.supported(for: .a).count)/港\(RankDimension.supported(for: .hk).count)/美\(RankDimension.supported(for: .us).count)")
    if !dimOK { exit(85) }

    // 3) A股解析：代码/名称/价格/涨跌幅/成交额/换手/市值(万元→元)
    let aJSON = """
    [{"symbol":"sz300812","code":"300812","name":"易天股份","trade":"18.000","changepercent":20,
      "amount":503484141,"turnoverratio":16.2489,"mktcap":352994.112},
     {"symbol":"sz000001","code":"000001","name":"平安银行","trade":"11.230","changepercent":-1.25,
      "amount":1234567890,"turnoverratio":0.55,"mktcap":2180000.5}]
    """
    let aRows = MarketRank.parseSina(Data(aJSON.utf8), market: .a, limit: 30)
    let aOK = aRows.count == 2
        && aRows[0].code == "300812" && aRows[0].symbol == "sz300812" && aRows[0].name == "易天股份"
        && abs(aRows[0].price - 18.0) < 1e-9 && abs(aRows[0].changePct - 20) < 1e-9
        && abs(aRows[0].amount - 503484141) < 1e-6 && abs(aRows[0].turnover - 16.2489) < 1e-6
        && abs(aRows[0].marketCap - 352994.112 * 10_000) < 1e-3
        && abs(aRows[1].changePct + 1.25) < 1e-9
    print("[\(aOK ? "PASS" : "FAIL")] A股榜解析 — \(aRows.count)行 市值\(Int(aRows.first?.marketCap ?? 0))元 涨跌\(String(format: "%+.2f", aRows.first?.changePct ?? 0))%")
    if !aOK { exit(86) }

    // 4) 港股解析：symbol 为 5 位裸码 → 补 hk 前缀；价格字段为 lasttrade
    let hkJSON = """
    [{"symbol":"08080","name":"北亚策略","lasttrade":"0.47000","changepercent":59.32203,"amount":33602}]
    """
    let hkRows = MarketRank.parseSina(Data(hkJSON.utf8), market: .hk, limit: 30)
    let hkOK = hkRows.count == 1
        && hkRows[0].code == "08080" && hkRows[0].symbol == "hk08080"
        && abs(hkRows[0].price - 0.47) < 1e-9
        && abs(hkRows[0].changePct - 59.32203) < 1e-6
        && abs(hkRows[0].amount - 33602) < 1e-6
    print("[\(hkOK ? "PASS" : "FAIL")] 港股榜解析 — \(hkRows.first?.symbol ?? "-") \(hkRows.first?.name ?? "-")")
    if !hkOK { exit(87) }

    // 5) 美股：基于快照客户端排序（涨跌幅降序 / 降序反转 / 市值降序）
    let stocks = [
        HeatmapStock(code: "AAA", name: "Alpha", changePct: 1.5, marketCap: 100, sector: "科技"),
        HeatmapStock(code: "BBB", name: "Beta", changePct: -3.2, marketCap: 900, sector: "科技"),
        HeatmapStock(code: "CCC", name: "Gamma", changePct: 5.0, marketCap: 50, sector: "科技"),
    ]
    let snap = HeatmapSnapshot(market: "us", stocks: stocks, updatedAt: 0, reportedTotal: 3, source: "test")
    let up = MarketRank.usRows(dimension: .gainers, limit: 10, snapshot: snap)
    let down = MarketRank.usRows(dimension: .losers, limit: 10, snapshot: snap)
    let byCap = MarketRank.usRows(dimension: .marketCap, limit: 10, snapshot: snap)
    let upCodes = up.map { $0.code }
    let downCodes = down.map { $0.code }
    let capCodes = byCap.map { $0.code }
    let usOK = upCodes == ["CCC", "AAA", "BBB"]
        && downCodes == ["BBB", "AAA", "CCC"]
        && capCodes == ["BBB", "AAA", "CCC"]
    print("[\(usOK ? "PASS" : "FAIL")] 美股榜降级排序 — 升\(up.first?.code ?? "-") 降\(down.first?.code ?? "-") 市值\(byCap.first?.code ?? "-")")
    if !usOK { exit(88) }

    // 5b) 美股主链路：JSONP 解析（现价/涨跌幅/市值；成交额与换手率无字段 → 0 → UI 显示「—」）
    let usJSONP = """
    IO.XSRV2.CallbackList({"count":"18425","data":[
      {"name":"Apple Inc.","cname":"苹果公司","symbol":"AAPL","price":"342.56","chg":"-1.90",
       "volume":"80692545","mktcap":"4982285902420","category":"计算机"},
      {"name":"Nvidia Corp","cname":"英伟达","symbol":"NVDA","price":"125.53","chg":"-14.01",
       "volume":"633418343","mktcap":"3031172880524"}]});
    """
    let usRowsParsed = MarketRank.parseSina(Data(usJSONP.utf8), market: .us, limit: 30)
    let usParseOK = usRowsParsed.count == 2
        && usRowsParsed[0].code == "AAPL" && usRowsParsed[0].symbol == "AAPL"
        && usRowsParsed[0].name == "苹果公司"
        && abs(usRowsParsed[0].price - 342.56) < 1e-9
        && abs(usRowsParsed[0].changePct + 1.90) < 1e-9
        && abs(usRowsParsed[0].marketCap - 4982285902420) < 1e-3
        && usRowsParsed[0].amount == 0 && usRowsParsed[0].turnover == 0
        && abs(usRowsParsed[1].changePct + 14.01) < 1e-9
    print("[\(usParseOK ? "PASS" : "FAIL")] 美股榜JSONP解析 — \(usRowsParsed.count)行 首=\(usRowsParsed.first?.code ?? "-") \(usRowsParsed.first?.name ?? "-")")
    if !usParseOK { exit(91) }
}

// 6) 榜单实时拉取（可选：QT_LIVE_RANK=1 时联网）
if ProcessInfo.processInfo.environment["QT_LIVE_RANK"] == "1" {
    for (m, d) in [(RankMarket.a, RankDimension.gainers), (RankMarket.a, RankDimension.amount),
                   (RankMarket.hk, RankDimension.gainers), (RankMarket.hk, RankDimension.amount),
                   (RankMarket.us, RankDimension.gainers), (RankMarket.us, RankDimension.losers),
                   (RankMarket.us, RankDimension.marketCap)] {
        let t0 = Date()
        let rows = MarketRank.fetch(market: m, dimension: d, limit: 10)
        let dt = Date().timeIntervalSince(t0)
        print("[LIVE] 榜 \(m.rawValue) \(d.rawValue) — \(rows.count)行 \(String(format: "%.2f", dt))s 首=\(rows.first?.name ?? "-") \(String(format: "%+.2f", rows.first?.changePct ?? 0))% 现价=\(rows.first.map { String(format: "%.2f", $0.price) } ?? "-")")
    }
}

// 7) 指标启动默认值解析（环境变量 QT_DEFAULT_INDICATOR）
do {
    unsetenv("QT_DEFAULT_INDICATOR")
    let unsetOK = IndicatorKind.launchDefault == nil
    setenv("QT_DEFAULT_INDICATOR", "macd", 1)
    let macdOK = IndicatorKind.launchDefault == .macd && IndicatorKind.launchDefault?.label == "MACD"
    setenv("QT_DEFAULT_INDICATOR", "KDJ", 1)
    let kdjOK = IndicatorKind.launchDefault == .kdj
    setenv("QT_DEFAULT_INDICATOR", "rsi", 1)
    let rsiOK = IndicatorKind.launchDefault == .rsi
    setenv("QT_DEFAULT_INDICATOR", "bogus", 1)
    let bogusOK = IndicatorKind.launchDefault == nil
    unsetenv("QT_DEFAULT_INDICATOR")
    let ok = unsetOK && macdOK && kdjOK && rsiOK && bogusOK
    print("[\(ok ? "PASS" : "FAIL")] 指标启动默认值 — 未设=nil/macd/kdj/rsi/非法=nil")
    if !ok { exit(89) }
}

// 8) 指标选择持久化（UserDefaults 记忆上次选择）
do {
    let suite = "CoreSmokeIndicatorPrefs"
    guard let d = UserDefaults(suiteName: suite) else { print("[FAIL] 指标选择持久化 — 无法创建 UserDefaults"); exit(90) }
    d.removePersistentDomain(forName: suite)
    unsetenv("QT_DEFAULT_INDICATOR")
    let freshOK = IndicatorKind.initialSelection(defaults: d) == nil
    IndicatorKind.persistSelection(.macd, defaults: d)
    let macdOK = IndicatorKind.initialSelection(defaults: d) == .macd
    IndicatorKind.persistSelection(.rsi, defaults: d)
    let rsiOK = IndicatorKind.initialSelection(defaults: d) == .rsi
    IndicatorKind.persistSelection(nil, defaults: d)
    let clearOK = IndicatorKind.initialSelection(defaults: d) == nil
    setenv("QT_DEFAULT_INDICATOR", "kdj", 1)
    let overrideOK = IndicatorKind.initialSelection(defaults: d) == .kdj
    unsetenv("QT_DEFAULT_INDICATOR")
    d.removePersistentDomain(forName: suite)
    let ok = freshOK && macdOK && rsiOK && clearOK && overrideOK
    print("[\(ok ? "PASS" : "FAIL")] 指标选择持久化 — 首次nil/记忆macd/rsi/清除nil/环境变量优先")
    if !ok { exit(90) }
}

// v2.61 诊断：QT_DIAG_CODE=股票码 QT_DIAG_BRIDGE=bridge目录 → 端到端验证 DataStore 读取
if let diagCode = ProcessInfo.processInfo.environment["QT_DIAG_CODE"],
   let diagDir = ProcessInfo.processInfo.environment["QT_DIAG_BRIDGE"] {
    let dir = URL(fileURLWithPath: diagDir)
    let bf = dir.appendingPathComponent("bridge.json")
    let suite = UserDefaults(suiteName: "qt.diag.\(UUID().uuidString)")!
    let ds = BridgeStore(fileURL: bf, defaults: suite,
                         sqlitePath: dir.appendingPathComponent("quotes.sqlite3"))
    let q = ds.quote(diagCode)
    let bs = ds.bars(diagCode)
    let inWatch = ds.watchlist.contains { $0.code == diagCode }
    let dq = ds.displayQuote(diagCode)
    print("[DIAG] code=\(diagCode)")
    print("[DIAG] quote=\(q.map { "price=\($0.price) time=\($0.time ?? "-")" } ?? "nil")")
    print("[DIAG] bars=\(bs.count) 末根=\(bs.last.map { "\($0.date) close=\($0.close)" } ?? "-")")
    print("[DIAG] inWatchlist=\(inWatch) hasData=\(ds.hasData(diagCode))")
    print("[DIAG] displayQuote=\(dq.map { "price=\($0.quote.price) synthetic=\($0.synthetic) asOf=\($0.asOf)" } ?? "nil")")
    // 导出真实K线几何，验证蜡烛可正常绘制（离屏窗口截图不捕获Metal图层，故用此通道目视确认）
    if !bs.isEmpty {
        let gverts = ChartGeometry.candles(bs, viewport: ChartViewport(), palette: .dark)
        let gurl = dir.appendingPathComponent("diag_\(diagCode)_kline.png")
        let ntri = try? canvas.exportPNG(gverts, width: 1000, height: 560, to: gurl,
                                         background: ChartPalette.dark.background)
        print("[DIAG] kline几何=\(gverts.count)顶点 三角=\(ntri ?? -1) png=\(gurl.lastPathComponent)")
    }
}

// ---- v2.63 新股秒开：预填充基线单元测试（纯逻辑，不依赖网络）----
do {
    // 1) 代码映射
    let mapOK = QuickQuote.tencentCode(for: "usaapl") == "usAAPL"
        && QuickQuote.tencentCode(for: "sh601899") == "sh601899"
        && QuickQuote.tencentCode(for: "hk00700") == "hk00700"
        && QuickQuote.tencentCode(for: "aapl") == "usAAPL"
    print("[\(mapOK ? "PASS" : "FAIL")] 快速报价代码映射 — usAAPL/sh/hk/裸ticker")

    // 2) 解析腾讯快照字节（GBK 中文以 UTF8 解码时数字字段仍可读）
    // 字段索引对齐真实接口：[1]名 [3]价 [4]前收 [30]时间 [31]涨跌 [32]涨幅
    var fields = [String](repeating: "x", count: 40)
    fields[0] = "51"; fields[1] = "五 粮 液"; fields[2] = "000858"
    fields[3] = "72.55"; fields[4] = "73.40"; fields[5] = "73.02"
    fields[30] = "20261120161500"; fields[31] = "-0.85"; fields[32] = "-1.16"
    let joined = fields.joined(separator: "~")
    let sample = "v_sz000858=\"" + joined + "\";"
    let snap = QuickQuote.parse(code: "sz000858", data: Data(sample.utf8))
    let parseOK = snap?.price == 72.55 && snap?.prevClose == 73.40 && snap?.changePercent == -1.16
    print("[\(parseOK ? "PASS" : "FAIL")] 快速报价快照解析 — 价格\(snap?.price ?? -1)/前收\(snap?.prevClose ?? -1)/涨幅\(snap?.changePercent ?? -1)")

    // 3) 水平基线：OHLC 同价、60 根、volume=0（明确非历史走势）
    if let s = snap {
        let bs = QuickQuote.baselineBars(from: s, count: 60)
        let flat = bs.allSatisfy { $0.open == 72.55 && $0.close == 72.55 && $0.high == 72.55 && $0.low == 72.55 && $0.volume == 0 }
        let ascending = bs == bs.sorted { $0.date < $1.date }
        let baseOK = bs.count == 60 && flat && ascending
        print("[\(baseOK ? "PASS" : "FAIL")] 预填充水平基线 — \(bs.count)根 OHLC同价/零成交/日期升序")

        // 4) 注入后 bars() 返回基线、isPrefilling 生效（用隔离 suite 避免污染真实偏好）
        let suite = UserDefaults(suiteName: "qt.prefill.\(UUID().uuidString)")!
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("qtprefill-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        let ds = BridgeStore(fileURL: tmpDir.appendingPathComponent("bridge.json"),
                             defaults: suite, sqlitePath: tmpDir.appendingPathComponent("none.db"))
        ds.prefillBars(bs, for: "sz000858")
        let injected = ds.bars("sz000858").count == 60 && ds.isPrefilling("sz000858")
        let hasDataOK = ds.hasData("sz000858")   // 注入后 hasData 应为 true → 详情区不再空白
        let dq = ds.displayQuote("sz000858")
        let dispOK = dq?.quote.price == 72.55 && dq?.synthetic == true  // 价格头显示真实价格(合成标记)
        print("[\(injected ? "PASS" : "FAIL")] 预填充注入 — bars()=60根 isPrefilling=true")
        print("[\(hasDataOK && dispOK ? "PASS" : "FAIL")] 预填充秒开效果 — hasData=true 价格头=\(dq?.quote.price ?? -1)(合成标记\(dq?.synthetic ?? false))")
    }
}

// ---- v2.64 CLI 命令引擎单元测试（纯逻辑，确定性）----
do {
    // 1) 命令解析：全部命令字 + 别名
    let cases: [(String, String)] = [
        ("q 00700", "quote"), ("quote sh600036", "quote"),
        ("val 招行", "valuation"), ("valuation hk00700", "valuation"),
        ("fa sh600036", "fundamentals"), ("fund sh600036", "fundamentals"),
        ("ro 茅台", "roe"), ("roe 600519", "roe"),
        ("mc hk00700", "marketCap"), ("cap hk00700", "marketCap"),
        ("pe sh600036 --ttm", "pe"), ("pe sh600036 --static", "pe"),
        ("hold sh600036 --top", "holders"), ("holder sh600036", "holders"),
        ("inst sh600036", "institutions"), ("institution sh600036", "institutions"),
        ("news hk00700", "news"), ("n hk00700", "news"),
        ("kline sh600036 --period week --limit 120", "kline"), ("k hk00700", "kline"),
        ("ta hk00700", "technical"), ("tech hk00700", "technical"),
        ("watch", "watch"), ("w", "watch"), ("help", "help"), ("?", "help"), ("clear", "clear"),
        ("log", "log"), ("logs", "log"),
        ("roce hk00700", "roce"), ("roic 腾讯", "roce"),
    ]
    func kind(_ c: CliCommand) -> String {
        switch c {
        case .quote: return "quote"; case .valuation: return "valuation"
        case .fundamentals: return "fundamentals"; case .roe: return "roe"
        case .roce: return "roce"
        case .marketCap: return "marketCap"; case .pe: return "pe"
        case .holders: return "holders"; case .institutions: return "institutions"
        case .news: return "news"; case .kline: return "kline"
        case .technical: return "technical"; case .watch: return "watch"
        case .help: return "help"; case .clear: return "clear"; case .log: return "log"; case .unknown: return "unknown"
        }
    }
    let parsedOK = cases.allSatisfy { kind(CliParser.parse($0.0)) == $0.1 }
    let failCases = cases.filter { kind(CliParser.parse($0.0)) != $0.1 }
    print("[\(parsedOK ? "PASS" : "FAIL")] CLI 命令解析 — \(cases.count) 用例全别名 \(failCases.map { $0.0 }))")

    // 2) 参数解析：--period / --limit / --top / --ttm
    var argOK = true
    if case .kline(let s, let o) = CliParser.parse("kline sh600036 --period week --limit 120") {
        argOK = argOK && s == "sh600036" && o.period == "week" && o.limit == 120
    } else { argOK = false }
    if case .holders(let s, let top) = CliParser.parse("hold 招行 --top") {
        argOK = argOK && s == "招行" && top
    } else { argOK = false }
    if case .pe(_, let m) = CliParser.parse("pe 600036 --ttm") { argOK = argOK && m == .ttm }
    else { argOK = false }
    print("[\(argOK ? "PASS" : "FAIL")] CLI 参数解析 — period/limit/top/ttm")
    _ = CliParser.parse("garbage_cmd").self  // unknown 分支覆盖

    // 2b) CLI log 命令：错误行筛选纯函数（最新 N 条、正常行排除）
    let logSample = [
        "[12:00:00] 快照 19/19 | 通道=live",              // 正常行
        "[12:00:01]   ! bulk eastmoney: EOF occurred",    // 错误
        "[12:00:02] 刷新失败: <urlopen error timeout>",    // 错误
        "[12:00:03] 快照 19/19 | 通道=live",              // 正常行
        "[12:00:04] ! tv kline: 总预算 20s 用尽，转备源",   // 错误
    ]
    let filtered = CliErrorLog.filterErrorLines(logSample, limit: 2)
    let filteredOK = filtered.count == 2
        && filtered.last!.contains("总预算")
        && !filtered.contains { $0.contains("快照 19/19") }
        && CliErrorLog.isErrorLine("[09:11:50] 刷新失败: SSL error")
        && !CliErrorLog.isErrorLine("[09:11:50] 快照 20/20 | 通道=live")
        && CliHelp.text.contains { $0.contains("log") && $0.contains("最新错误") }
    print("[\(filteredOK ? "PASS" : "FAIL")] CLI log 命令 — 错误行筛选/最新N条/help提示")

    // 2c) ROCE 纯函数：computeRoce = EBIT/(总资产−流动负债)，缺字段/除零返回 nil
    let r1 = CliRemoteFetcher.computeRoce(ebit: 100, totalAssets: 1000, currentLiabilities: 200)
    let rNil1 = CliRemoteFetcher.computeRoce(ebit: nil, totalAssets: 1000, currentLiabilities: 200)
    let rNil2 = CliRemoteFetcher.computeRoce(ebit: 100, totalAssets: 200, currentLiabilities: 200)
    let roceOK = r1 != nil && abs(r1! - 12.5) < 0.001 && rNil1 == nil && rNil2 == nil
        && CliHelp.text.contains { $0.contains("roce SYM") }
    print("[\(roceOK ? "PASS" : "FAIL")] CLI roce 命令 — 计算纯函数/别名/help")

    // 3) 东财代码映射（含港股 F10 股东路径）
    let secOK = CliRemoteFetcher.secucode("sh600036") == "600036.SH"
        && CliRemoteFetcher.secucode("sz000858") == "000858.SZ"
        && CliRemoteFetcher.secucode("hk00700") == "00700.HK"
        && CliRemoteFetcher.secucode("sz002594") == "002594.SZ"
    let hkFilterOK = CliRemoteFetcher.hkFilter("00700.HK")
        == "filter=(SECUCODE%3D%2200700.HK%22)(%40REPORT_DATE%3Dmax(SECUCODE%3D%2200700.HK%22))"
    print("[\(secOK && hkFilterOK ? "PASS" : "FAIL")] CLI 东财代码映射 — SH/SZ + HK 00700.HK / 港股过滤式")

    // 4) 东财财务 JSON 解析（真实字段结构样本）
    let finJSON = """
    {"result":{"data":[{"REPORT_DATE_NAME":"2026三季报","ROEJQ":10.1175,"XSMLL":null,"ZCFZL":89.895,"TOTALOPERATEREVETZ":5.342,"PARENTNETPROFITTZ":2.377,"EPSJB":4.57,"BPS":46.87,"TOTALOPERATEREVE":264852000000,"PARENTNETPROFIT":116476000000,"XSJLL":44.23}]}}
    """
    let fin = CliRemoteFetcher.parseFundamentals(Data(finJSON.utf8))
    let finOK = fin?.period == "2026三季报" && fin?.roe == 10.1175
        && fin?.debtRatio == 89.895 && fin?.revenueGrowth == 5.342 && fin?.eps == 4.57
    print("[\(finOK ? "PASS" : "FAIL")] CLI 东财财务解析 — ROE=\(fin?.roe ?? -1) 负债率=\(fin?.debtRatio ?? -1) 营收增速=\(fin?.revenueGrowth ?? -1)")

    // 5) 东财十大股东 / 机构解析
    let holdJSON = """
    {"result":{"data":[{"END_DATE":"2026-09-30","HOLDER_NAME":"香港中央结算","HOLD_NUM":4554169618,"FREE_HOLDNUM_RATIO":18.06}]}}
    """
    let holders = CliRemoteFetcher.parseHolders(Data(holdJSON.utf8))
    let holdOK = holders.count == 1 && holders[0].ratio == 18.06 && holders[0].name == "香港中央结算"
    let instJSON = """
    {"result":{"data":[{"REPORT_DATE":"2026-09-30","TOTAL_ORG_NUM":852,"TOTAL_SHARES_RATIO":59.67},{"REPORT_DATE":"2026-06-30","TOTAL_ORG_NUM":800,"TOTAL_SHARES_RATIO":57.1}]}}
    """
    let insts = CliRemoteFetcher.parseInstitutions(Data(instJSON.utf8))
    let instOK = insts.count == 2 && insts[0].orgCount == 852 && insts[0].ratio == 59.67
    print("[\(holdOK && instOK ? "PASS" : "FAIL")] CLI 股东/机构解析 — 股东\(holders.count) 机构\(insts.count)")

    // 5a) A 股股东最新报告期过滤式：必须限定 IS_MAX_REPORTDATE，避免混入多期历史导致只剩 1 个名字
    let aFilter = CliRemoteFetcher.aHolderLatestFilter("600036.SH")
    let aFilterOK = aFilter.contains("SECUCODE%3D%22600036.SH%22")
        && aFilter.contains("IS_MAX_REPORTDATE%3D%221%22")
    print("[\(aFilterOK ? "PASS" : "FAIL")] CLI A股股东最新报告期过滤式 — \(aFilterOK ? "已限定 IS_MAX_REPORTDATE" : "缺失限定")")

    // 5b) 港股 F10 主要股东权益（hold 00700 的真实字段结构）
    let hkHoldJSON = """
    {"result":{"data":[{"HOLDER_NAME":"马化腾","REPORT_DATE":"2026-06-30 00:00:00","TOTAL_SHARES":804859700,"TOTAL_SHARES_RATIO":8.8522,"EQUITY_TYPE":"董事","HOLD_IDENTITY":"受控制企业权益"},{"HOLDER_NAME":"MIH Internet Holdings B.V.","REPORT_DATE":"2026-06-30 00:00:00","TOTAL_SHARES":2055231800,"TOTAL_SHARES_RATIO":22.6043,"EQUITY_TYPE":"股东","HOLD_IDENTITY":"实益拥有人"}]}}
    """
    let hkRows = CliRemoteFetcher.parseHkHolders(Data(hkHoldJSON.utf8))
    let hkParseOK = hkRows.count == 2 && hkRows[0].name == "MIH Internet Holdings B.V."
        && hkRows[0].ratio == 22.6043 && hkRows[0].shares == 2_055_231_800
        && hkRows[0].kind == "股东" && hkRows[0].identity == "实益拥有人"
        && hkRows[0].date == "2026-06-30"
    let hkLines = CliRemoteFormat.holders(hkRows, name: "腾讯控股", topOnly: true)
    let hkFmtOK = (hkLines.first?.text.contains("主要股东权益") == true)
        && CliSource.hkHolders.contains("港股 F10")
        && hkLines.contains { $0.text.contains("股东·实益拥有人") }
        && !hkLines.contains { $0.text.contains("未获取到股东数据") }
    print("[\(hkParseOK && hkFmtOK ? "PASS" : "FAIL")] CLI 港股股东权益 — 解析\(hkRows.count)条 / 权益性质标注 / 来源")

    // 6) 本地命令：对真实 store 执行 quote/watch，输出合理
    let cliStore = BridgeStore(fileURL: bridgeURL,
        defaults: UserDefaults(suiteName: "qt.cli.\(UUID().uuidString)")!)
    let qRes = CliLocalExecutor.quote("hk00700", store: cliStore)
    let qOK = qRes.lines.count >= 4 && qRes.lines[0].text.contains("腾讯") && qRes.lines[0].style == .header
    let wRes = CliLocalExecutor.watch(store: cliStore)
    let wOK = wRes.lines.first?.text.contains("自选股总览") ?? false
    let kRes = CliLocalExecutor.kline("hk00700", period: "day", limit: 10, store: cliStore)
    let kOK = kRes.lines.count >= 3 && kRes.lines[0].text.contains("日K")
    let taRes = CliLocalExecutor.technical("hk00700", store: cliStore)
    let taOK = taRes.lines.contains { $0.text.hasPrefix("MACD") } && taRes.lines.contains { $0.text.hasPrefix("KDJ") }
    print("[\(qOK ? "PASS" : "FAIL")] CLI 本地 q — \(qRes.lines.first?.text ?? "-")")
    print("[\(wOK ? "PASS" : "FAIL")] CLI 本地 watch — \(wRes.lines.first?.text ?? "-")")
    print("[\(kOK ? "PASS" : "FAIL")] CLI 本地 kline — \(kRes.lines.first?.text ?? "-")")
    print("[\(taOK ? "PASS" : "FAIL")] CLI 本地 ta — MACD/KDJ 输出")

    // 7) v2.65 盘中 K线尾根同步的 live 补丁（新旧 live.json 双向兼容）
    let intradayPatchJSON = """
    {"captured_at":"2026-11-23T10:56:57+08:00","source":"腾讯公开行情接口","market_status":"沪深交易中","quotes":{},"minutes":{},"news":{},"kline_revision":1763885817,"kline_codes":["hk00700","sh600036"]}
    """
    let legacyPatchJSON = """
    {"captured_at":"2026-11-20T12:12:28+08:00","source":"腾讯公开行情接口","market_status":"沪深休市","quotes":{},"minutes":{},"news":{}}
    """
    let newPatch = try? JSONDecoder().decode(LivePatch.self, from: Data(intradayPatchJSON.utf8))
    let oldPatch = try? JSONDecoder().decode(LivePatch.self, from: Data(legacyPatchJSON.utf8))
    let patchOK = newPatch?.klineRevision == 1_763_885_817
        && newPatch?.klineCodes?.count == 2
        && oldPatch?.klineRevision == nil && oldPatch?.klineCodes == nil
    print("[\(patchOK ? "PASS" : "FAIL")] 盘中K线补丁 — revision 解析 / 旧格式兼容")

    // 8) v2.66 右上角工具栏顺序：归一化 / 移动 / 持久化
    let normalized = ToolbarOrdering.normalize(["cli", "bogus", "cli", "help"])
    let normOK = normalized == [.cli, .help, .rank, .marketNews]
        && ToolbarOrdering.normalize(["rank"]) == ToolbarOrdering.defaultOrder
    print("[\(normOK ? "PASS" : "FAIL")] 工具栏顺序归一化 — 过滤/去重/补齐新按钮")

    let tbDefaults = UserDefaults(suiteName: "qt.toolbar.\(UUID().uuidString)")!
    let fresh = ToolbarOrdering.load(from: tbDefaults)
    let moved = ToolbarOrdering.moving(fresh, from: 0, to: 2)
    ToolbarOrdering.save(moved, to: tbDefaults)
    let reloaded = ToolbarOrdering.load(from: tbDefaults)
    let same = ToolbarOrdering.moving(moved, from: 1, to: 1)
        == ToolbarOrdering.moving(moved, from: 9, to: 0)
    let tbOK = fresh == ToolbarOrdering.defaultOrder && moved == [.cli, .marketNews, .rank, .help]
        && reloaded == moved && same
    print("[\(tbOK ? "PASS" : "FAIL")] 工具栏顺序持久化 — 拖拽落位/重启恢复/越界保护")

    // 9) v2.67 港股财务 ROE / 数据源标注 / 新闻可点击载荷
    let hkFundJSON = """
    {"result":{"data":[{"REPORT_TYPE":"2026年三季报","REPORT_DATE":"2026-09-30 00:00:00","ROE_AVG":15.0251,"ROE_YEARLY":20.0335,"GROSS_PROFIT_RATIO":56.7895,"DEBT_ASSET_RATIO":44.6911,"OPERATE_INCOME_YOY":9.1827,"HOLDER_PROFIT_YOY":6.6904,"BASIC_EPS":19.697,"BPS":133.2485,"OPERATE_INCOME":608579000000,"HOLDER_PROFIT":177727000000,"NET_PROFIT_RATIO":29.9892}]}}
    """
    let hkFund = CliRemoteFetcher.parseHkFundamentals(Data(hkFundJSON.utf8))
    let hkFundOK = hkFund?.period == "2026年三季报" && hkFund?.roe == 15.0251
        && hkFund?.grossMargin == 56.7895 && hkFund?.debtRatio == 44.6911
        && hkFund?.revenueGrowth == 9.1827 && hkFund?.eps == 19.697
    let hkRoeLines = hkFund.map {
        CliRemoteFormat.roe($0, name: "腾讯控股", derived: "12.72%（PB 1.57 / PE 12.34）", isHK: true)
    } ?? []
    let hkRoeOK = hkRoeLines.contains { $0.text.contains("平均净资产收益率") && $0.text.contains("15.03%") }
        && hkRoeLines.contains { $0.text.contains("PB/PE 推导交叉验证") }
    let derivedLines = CliRemoteFormat.derivedRoe(name: "腾讯控股", pe: 12.34, pb: 1.57, time: "2026-11-23")
    let derivedOK = derivedLines[1].text.contains("12.72%") && derivedLines[1].text.contains("PB / PE")
    print("[\(hkFundOK && hkRoeOK && derivedOK ? "PASS" : "FAIL")] 港股财务 ROE — F10 指标 / 平均口径 / PB·PE 推导")

    let srcOK = qRes.source == CliSource.quote && kRes.source == CliSource.quote
        && wRes.source == CliSource.quote && !CliSource.quote.isEmpty
    let nRes = CliLocalExecutor.news("hk00700", store: cliStore)
    let newsClickOK = nRes.source == CliSource.news && nRes.lines.contains { $0.news != nil }
    let roFallback = CliLocalExecutor.derivedRoe("hk00700", store: cliStore)
    let roFallbackOK = roFallback.source == CliSource.derivedRoe
        && roFallback.lines.contains { $0.text.contains("PB / PE") }
    print("[\(srcOK && newsClickOK && roFallbackOK ? "PASS" : "FAIL")] CLI 数据源标注 / 新闻载荷 / ro 兜底")

    // 美股 hold：ticker 提取 + Nasdaq 机构持股解析 + 格式化 + 数据源
    let usTickOK = CliRemoteFetcher.usTicker("usaapl") == "AAPL"
        && CliRemoteFetcher.usTicker("uscoin") == "COIN"
        && CliRemoteFetcher.usTicker("sh600036") == nil
        && CliRemoteFetcher.usTicker("hk00700") == nil
    let nasJSON = """
    {"data":{"ownershipSummary":{"SharesOutstandingPCT":{"value":"76.83%"},"TotalHoldingsValue":{"value":"$3,824,645"},"ShareoutstandingTotal":{"value":"14,532"}},"activePositions":{"rows":[{"positions":"Increased Positions","holders":"2,693","shares":"277,614,917"},{"positions":"Decreased Positions","holders":"3,432","shares":"227,543,682"},{"positions":"Held Positions","holders":"397","shares":"10,659,733,509"},{"positions":"Total Institutional Shares","holders":"6,522","shares":"11,164,892,108"}]},"newSoldOutPositions":{"rows":[{"positions":"New Positions","holders":"187","shares":"41,027,751"},{"positions":"Sold Out Positions","holders":"87","shares":"9,335,923"}]}}}
    """
    let usSum = CliRemoteFetcher.parseUsHolders(Data(nasJSON.utf8), ticker: "AAPL")
    let usSumOK = usSum?.institutionalPct == "76.83%" && usSum?.totalHolders == "6,522"
        && usSum?.increased.holders == "2,693" && usSum?.soldOut.holders == "87"
    let usLines = usSum.map { CliRemoteFormat.usHolders($0, name: "苹果") } ?? []
    let usFmtOK = usLines.contains { $0.text.contains("76.83%") }
        && usLines.contains { $0.text.contains("增持") } && usLines.contains { $0.text.contains("清仓") }
    print("[\(usTickOK && usSumOK && usFmtOK && !CliSource.usHolders.isEmpty ? "PASS" : "FAIL")] 美股机构持股 — ticker/解析/格式化/数据源")

    // 美股 fa/ro：Nasdaq financials 解析（数值清洗 / 负债率与增速推导 / 格式化 / 数据源）
    let usFinJSON = """
    {"data":{"incomeStatementTable":{"headers":{"value2":"9/26/2026"},"rows":[{"value1":"Total Revenue","value2":"$478,834,000","value3":"$416,161,000"},{"value1":"Net Income","value2":"$132,175,000","value3":"$112,010,000"}]},"balanceSheetTable":{"rows":[{"value1":"Total Liabilities","value2":"$292,455,000"},{"value1":"Total Assets","value2":"$404,548,000"}]},"financialRatiosTable":{"rows":[{"value1":"Gross Margin","value2":"48.78559%"},{"value1":"Profit Margin","value2":"27.60351%"},{"value1":"After Tax ROE","value2":"117.91548%"}]}}}
    """
    let usFund = CliRemoteFetcher.parseUsFundamentals(Data(usFinJSON.utf8))
    let usFundOK = usFund?.roe == 117.91548 && usFund?.grossMargin == 48.78559
        && usFund?.netMargin == 27.60351
        && usFund?.debtRatio != nil && abs(usFund!.debtRatio! - 72.29) < 0.15   // 292455/404548
        && usFund?.revenueGrowth != nil && abs(usFund!.revenueGrowth! - 15.06) < 0.15 // (478834-416161)/416161
    let usFaLines = usFund.map { CliRemoteFormat.fundamentals($0, name: "苹果", isHK: false) } ?? []
    let usRoLines = usFund.map { CliRemoteFormat.roe($0, name: "苹果", marketNote: "Nasdaq 口径 After Tax ROE") } ?? []
    let usFaFmtOK = usFaLines.contains { $0.text.contains("毛利率") }
        && usRoLines.contains { $0.text.contains("Nasdaq 口径 After Tax ROE") }
    print("[\(usFundOK && usFaFmtOK && !CliSource.usFundamentals.isEmpty ? "PASS" : "FAIL")] 美股财务 fa/ro — Nasdaq 解析/负债率增速推导/口径")
}
