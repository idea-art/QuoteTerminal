import Foundation
import Combine
import Darwin

/// Offline seed store (CLI verifier + fallback).
public struct SeedStore {
    let seed: Seed

    init(bundle: Bundle = Bundle.module) throws {
        guard let url = bundle.url(forResource: "seed", withExtension: "json") else {
            throw DataError.seedNotFound
        }
        let data = try Data(contentsOf: url)
        do { self.seed = try JSONDecoder().decode(Seed.self, from: data) }
        catch { throw DataError.decodeFailed(error.localizedDescription) }
    }

    func ascendingBars(_ code: String) -> [Bar] {
        (seed.klines[code] ?? []).sorted { $0.date < $1.date }
    }
}

/// v3.19：全量解码闸门状态机（纯逻辑，供 BridgeStore 与回归测试共用）。
/// 修复两类「进程活着但数据悄悄过期」的缺陷：
///  1) 解码进行中到达的新版本不再被直接丢弃，记为 pending，结束后补跑；
///  2) 解码失败不把指纹记入成功集合，允许同一版本下次重试（坏文件自愈）。
public struct DecodeGate {
    public enum Verdict: Equatable { case proceed, duplicate, busy }

    public private(set) var inFlight = false
    public private(set) var successFingerprints: [String] = []
    public private(set) var pendingFingerprint: String?
    public private(set) var consecutiveFailures = 0
    public let limit: Int

    public init(limit: Int = 8) { self.limit = limit }

    public mutating func begin(_ fp: String?) -> Verdict {
        if inFlight {
            if let fp { pendingFingerprint = fp }   // 覆盖式：只保留最新版本
            return .busy
        }
        if let fp, successFingerprints.contains(fp) { return .duplicate }
        inFlight = true
        return .proceed
    }

    /// 结束一次解码；返回值非 nil 表示需要补跑，数值为建议延迟秒数。
    @discardableResult
    public mutating func end(_ fp: String?, success: Bool) -> Double? {
        inFlight = false
        if success {
            consecutiveFailures = 0
            if let fp, !successFingerprints.contains(fp) {
                successFingerprints.append(fp)
                if successFingerprints.count > limit {
                    successFingerprints.removeFirst(successFingerprints.count - limit)
                }
            }
        } else {
            consecutiveFailures += 1
        }
        guard let pending = pendingFingerprint else { return nil }
        pendingFingerprint = nil
        if successFingerprints.contains(pending) { return nil }
        if pending == fp && success { return nil }
        return retryDelay
    }

    /// 失败越多退避越久，封顶 2 秒；成功路径固定 80ms（用于合并连续写入）。
    public var retryDelay: Double {
        guard consecutiveFailures > 0 else { return 0.08 }
        return min(0.08 * pow(2.0, Double(min(consecutiveFailures, 5))), 2.0)
    }
}

/// Live bridge store: loads bridge.json written by the agent from the 自选股 MCP channel,
/// and watches the file for changes so SwiftUI updates in near-real-time.
public final class BridgeStore: ObservableObject {
    /// v2.56：进程级单例。
    ///
    /// 每个 BridgeStore 实例都会注册一个**目录级**文件监听器；一旦同时存在多个实例
    /// （例如视图被重建导致 @StateObject 重新求值），同一次 bridge.json 写入会被
    /// N 个监听器各自响应 → N 次**并发**全量解码。
    /// 实测（探针日志）：同一毫秒内 `reload.enter` 出现 3 次，内存峰值从 ~100MB
    /// 放大到 **470MB**（11MB JSON × 3 路并发物化）。单例化后只剩一个监听器。
    public static let shared = BridgeStore()

    @Published public private(set) var bridge: Bridge?
    @Published public private(set) var lastError: String?
    @Published public private(set) var lastUpdate: Date?

    private let fileURL: URL
    private let liveFileURL: URL
    private var source: DispatchSourceFileSystemObject?
    /// 监听的是 bridge.json 所在「目录」的文件描述符，而非文件本身：
    /// 写入端用 os.replace 原子替换文件 inode，文件 fd 会指向被替换掉的旧 inode，
    /// 之后的新写入再也不会触发旧 fd（fcntl 对未关闭 fd 仍返回有效，检测不到）。
    /// 目录 fd 则始终有效，目录项变化（创建临时文件 / rename）都会触发事件。
    /// live.json 与 bridge.json 同目录，共用这个 fd。
    private var dirFD: Int32 = -1
    /// 两个文件的 (mtime, size) 指纹。bridge 全量变化→reload（清K线缓存）；
    /// live 轻量变化→增量 patch（不清缓存）。目录里 payload 等也在写，指纹未变则跳过。
    private let fingerprintLock = NSLock()
    private var _lastFingerprint: String?
    private var lastFingerprint: String? {
        get { fingerprintLock.lock(); defer { fingerprintLock.unlock() }; return _lastFingerprint }
        set { fingerprintLock.lock(); _lastFingerprint = newValue; fingerprintLock.unlock() }
    }
    private var _lastLiveFingerprint: String?
    private var lastLiveFingerprint: String? {
        get { fingerprintLock.lock(); defer { fingerprintLock.unlock() }; return _lastLiveFingerprint }
        set { fingerprintLock.lock(); _lastLiveFingerprint = newValue; fingerprintLock.unlock() }
    }
    /// v2.65：盘中 K线尾根写 SQLite 后，刷新进程在 live.json 递增此版本号。
    /// 只有版本号变化才清对应标的的 K线缓存（避免每 15s 无谓重算指标）。
    private var _lastKlineRevision: Int?
    private var lastKlineRevision: Int? {
        get { fingerprintLock.lock(); defer { fingerprintLock.unlock() }; return _lastKlineRevision }
        set { fingerprintLock.lock(); _lastKlineRevision = newValue; fingerprintLock.unlock() }
    }

    public init(fileURL: URL? = nil, defaults: UserDefaults? = nil, sqlitePath: URL? = nil) {
        MemProbe.bump("store.init")
        // 统一走 ProjectPaths：支持环境变量覆盖，迁移工作区时无需改源码。
        // 传入 Bundle.main.bundleURL：自包含部署版优先读 bundle 内 Resources/bridge，
        // 开发态（bundle 内无 bridge）自动回退工作区，显式 fileURL 的测试实例不受影响。
        let resolved = fileURL ?? ProjectPaths.bridgeFile(bundleURL: Bundle.main.bundleURL)
        self.fileURL = resolved
        // live.json 与 bridge.json 同目录（共用目录 fd）；自定义 fileURL 的测试/沙盒实例
        // 也在其同目录找 live.json，找不到就静默跳过，天然隔离于真实项目数据。
        self.liveFileURL = resolved.deletingLastPathComponent()
            .appendingPathComponent("live.json")
        self.defaults = defaults ?? .standard
        // 显式 sqlitePath 的测试实例可指向临时库；生产用 ProjectPaths 解析 bundle 内 DB。
        self.sqlite = SQLiteStore(dbPath: sqlitePath, bundleURL: Bundle.main.bundleURL)
        reloadSync()
        startWatching()
        startMemoryPressureWatch()
    }

    /// macOS 内存压力源：系统内存吃紧时主动释放派生缓存，避免被 jetsam 或整体卡顿。
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private func startMemoryPressureWatch() {
        let src = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global())
        src.setEventHandler { [weak self] in
            guard let self else { return }
            DispatchQueue.main.async { self.clearDerivedCaches() }
        }
        src.resume()
        memoryPressureSource = src
    }

    deinit {
        stopWatching()
        memoryPressureSource?.cancel()
    }

    /// 全量重载：bridge.json 结构变化（增删自选 / K线上新）时调用，清空派生缓存。
    ///
    /// v2.56：解码去重。
    /// 目录级监听器对「同一次写入」可能触发多次（多实例 / 连续写入 / 事件合并失败），
    /// 每次都全量解码 11MB JSON 会让内存峰值按次数线性放大。
    /// 这里用进程级闸门保证：**同一时刻只有一路解码在跑**，且**同一文件版本只解码一次**。
    /// 递增的版本号：每次「全量重载」在主线程替换 bridge 时 +1。
    /// live patch 在后台取快照、主线程落盘前比对 generation，过期则丢弃，
    /// 避免旧 patch 覆盖 reload 的新结构（增删自选 / K线替换）。
    private let generationLock = NSLock()
    private var _generation: UInt64 = 0
    private var generation: UInt64 {
        get { generationLock.lock(); defer { generationLock.unlock() }; return _generation }
    }
    private func bumpGeneration() {
        generationLock.lock(); _generation &+= 1; generationLock.unlock()
    }

    public func reload() {
        let fp = fingerprint(of: fileURL)
        switch Self.beginDecode(fp) {
        case .duplicate:
            MemProbe.log("reload.skipped[duplicate]")
            return
        case .busy:
            // v3.19：不再直接丢弃。beginDecode 已把新版本记入 pending，
            // 当前解码结束时 endDecode 会返回补跑延迟。
            MemProbe.log("reload.skipped[busy→pending]")
            return
        case .proceed:
            break
        }
        do {
            MemProbe.log("reload.enter")
            let data = try Data(contentsOf: fileURL)
            MemProbe.log("reload.dataLoaded(\(data.count / 1024)KB)")
            let decoded = try decodeBridge(data)
            MemProbe.log("reload.decoded")
            let liveFP = fingerprint(of: liveFileURL)
            DispatchQueue.main.async {
                MemProbe.log("reload.main.begin")
                self.clearDerivedCaches()
                MemProbe.log("reload.cachesCleared")
                self.bridge = decoded
                self.bumpGeneration()          // v3.19：结构换代，令在飞的旧 patch 失效
                MemProbe.log("reload.bridgeAssigned")
                self.lastFingerprint = fp
                // full 轮 build_bridge 会同时写 bridge/live，两者一致；同步 live 指纹避免多 patch 一次。
                if let liveFP { self.lastLiveFingerprint = liveFP }
                self.lastError = nil
                self.lastUpdate = Date()
                MemProbe.log("reload.main.end")
                // 观察 SwiftUI 因 @Published 变化而重渲染后的内存落点
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    MemProbe.log("reload.after+350ms")
                }
            }
            // 成功才记指纹；若解码期间有新版本到达，返回补跑延迟。
            if let retry = Self.endDecode(fp, success: true) { scheduleRetry(after: retry) }
        } catch {
            // v3.19：失败不记指纹 → 允许同版本下次重试（坏文件自愈）。
            let retry = Self.endDecode(fp, success: false)
            DispatchQueue.main.async {
                self.lastError = "\(error.localizedDescription) @ \(self.fileURL.path)"
            }
            if let retry { scheduleRetry(after: retry) }
        }
    }

    /// 补跑被 in-flight 挡下的新版本。用 instance 队列 + 指数退避，避免坏文件时忙循环。
    private func scheduleRetry(after delay: Double) {
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            MemProbe.log("reload.retry[pending]")
            self.reload()
        }
    }

    // MARK: - 进程级解码闸门（v2.56 引入，v3.19 修复丢更新）

    private static let decodeGate = NSLock()
    private static var gate = DecodeGate()

    private static func beginDecode(_ fp: String?) -> DecodeGate.Verdict {
        decodeGate.lock(); defer { decodeGate.unlock() }
        return gate.begin(fp)
    }

    @discardableResult
    private static func endDecode(_ fp: String?, success: Bool) -> Double? {
        decodeGate.lock(); defer { decodeGate.unlock() }
        return gate.end(fp, success: success)
    }

    /// 增量补丁：只替换高频动态字段，不触碰 klines、不清 K线聚合缓存（关键性能点）。
    /// v3.19 竞态修复：
    ///   旧实现在后台线程读 `bridge` 快照、合并后异步写回；若期间 reload 已完成并替换
    ///   bridge（增删自选/K线换代），旧 patch 会把新结构整个覆盖掉，且 generation 回退。
    ///   新实现后台只解码 patch 并捕获 generation，主线程落盘前校验：
    ///     - 结构换代（gen 不同）→ 丢弃过期 patch，下一次 live 写入会自然触发新 patch；
    ///     - 未换代 → 以「主线程当前 bridge」为基准合并，绝不写回后台旧快照。
    private func applyLivePatch() {
        MemProbe.log("livePatch.enter")
        guard let patch = decodeLivePatch() else { return }
        let fp = fingerprint(of: liveFileURL)
        let revisionChanged = patch.klineRevision != nil && patch.klineRevision != lastKlineRevision
        let klineCodes = revisionChanged ? (patch.klineCodes ?? []) : []
        // 后台捕获 generation（仅读，不访问 bridge 的可变内容）
        let capturedGen = generation
        DispatchQueue.main.async {
            guard capturedGen == self.generation else {
                MemProbe.log("livePatch.dropped[staleGen \(capturedGen)!=\(self.generation)]")
                return
            }
            // 关键：基准取主线程当前 bridge，而非后台快照。
            guard var merged = self.bridge else { return }
            merged.quotes = patch.quotes
            merged.minutes = patch.minutes
            merged.news = patch.news
            merged.captured_at = patch.captured_at
            merged.source = patch.source
            merged.market_status = patch.market_status
            // K线尾根更新只清受影响标的的派生缓存；普通报价轮缓存原样保留。
            if revisionChanged {
                if !klineCodes.isEmpty { self.clearKlineCaches(for: klineCodes) }
                self.lastKlineRevision = patch.klineRevision
            }
            self.bridge = merged         // @Published 触发 UI 刷新
            self.lastLiveFingerprint = fp
            self.lastError = nil
            self.lastUpdate = Date()
            MemProbe.log("livePatch.assigned")
        }
    }

    private func decodeLivePatch() -> LivePatch? {
        guard let data = try? Data(contentsOf: liveFileURL),
              let patch = try? JSONDecoder().decode(LivePatch.self, from: data) else { return nil }
        return patch
    }

    /// 同步加载，供初始化与无 runloop 的无头测试使用。先读全量基线，再叠加轻量补丁。
    public func reloadSync() {
        do {
            let data = try Data(contentsOf: fileURL)
            bridge = try decodeBridge(data)
            clearDerivedCaches()
            lastFingerprint = fingerprint(of: fileURL)
            lastError = nil
            lastUpdate = Date()
        } catch {
            lastError = "\(error.localizedDescription) @ \(fileURL.path)"
        }
        // 启动时 live.json 往往比 bridge.json 新（15s 轮只写 live），立即叠加一次。
        if var base = bridge, let patch = decodeLivePatch() {
            base.quotes = patch.quotes
            base.minutes = patch.minutes
            base.news = patch.news
            base.captured_at = patch.captured_at
            base.source = patch.source
            base.market_status = patch.market_status
            bridge = base
            lastLiveFingerprint = fingerprint(of: liveFileURL)
            lastKlineRevision = patch.klineRevision
        }
    }

    // MARK: - 解码策略（v2.56 内存峰值治理）

    /// 全量解码 bridge.json（含约 10 万根 K 线）。
    /// 实测：11.1MB / 101,953 根 → 解码峰值 +43MB，耗时 0.26s。
    private func decodeFullBridge(_ data: Data) throws -> Bridge {
        try JSONDecoder().decode(BridgeWithKlines.self, from: data).bridge
    }

    /// 按数据源可用性选择解码路径：
    /// - SQLite 可用且覆盖全部基线自选 → **轻量解码**（跳过 K 线解析），
    ///   K 线改为按需从 DB 读取（v2.50 起的主路径），峰值再降约 8MB；
    /// - SQLite 不可用或覆盖不全 → 全量解码（降级路径，功能零损失）。
    ///
    /// 覆盖判定放在解码期一次完成，避免运行期出现「某标的突然没数据」。
    private func decodeBridge(_ data: Data) throws -> Bridge {
        guard sqlite.isAvailable else {
            MemProbe.log("decodeBridge.full[sqlite-unavailable]")
            return try decodeFullBridge(data)
        }
        let light = try JSONDecoder().decode(Bridge.self, from: data)
        let dbCodes = Set(sqlite.klineCodes())
        // 基线自选是 K 线的完整消费面（用户新增标的走 refresh 信号补齐，不在 bridge.json 内）。
        let needed = Set(light.watchlist.map(\.code))
        if needed.isSubset(of: dbCodes) {
            MemProbe.log("decodeBridge.light[db-covers=\(dbCodes.count)]")
            return light
        }
        MemProbe.log("decodeBridge.full[db-missing=\(needed.subtracting(dbCodes).sorted())]")
        return try decodeFullBridge(data)
    }

    /// 文件的轻量指纹：设备号 + inode + 纳秒级修改时间 + 字节数。
    /// v3.19：原 (mtime秒, size) 在「同秒同大小不同内容」的连续写入下会碰撞，导致
    /// 后一次更新被当成同一版本跳过（行情静默停更）。原子替换写入必换 inode，
    /// 同一 inode 的原地写入则由纳秒 mtime + size 区分，三者联合消除碰撞。
    public static func fingerprint(of url: URL) -> String? {
        var statInfo = stat()
        guard stat(url.path, &statInfo) == 0 else { return nil }
        let mtime = statInfo.st_mtimespec
        return "\(statInfo.st_dev)-\(statInfo.st_ino)-\(mtime.tv_sec).\(mtime.tv_nsec)-\(statInfo.st_size)"
    }
    private func fingerprint(of url: URL) -> String? { Self.fingerprint(of: url) }

    private func startWatching() {
        // 监视目录而非文件：os.replace 会换掉文件 inode，监视文件 fd 只能收到一次事件。
        let dir = fileURL.deletingLastPathComponent()
        dirFD = open(dir.path, O_EVTONLY)
        guard dirFD >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: dirFD, eventMask: [.write, .rename], queue: .global()
        )
        src.setEventHandler { [weak self] in
            guard let self else { return }
            // debounce：一次 full rebuild 会连续写 payload / bridge / live，短延迟合并事件。
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self else { return }
                let bFP = self.fingerprint(of: self.fileURL)
                let lFP = self.fingerprint(of: self.liveFileURL)
                if let bFP, bFP != self.lastFingerprint {
                    self.reload()          // 结构变化：全量 + 清缓存
                } else if let lFP, lFP != self.lastLiveFingerprint {
                    self.applyLivePatch()  // 高频变化：增量 patch，不清缓存
                }
            }
        }
        src.resume()
        source = src
    }

    private func stopWatching() {
        source?.cancel()
        if dirFD >= 0 { close(dirFD); dirFD = -1 }
        source = nil
    }

    // MARK: - 自选股本地增删（UserDefaults 持久化，覆盖桥接基线）
    private let addedKey = "QuoteTerminal.addedWatchlist"
    private let removedKey = "QuoteTerminal.removedCodes"
    /// v3.04：CLI 隐藏缓存组。这些代码复用 addedWatchlist 通道（Python 刷新器照常抓
    /// 行情/K线/新闻/分时，基本面缓存也照常刷新），但用本集合标记后**不出现在侧栏**。
    /// 目的是让 CLI 能查询任意代码：首次 CLI 查询即静默登记到隐藏组并触发抓数。
    private let cliHiddenKey = "QuoteTerminal.cliHiddenCodes"
    private let defaults: UserDefaults
    /// v2.50 SQLite 数据源：K线按需读取，避免全量 decode 6MB bridge.json 的内存峰值。
    private let sqlite: SQLiteStore
    /// DB 可用时才走按需 K线路径；否则完全走 JSON（降级保证功能零损失）。
    private var useSQLiteKlines: Bool { sqlite.isAvailable }

    private var addedItems: [WatchItem] {
        get {
            guard let data = defaults.data(forKey: addedKey),
                  let arr = try? JSONDecoder().decode([WatchItem].self, from: data) else { return [] }
            return arr
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) { defaults.set(data, forKey: addedKey) }
        }
    }
    private var removedCodes: [String] {
        get { defaults.stringArray(forKey: removedKey) ?? [] }
        set { defaults.set(newValue, forKey: removedKey) }
    }
    /// v3.04：被标记为「CLI 隐藏缓存」的代码集合。
    private var cliHiddenCodes: Set<String> {
        get { Set(defaults.stringArray(forKey: cliHiddenKey) ?? []) }
        set { defaults.set(Array(newValue), forKey: cliHiddenKey) }
    }

    /// 合并后的自选列表 = 桥接基线 - 用户删除 + 用户添加（去重、保持顺序）
    /// v3.04：CLI 隐藏缓存代码虽然也在 addedItems 里（供刷新器抓数），但从展示列表排除。
    public var watchlist: [WatchItem] {
        let base = bridge?.watchlist ?? []
        let removed = Set(removedCodes)
        let hidden = cliHiddenCodes
        let added = addedItems
        var result = base.filter { !removed.contains($0.code) }
        let existing = Set(result.map(\.code))
        result.append(contentsOf: added.filter {
            !existing.contains($0.code) && !removed.contains($0.code) && !hidden.contains($0.code)
        })
        return result
    }

    /// v3.04：含隐藏缓存的全部代码（自选 + CLI 隐藏组），供刷新信号使用。
    /// 刷新器必须抓隐藏组的数据，CLI 才能查询任意代码。
    private var allFetchCodes: [String] {
        let visible = Set(watchlist.map(\.code))
        return visible.union(cliHiddenCodes).subtracting(removedCodes).sorted()
    }

    /// v3.04：某代码是否为「已登记的可见自选或 CLI 隐藏缓存」。
    public func isKnownCode(_ code: String) -> Bool {
        let c = code.lowercased()
        return watchlist.contains { $0.code.lowercased() == c } || cliHiddenCodes.contains(c)
    }

    /// v3.04：代码展示名——先查可见自选，再查实时快照 name，最后查隐藏缓存登记名。
    public func displayName(for code: String) -> String? {
        let c = code.lowercased()
        if let w = watchlist.first(where: { $0.code.lowercased() == c }), !w.name.isEmpty { return w.name }
        if let q = quote(c), !q.name.isEmpty { return q.name }
        if let a = addedItems.first(where: { $0.code == c }), !a.name.isEmpty { return a.name }
        return nil
    }

    public func addWatch(code: String, name: String?, market: String?) {
        // 裸美股 ticker（如 ANT / AAPL）补 us 前缀；带市场前缀的仅去交易所后缀。
        // 否则 "ant" 会被当作无市场代码，行情接口返回空 → "该自选股无行情数据"。
        let c = SymbolSearch.normalize(code)
        // v3.15 防线：禁止中文名/非 ASCII 串被当成代码写入自选，
        // 否则刷新器构造行情 URL 时 ASCII 编码失败，整轮刷新中断。
        guard CliLocalExecutor.isPlausibleCode(c) else { return }
        var items = addedItems
        // 若原本是"删除的基线项"，先撤销删除
        let rm = removedCodes.filter { $0 != c }
        removedCodes = rm
        // v3.39：若该代码此前被 CLI 查询登记进「隐藏缓存组」，显式加入自选股时
        // 必须从隐藏集撤销，否则 watchlist 计算仍会把它从侧栏排除——表现就是
        // "添加成功但列表里看不到"（典型：CLI 查过 fa hk01910 新秀丽后再加入自选）。
        var hidden = cliHiddenCodes
        hidden.remove(c)
        cliHiddenCodes = hidden
        // 用桥接/种子里的已知名称回填
        let known = bridge?.watchlist.first { $0.code == c }
        let item = WatchItem(code: c,
                             name: (name?.isEmpty == false ? name! : known?.name) ?? c.uppercased(),
                             market: (market?.isEmpty == false ? market! : known?.market) ?? inferMarket(c))
        if let idx = items.firstIndex(where: { $0.code == c }) {
            // 隐藏缓存登记时 name 常是裸代码（如 HK01910）；显式添加带回真名时刷新它。
            if name?.isEmpty == false, items[idx].name == c.uppercased() {
                items[idx] = WatchItem(code: c, name: item.name, market: item.market)
            }
        } else {
            items.append(item)
        }
        addedItems = items
        signalRefresh(reason: "add", codes: [c])   // 即时补 K线/分时，不等 15s 轮询
        // v2.75：新增自选股即后台抓取基本面并写本地缓存，右键打开时秒显、不再依赖网页。
        Task.detached(priority: .utility) {
            _ = await FundamentalsCache.shared.refresh(code: c, name: item.name)
        }
        objectWillChange.send()
    }

    /// v3.04：把 CLI 查询过的代码静默登记到「隐藏缓存组」。
    /// - 复用 addedWatchlist 通道：刷新器 effective_codes() 会像自选股一样抓报价/K线/新闻/分时；
    /// - 同时写入 cliHiddenCodes：侧栏/CliLocalExecutor.watch 不展示；
    /// - 立即写刷新信号，让该标的秒级补数（不等 15s 轮询）；
    /// - 后台抓基本面缓存，与新增自选股同待遇。
    /// - 返回 true 表示这是首次登记（调用方可据此提示用户"正在抓取"）。
    @discardableResult
    public func registerCliCache(code: String, name: String?, market: String?) -> Bool {
        let c = SymbolSearch.normalize(code)
        // v3.15 防线：CLI 中文名不能进隐藏缓存组（会污染刷新器代码清单）。
        guard CliLocalExecutor.isPlausibleCode(c) else { return false }
        let wasKnown = isKnownCode(c)
        if wasKnown && hasData(c) { return false }
        var items = addedItems
        let known = bridge?.watchlist.first { $0.code == c }
        let item = WatchItem(code: c,
                             name: (name?.isEmpty == false ? name! : known?.name) ?? c.uppercased(),
                             market: (market?.isEmpty == false ? market! : known?.market) ?? inferMarket(c))
        if !items.contains(where: { $0.code == c }) { items.append(item) }
        addedItems = items
        var hidden = cliHiddenCodes
        hidden.insert(c)
        cliHiddenCodes = hidden
        signalRefresh(reason: "cli_cache_add", codes: [c])
        Task.detached(priority: .utility) {
            _ = await FundamentalsCache.shared.refresh(code: c, name: item.name)
        }
        objectWillChange.send()
        return !wasKnown
    }

    public func removeWatch(code: String) {
        let c = code.lowercased()
        // 添加项直接移除；基线项记入删除集合
        addedItems = addedItems.filter { $0.code != c }
        let isBase = (bridge?.watchlist ?? []).contains { $0.code == c }
        if isBase {
            var rm = Set(removedCodes); rm.insert(c)
            removedCodes = Array(rm)
        }
        signalRefresh(reason: "remove", codes: [c])
        objectWillChange.send()
    }

    /// 自选股批量导入模式：合并去重（默认，保留现有自选）或替换当前可见列表。
    public enum WatchlistImportMode {
        case merge
        case replace
    }

    /// 从 XML / 外部清单批量导入自选股，统一走 addedWatchlist / removedCodes / cliHiddenCodes
    /// 三条既有通道，只写一次刷新信号，避免逐条导入触发 N 轮全量抓取。
    /// - Returns: 实际进入可见列表的代码集合（按导入清单去重、规范化后的结果）。
    @discardableResult
    public func importWatchlist(_ imported: [WatchItem], mode: WatchlistImportMode) -> [String] {
        let baselineByLower = Dictionary(uniqueKeysWithValues:
            (bridge?.watchlist ?? []).map { ($0.code.lowercased(), $0.code) })
        var seen = Set<String>()
        var clean: [WatchItem] = []
        for it in imported {
            let norm = SymbolSearch.normalize(it.code)
            guard CliLocalExecutor.isPlausibleCode(norm) else { continue }
            // 基线中存在仅大小写不同的规范代码时沿用基线写法（如 hkHSCEI：
            // 腾讯行情接口对该指数代码大小写敏感，不能改成全小写）。
            let c = baselineByLower[norm.lowercased()] ?? norm
            let key = c.lowercased()
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            let known = bridge?.watchlist.first { $0.code == c }
            let nm = it.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let mk = it.market.trimmingCharacters(in: .whitespacesAndNewlines)
            clean.append(WatchItem(code: c,
                                   name: nm.isEmpty ? (known?.name ?? c.uppercased()) : nm,
                                   market: mk.isEmpty ? (known?.market ?? inferMarket(c)) : mk))
        }

        var items = addedItems
        var removed = Set(removedCodes)
        var hidden = cliHiddenCodes
        let before = Set(watchlist.map(\.code))

        if mode == .replace {
            // 当前可见项整体撤出：基线项记入 removedCodes，用户添加项从 addedItems 删除
            for code in before {
                removed.insert(code)
                items.removeAll { $0.code == code }
            }
        }
        for it in clean {
            removed.remove(it.code)
            hidden.remove(it.code)
            // 清理历史遗留的大小写变体添加项，避免与基线规范代码并列
            items.removeAll { $0.code.lowercased() == it.code.lowercased() && $0.code != it.code }
            if baselineByLower[it.code.lowercased()] == it.code { continue } // 基线已有，无需重复添加
            if let idx = items.firstIndex(where: { $0.code == it.code }) {
                let old = items[idx]
                if old.name == it.code.uppercased() || old.name.isEmpty {
                    items[idx] = it
                }
            } else {
                items.append(it)
            }
        }
        addedItems = items
        removedCodes = Array(removed)
        cliHiddenCodes = hidden
        signalRefresh(reason: "import_\(mode == .replace ? "replace" : "merge")",
                      codes: clean.map(\.code))

        let after = Set(watchlist.map(\.code))
        let beforeLower = Set(before.map { $0.lowercased() })
        let newlyAdded = clean.map(\.code).filter { !beforeLower.contains($0.lowercased()) && after.contains($0) }
        if !newlyAdded.isEmpty {
            Task.detached(priority: .utility) {
                for code in newlyAdded {
                    _ = await FundamentalsCache.shared.refresh(code: code)
                }
            }
        }
        objectWillChange.send()
        return clean.map(\.code).filter { after.contains($0) }
    }

    /// 增删自选后写即时刷新信号：常驻刷新进程在每秒检查点检测到 mtime 变新，
    /// 立即跑一轮 full（补新股 K线/分时 + 重建 bridge），避免新自选要等 15s 轮询。
    /// 信号文件与 bridge.json 同目录（测试实例指向临时目录，天然隔离）。
    /// UserDefaults 写入是异步落盘，这里显式 synchronize 确保刷新进程读 plist 时看到最新集合。
    private func signalRefresh(reason: String, codes: [String]) {
        defaults.synchronize()
        let url = fileURL.deletingLastPathComponent().appendingPathComponent("_refresh_signal.json")
        var payload: [String: Any] = [
            "reason": reason,
            "codes": codes,
            "ts": ISO8601DateFormatter().string(from: Date()),
        ]
        // v3.04：信号携带"全部需抓取代码"=可见自选 + CLI 隐藏缓存，
        // 让 run_watch_change 给隐藏组补报价/K线，CODES_STATE 也据此同步，
        // 避免下一轮 snapshot 把隐藏代码误判为"删除"而从 live.json 抹掉。
        payload["watchlist"] = allFetchCodes
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else { return }
        // 原子写：刷新进程用 mtime_ns 判定新旧，写一半不能让它读到损坏信号。
        try? data.write(to: url, options: .atomic)
    }

    private func inferMarket(_ code: String) -> String {
        if code.hasPrefix("cm") { return "BULK" }
        if code.hasPrefix("hk") { return "HK" }
        if code.hasPrefix("sh") || code.hasPrefix("sz") { return "A" }
        if code.hasPrefix("us") { return "US" }
        return "?"
    }

    /// 排序/聚合缓存。悬停十字光标时 SwiftUI 会高频重算视图，
    /// 若无缓存，每次都要对 ~2000 根 K 线重新 sorted + aggregate，造成掉帧。
    /// bridge 每次热更新时整体失效（见 reload/reloadSync）。
    private var sortedBarsCache: [String: [Bar]] = [:]
    /// v2.56：有序性已由上游保证时缓存项与 bridge 共享底层存储（几乎不占内存）；
    /// 但 SQLite 路径会产生独立数组，故仍设上限防止长会话累积。
    private let sortedBarsCacheLimit = 64
    private var sortedBarsCacheOrder: [String] = []
    private var aggregatedCache: [String: [Bar]] = [:]
    /// v2.50 内存治理：聚合缓存最多保留 N 个标的，超出淘汰最早插入项。
    /// 每标的 5 种周期 × 2000 根，单项约 0.5MB；上限 24 项≈12MB 可控。
    private let aggregatedCacheLimit = 24
    private var aggregatedCacheOrder: [String] = []
    /// v2.55 指标序列缓存：EMA/KDJ/RSI 计算量随历史长度线性增长，
    /// 悬停会高频触发重绘，故按 (标的|周期|指标) 缓存，避免重复计算。
    private var indicatorCache: [String: IndicatorSeries] = [:]
    private var indicatorCacheOrder: [String] = []
    private let indicatorCacheLimit = 12

    /// v2.63 新股秒开：预填充基线 K 线（基于 App 自抓的真实价格，水平线占位）。
    /// 只在新股真实 K 线尚未从 SQLite/live 到位时使用；真实数据一到即失效清除。
    /// 不写入任何持久化层，纯内存，受长度上限约束。
    private var prefillBarsCache: [String: [Bar]] = [:]
    private let prefillBarsLimit = 12
    private var prefillOrder: [String] = []
    private let prefillLock = NSLock()

    /// 注入预填充基线（App 抓到真实报价后调用）。已有真实 K 线则不注入，避免遮挡。
    public func prefillBars(_ bars: [Bar], for code: String) {
        guard !bars.isEmpty else { return }
        prefillLock.lock(); defer { prefillLock.unlock() }
        // 真实数据已到位 → 不需要预填充
        if useSQLiteKlines, let real = sqlite.klines(for: code), !real.isEmpty { return }
        if let real = bridge?.klines[code], !real.isEmpty { return }
        prefillBarsCache[code] = bars
        prefillOrder.removeAll { $0 == code }
        prefillOrder.append(code)
        if prefillOrder.count > prefillBarsLimit, let oldest = prefillOrder.first {
            prefillBarsCache.removeValue(forKey: oldest)
            prefillOrder.removeFirst()
        }
    }

    /// 该标的当前是否正靠预填充基线撑着（真实 K 线尚未到位）。
    public func isPrefilling(_ code: String) -> Bool {
        prefillLock.lock(); defer { prefillLock.unlock() }
        return prefillBarsCache[code] != nil
    }

    /// 真实 K 线到位后清除预填充（由 reload/applyLivePatch 调用）。
    private func clearPrefillIfRealArrived(_ code: String) {
        prefillLock.lock(); defer { prefillLock.unlock() }
        let hasReal = (useSQLiteKlines && !(sqlite.klines(for: code) ?? []).isEmpty)
            || !(bridge?.klines[code] ?? []).isEmpty
        if hasReal {
            prefillBarsCache.removeValue(forKey: code)
            prefillOrder.removeAll { $0 == code }
        }
    }

    /// v3.45：主动切档后强制失效 K 线派生缓存，并发布一次 lastUpdate 让 SwiftUI 重算
    /// currentBars/chartScene。reload() 的 DecodeGate 可能因「目录监听已先解码」返回
    /// duplicate，此时没有这个显式失效，图表会继续用旧档位的缓存数据，看起来像切档无效。
    public func invalidateKlineCachesAndNotify() {
        if Thread.isMainThread {
            clearDerivedCaches()
            lastUpdate = Date()
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.clearDerivedCaches()
                self.lastUpdate = Date()
            }
        }
    }

    private func clearDerivedCaches() {
        sortedBarsCache.removeAll(keepingCapacity: true)
        sortedBarsCacheOrder.removeAll(keepingCapacity: true)
        aggregatedCache.removeAll(keepingCapacity: true)
        aggregatedCacheOrder.removeAll(keepingCapacity: true)
        indicatorCache.removeAll(keepingCapacity: true)
        indicatorCacheOrder.removeAll(keepingCapacity: true)
    }

    /// v2.65：盘中 K线尾根更新后只失效受影响标的（key 形如 code / code|period / code|period|kind）。
    private func clearKlineCaches(for codes: [String]) {
        for code in Set(codes) {
            sortedBarsCache.removeValue(forKey: code)
            sortedBarsCacheOrder.removeAll { $0 == code }
            for key in Array(aggregatedCache.keys) where key == code || key.hasPrefix(code + "|") {
                aggregatedCache.removeValue(forKey: key)
            }
            for key in Array(indicatorCache.keys) where key == code || key.hasPrefix(code + "|") {
                indicatorCache.removeValue(forKey: key)
            }
            aggregatedCacheOrder.removeAll { $0 == code }
        }
    }

    /// 指标序列（MACD/KDJ/RSI）。无 K线时返回 nil。
    public func indicatorSeries(_ kind: IndicatorKind, code: String,
                                 period: BarPeriod) -> IndicatorSeries? {
        MemProbe.bump("indicator")
        let bars = bars(code, period: period)
        guard !bars.isEmpty else { return nil }
        let key = "\(code)|\(period.rawValue)|\(kind.rawValue)"
        if let cached = indicatorCache[key] { return cached }
        let series = Indicators.series(kind, bars: bars)
        if indicatorCache.count >= indicatorCacheLimit, let oldest = indicatorCacheOrder.first {
            indicatorCache.removeValue(forKey: oldest)
            indicatorCacheOrder.removeFirst()
        }
        indicatorCache[key] = series
        indicatorCacheOrder.append(key)
        return series
    }

    /// 内存压力时主动释放派生缓存（系统可从 bridge/DB 随时重建），
    /// 避免 App 在长会话后缓存累积。App delegate 收到 didReceiveMemoryWarning 时调用。
    public func releaseMemoryUnderPressure() {
        clearDerivedCaches()
    }

    public func quote(_ code: String) -> Quote? { bridge?.quotes[code] }
    public func minutes(_ code: String) -> [MinutePoint] { bridge?.minutes[code] ?? [] }

    public func bars(_ code: String) -> [Bar] {
        MemProbe.bump("bars")
        if let cached = sortedBarsCache[code] { return cached }
        // v2.50：优先从 SQLite 按需读取单标的 K线（~2000 根），避免持有全量 dict。
        // DB 缺失/版本不符/无该标的时回退 bridge.klines，功能零损失。
        let raw: [Bar]
        if useSQLiteKlines, let dbBars = sqlite.klines(for: code), !dbBars.isEmpty {
            // 真实数据已到位，顺手清除该标的的预填充基线。
            if prefillBarsCache.keys.contains(code) { clearPrefillIfRealArrived(code) }
            raw = dbBars
        } else if let real = bridge?.klines[code], !real.isEmpty {
            if prefillBarsCache.keys.contains(code) { clearPrefillIfRealArrived(code) }
            raw = real
        } else {
            // v2.63：真实 K 线未到位 → 返回预填充基线（不入主缓存，真实数据一到自然替换）。
            prefillLock.lock()
            let pf = prefillBarsCache[code]
            prefillLock.unlock()
            if let pf { return pf }
            raw = []
        }
        // v2.56：bridge/build_bridge 产出的 K线本身已按日期升序（实测 59/59 标的）。
        // 原先无条件 `sorted` 会额外做一次 O(n log n) 排序，并产生一份完整数组拷贝
        // （全量约 10 万根 ≈ 10MB）。这里先做 O(n) 有序性检查，无序才排序；
        // 有序时直接复用底层存储（Swift 数组 COW，零额外内存）。
        let sorted = Self.isDateAscending(raw) ? raw : raw.sorted { $0.date < $1.date }
        // v2.62：空结果绝不入缓存。新增自选股的 K线由刷新进程增量写入 SQLite，
        // 写入前的窗口期 bars() 可能读到空；若此刻缓存空数组，applyLivePatch（只换
        // quotes/minutes/news，不清 K线缓存）之后就永远显示空白。空结果不入缓存，
        // 让下一次访问自然读到刚写入的 DB 数据。
        guard !sorted.isEmpty else { return sorted }
        if sortedBarsCache.count >= sortedBarsCacheLimit, let oldest = sortedBarsCacheOrder.first {
            sortedBarsCache.removeValue(forKey: oldest)
            sortedBarsCacheOrder.removeFirst()
        }
        sortedBarsCache[code] = sorted
        sortedBarsCacheOrder.append(code)
        return sorted
    }

    /// 日期是否已严格升序（O(n) 快检；用于跳过冗余排序）。
    private static func isDateAscending(_ bars: [Bar]) -> Bool {
        guard bars.count > 1 else { return true }
        var prev = bars[0].date
        for b in bars.dropFirst() {
            if b.date < prev { return false }
            prev = b.date
        }
        return true
    }

    /// 聚合后的 K 线（日/周/月/季/年），带缓存，供图形与坐标刻度共用。
    public func bars(_ code: String, period: BarPeriod) -> [Bar] {
        if period == .day { return bars(code) }
        let key = "\(code)|\(period.rawValue)"
        if let cached = aggregatedCache[key] { return cached }
        let result = BarAggregator.aggregate(bars(code), period: period)
        if aggregatedCache.count >= aggregatedCacheLimit {
            // 淘汰最早插入的标的（连同其所有周期），保持缓存体积有界。
            for oldKey in aggregatedCacheOrder.prefix(2) {
                for p in BarPeriod.allCases {
                    aggregatedCache.removeValue(forKey: "\(oldKey)|\(p.rawValue)")
                }
            }
            aggregatedCacheOrder.removeFirst(min(2, aggregatedCacheOrder.count))
        }
        if !aggregatedCacheOrder.contains(code) { aggregatedCacheOrder.append(code) }
        aggregatedCache[key] = result
        return result
    }
    /// 个股相关新闻（最多 10 条，按接口返回顺序＝最新在前）。
    public func news(_ code: String) -> [NewsItem] { bridge?.news[code] ?? [] }

    /// 是否有可供绘图的数据（快照明细、K线、分时任一）。
    public func hasData(_ code: String) -> Bool {
        quote(code) != nil || !bars(code).isEmpty || !minutes(code).isEmpty
    }

    /// 展示用行情：优先真实快照；无快照但有 K 线时用最后一根合成离线快照，
    /// 这样新加入的自选股即使桥接还没拉到实时价，也能立即显示行情头与图表。
    /// 返回的 quote 会标注 isSynthetic，UI 可提示"离线/历史"。
    public func displayQuote(_ code: String) -> DisplayQuote? {
        if let real = quote(code) {
            return DisplayQuote(quote: real, synthetic: false, asOf: real.time ?? "")
        }
        let bs = bars(code)
        guard let last = bs.last else { return nil }
        let prev = bs.count >= 2 ? bs[bs.count - 2].close : last.open
        let chg = last.close - prev
        let pct = prev > 0 ? chg / prev * 100 : 0
        let name = bridge?.watchlist.first { $0.code == code }?.name ?? code.uppercased()
        let q = Quote(name: name, price: last.close, prev_close: prev,
                      open: last.open, high: last.high, low: last.low,
                      change_percent: pct, turnover_rate: 0, pe_ratio: 0,
                      pb_ratio: 0, market_cap: 0, change: chg,
                      volume: Double(last.volume), amount: nil, time: last.date)
        return DisplayQuote(quote: q, synthetic: true, asOf: last.date)
    }
}

/// App 展示用行情包装：标记是否为合成（离线）数据。
public struct DisplayQuote {
    public let quote: Quote
    public let synthetic: Bool
    public let asOf: String
    public init(quote: Quote, synthetic: Bool, asOf: String) {
        self.quote = quote; self.synthetic = synthetic; self.asOf = asOf
    }
}

// MARK: - Verification (used by CLI and by App smoke check)

public struct CheckResult { public let name: String; public let passed: Bool; public let detail: String }

public enum Verifier {
    public static func runSeed(_ store: SeedStore) -> [CheckResult] {
        var out: [CheckResult] = []
        let seed = store.seed
        out.append(.init(name: "数据通道来源",
                         passed: seed.source.contains("westock-mcp") && !seed.captured_at.isEmpty,
                         detail: "\(seed.source) @ \(seed.captured_at)"))
        out.append(.init(name: "自选列表载入",
                         passed: seed.watchlist.count >= 10,
                         detail: "\(seed.watchlist.count) 只自选"))
        var bad = 0
        for bars in seed.klines.values {
            for b in bars where b.high < max(b.open, b.close) || b.low > min(b.open, b.close) || b.volume <= 0 {
                bad += 1
            }
        }
        let total = seed.klines.values.reduce(0) { $0 + $1.count }
        out.append(.init(name: "K线 OHLC 合法性", passed: bad == 0 && total >= 100,
                         detail: "\(total) 根K线，异常 \(bad) 根"))
        let ma5 = MA.average(store.ascendingBars("hk00700").map(\.close), period: 5)
        let valid = ma5.filter { $0 != nil }.count
        out.append(.init(name: "指标计算 MA5", passed: valid > 0,
                         detail: String(format: "有效样本=%d", valid)))
        return out
    }

    public static func runBridge(_ bridge: Bridge) -> [CheckResult] {
        var out: [CheckResult] = []
        // 合法数据源通道：自选股 MCP 或腾讯公开行情接口（两者皆为用户授权/公开通道）
        let knownSource = bridge.source.contains("westock-mcp") || bridge.source.contains("腾讯公开行情")
        out.append(.init(name: "实时桥接来源",
                         passed: knownSource && !bridge.captured_at.isEmpty,
                         detail: "\(bridge.source) @ \(bridge.captured_at)"))
        out.append(.init(name: "市场状态", passed: !bridge.market_status.isEmpty,
                         detail: bridge.market_status))
        out.append(.init(name: "实时快照", passed: bridge.quotes.count >= 5,
                         detail: "\(bridge.quotes.count) 只快照"))
        let pts = bridge.minutes.values.reduce(0) { $0 + $1.count }
        out.append(.init(name: "分时序列", passed: pts >= 30,
                         detail: "\(bridge.minutes.count) 只 / \(pts) 点"))
        // cross-check: 快照与分时末点是不同时刻采样（刷新间隔内价格会变动），
        // 允许的漂移阈值放宽到 2%；同时校验两者都落在当日高低价带内（数据自洽）。
        var bad = 0
        var maxDrift = 0.0
        for (code, q) in bridge.quotes {
            guard let last = bridge.minutes[code]?.last?.p, last > 0 else { continue }
            let drift = abs(last - q.price) / q.price
            maxDrift = max(maxDrift, drift)
            let inBand = q.high <= 0 || (q.price <= q.high * 1.01 && q.price >= q.low * 0.99)
            if drift > 0.02 || !inBand { bad += 1 }
        }
        out.append(.init(name: "分时/快照交叉校验", passed: bad == 0,
                         detail: bad == 0
                            ? String(format: "采样时差 %.2f%%（阈值2%%）", maxDrift * 100)
                            : "\(bad) 只偏离>2% 或越界"))
        return out
    }
}

public enum MA {
    public static func average(_ values: [Double], period: Int) -> [Double?] {
        guard period > 0 else { return [] }
        var result = [Double?](repeating: nil, count: values.count)
        guard values.count >= period else { return result }
        var sum = 0.0
        for (i, v) in values.enumerated() {
            sum += v
            if i >= period { sum -= values[i - period] }
            if i >= period - 1 { result[i] = sum / Double(period) }
        }
        return result
    }
}
