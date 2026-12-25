import SwiftUI
import AppKit
import Darwin
import Core

@main
struct QuoteTerminalApp: App {
    @NSApplicationDelegateAdaptor(RefresherDelegate.self) private var refresherDelegate
    @ObservedObject private var l10n = L10n.shared

    init() {
        // 单一界面设计：必须在 WindowGroup 创建窗口之前关闭系统原生标签栏，
        // 否则标题栏右侧仍会出现「+」新建标签按钮（放 applicationDidFinishLaunching 已太晚）。
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    var body: some Scene {
        let _ = l10n.resolved // 语言切换后重建主窗口标题与 File 菜单
        return WindowGroup(L10n.t("QuoteTerminal · 自选股")) {
            ContentView()
        }
        .windowStyle(.titleBar)
        .defaultSize(width: 1280, height: 800)
        .commands {
            CommandGroup(after: .newItem) {
                Button(L10n.t("导出自选股…")) {
                    WatchlistFileActions.exportWatchlist()
                }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                Button(L10n.t("导入自选股…")) {
                    WatchlistFileActions.importWatchlist()
                }
                .keyboardShortcut("i", modifiers: [.command, .shift])
                Divider()
                Menu(L10n.t("语言")) {
                    Button((l10n.language == .system ? "✓ " : "") + L10n.t("跟随系统")) {
                        l10n.language = .system
                    }
                    Button((l10n.language == .zhHans ? "✓ " : "") + "简体中文") {
                        l10n.language = .zhHans
                    }
                    Button((l10n.language == .en ? "✓ " : "") + "English") {
                        l10n.language = .en
                    }
                }
            }
        }
    }
}

/// 把 15 秒常驻刷新进程与 App 生命周期绑定：
/// 启动 -> 拉起刷新进程并写入 PID；退出 -> 主动终止并清理 PID。
/// 若 App 被强杀（applicationWillTerminate 不触发），刷新进程自带的
/// --owner-pid 监护会在 1 秒内自行退出，作为兜底。
final class RefresherDelegate: NSObject, NSApplicationDelegate {
    private let refreshInterval = 15
    private var refresher: Process?
    private var pidFileURL: URL?
    /// v3.19：区分「主动停止」与「意外崩溃」。Cmd-Q/强杀路径置 true，
    /// 避免 terminationHandler 在主动 kill 时误触发反向重启。
    private var stoppingRefresher = false
    /// v3.19：崩溃退避状态。距上次崩溃 >120s 视为已稳定运行，重置计数。
    private var consecutiveCrashes = 0
    private var lastCrashAt = Date.distantPast

    func applicationDidFinishLaunching(_ notification: Notification) {
        logLifecycle("启动")
        // v2.43：双保险关闭系统标签栏 —— 全局开关（App.init 已设）+ 逐窗口强制 disallowed。
        // 单一界面设计不提供新建 tab；市场新闻由工具栏常驻的报纸图标进入。
        NSWindow.allowsAutomaticWindowTabbing = false
        for w in NSApplication.shared.windows { w.tabbingMode = .disallowed }

        guard let root = projectRoot() else {
            NSLog("[Refresher] 未找到项目根目录，跳过常驻刷新")
            return
        }
        let script = root.appendingPathComponent("bridge/fetch_live.py")
        guard FileManager.default.fileExists(atPath: script.path) else {
            NSLog("[Refresher] 脚本不存在: \(script.path)")
            return
        }
        pidFileURL = root.appendingPathComponent("bridge/.refresher.pid")

        // 1) 清理遗留刷新进程（上次 App 异常退出，或手动启动的旧实例）
        let stale = staleRefresherPIDs()
        for pid in stale { kill(pid, SIGTERM) }
        if !stale.isEmpty {
            // 刷新器可能卡在网络请求里：SIGTERM 只置位停止标志，未必立即退出。
            // 最多再等 3 秒，仍未退出则 SIGKILL，避免新旧两个进程同时写同一份
            // refresher.log（旧 fd 的 offset 在裁剪后会留下 NUL 空洞）。
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline {
                if stale.allSatisfy({ kill($0, 0) != 0 }) { break }
                usleep(100_000)
            }
            for pid in stale where kill(pid, 0) == 0 { kill(pid, SIGKILL) }
            usleep(200_000)
        }

        // 2) 启动绑定宿主 PID 的新刷新进程，日志落盘便于排查
        stoppingRefresher = false
        spawnRefresher(script: script)

        // v2.56：窗口自截图（诊断用）。
        // 环境变量 QT_SHOT=1 时，窗口出现后自动把窗口渲染成 PNG 存盘。
        // 目的：在屏幕锁定 / 无 GUI 会话的环境下也能验证 UI 布局与排版
        // （screencapture 依赖解锁后的桌面会话，锁屏时只会得到黑屏）。
        if ProcessInfo.processInfo.environment["QT_SHOT"] == "1" {
            let delay = Double(ProcessInfo.processInfo.environment["QT_SHOT_DELAY"] ?? "6") ?? 6
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { Self.captureWindow() }
        }
    }

    /// 把主窗口离屏渲染为 PNG。路径写入 QT_SHOT_PATH（默认 /tmp/qt_window.png）。
    private static func captureWindow() {
        // WindowGroup 的窗口在 applicationDidFinishLaunching 之后才创建，最多等 5s。
        var attempts = 0
        func shoot() {
            attempts += 1
            let win = NSApplication.shared.windows.first { $0.isVisible && $0.contentView != nil
                && $0.contentView!.frame.width > 400 && !$0.title.isEmpty }
            // bitmapImageRepForCachingDisplay / cacheDisplay 是 NSView 的方法，须作用在 contentView 上。
            guard let win, let view = win.contentView else {
                if attempts < 25 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { shoot() } }
                return
            }
            // 离屏 bitmap context 不会自动继承窗口的 appearance，
            // 会按系统默认外观绘制 → 动态语义色（secondary/primary）与实际深浅底色错配，
            // 造成「深底黑字」的假象。这里显式套用当前窗口外观，保证截图忠实。
            let appearance = NSApp.effectiveAppearance
            view.appearance = appearance
            appearance.performAsCurrentDrawingAppearance {
                guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
                view.cacheDisplay(in: view.bounds, to: rep)
                guard let data = rep.representation(using: NSBitmapImageRep.FileType.png, properties: [:]) else { return }
                let path = ProcessInfo.processInfo.environment["QT_SHOT_PATH"] ?? "/tmp/qt_window.png"
                try? data.write(to: URL(fileURLWithPath: path))
                NSLog("[Shot] 窗口截图已保存 \(path) (\(data.count / 1024)KB, view=\(view.bounds), appearance=\(appearance.name.rawValue))")
            }
        }
        shoot()
    }

    func applicationWillTerminate(_ notification: Notification) {
        logLifecycle("正常退出")
        stopRefresher()
    }

    /// v2.57：不再「关闭最后一个窗口即退出」。
    /// 之前误关窗口（尤其操作说明 sheet 关闭时顺手点红钮）会让整个 App 连同刷新进程一起消失，
    /// 用户感知为「异常退出」，且没有崩溃报告可查。改为标准 macOS 行为：Cmd-Q 才退出，
    /// 关窗后 App 仍驻留 Dock，刷新继续。退出路径仍由 applicationWillTerminate 统一清理。
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// 生命周期落盘：启动写一行、正常退出写一行。
    /// 若日志里只有「启动」没有「正常退出」，即可判定为强杀/崩溃（而非误关窗口）。
    private func logLifecycle(_ event: String) {
        guard let root = projectRoot() else { return }
        let url = root.appendingPathComponent("bridge/app_lifecycle.log")
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let line = "[\(f.string(from: Date()))] \(event) pid=\(ProcessInfo.processInfo.processIdentifier)\n"
        let data = Data(line.utf8)
        if let fh = FileHandle(forWritingAtPath: url.path) {
            fh.seekToEndOfFile()
            fh.write(data)
            try? fh.synchronize()
            try? fh.close()
        } else {
            try? data.write(to: url)
        }
    }

    // MARK: - Private

    /// 启动（或重启）刷新进程。宿主 PID 绑定保证 App 死→子进程退；
    /// terminationHandler 则补上反向监护：子进程意外崩溃→App 退避重启，
    /// 堵住「进程死了但没人发现、行情静默停更」这个盲区。
    private func spawnRefresher(script: URL) {
        guard let root = projectRoot(), let pidFileURL else { return }
        let logURL = root.appendingPathComponent("bridge/refresher.log")
        let p = Process()
        // v2.92：/usr/bin/python3 由 xcode-select 指向 Xcode，Xcode 许可未接受时会拒绝
        // 启动（日志只有 "You have not agreed to the Xcode license agreements"）。
        // 优先使用显式 QT_PYTHON，其次探测不依赖 Xcode 许可的解释器。
        let pyArgs: [String]
        if let py = Self.pythonExecutable() {
            p.executableURL = URL(fileURLWithPath: py)
            pyArgs = []
        } else {
            p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            pyArgs = ["python3"]
        }
        p.arguments = pyArgs + [script.path,
                       "--mode", "full",
                       "--loop", String(refreshInterval),
                       "--owner-pid", String(ProcessInfo.processInfo.processIdentifier),
                       "--pid-file", pidFileURL.path,
                       "--log-path", logURL.path]  // 让刷新进程按天裁剪旧日志（保留3天）
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
        }
        let log = FileHandle(forWritingAtPath: logURL.path)
        log?.seekToEndOfFile()
        p.standardOutput = log
        p.standardError = log

        // v3.19：反向监护——子进程退出（崩溃 / 被误杀）时回调。
        // App 主动退出路径由 stoppingRefresher 拦截，不会误重启。
        // 回调可能来自非主线程，重启动作 dispatch 回主队列执行。
        p.terminationHandler = { [weak self] proc in
            guard let self else { return }
            let status = proc.terminationStatus
            DispatchQueue.main.async { self.onRefresherExited(status: status) }
        }
        do {
            try p.run()
            refresher = p
            try String(p.processIdentifier).write(to: pidFileURL, atomically: true, encoding: .utf8)
            NSLog("[Refresher] 已启动 PID=\(p.processIdentifier) 宿主PID=\(ProcessInfo.processInfo.processIdentifier)")
        } catch {
            NSLog("[Refresher] 启动失败: \(error)")
        }
    }

    /// 子进程意外退出 → 指数退避重启（2/4/8/16/30s 封顶）。
    /// 稳定运行超过 120s 后重置计数，避免长期运行后的偶发崩溃被当成连续崩溃。
    private func onRefresherExited(status: Int32) {
        guard !stoppingRefresher else {
            NSLog("[Refresher] 主动停止，忽略退出回调 status=\(status)")
            return
        }
        let now = Date()
        if now.timeIntervalSince(lastCrashAt) > 120 { consecutiveCrashes = 0 }
        lastCrashAt = now
        consecutiveCrashes += 1
        let delay = min(pow(2.0, Double(consecutiveCrashes)), 30.0)
        logLifecycle("刷新进程意外退出 status=\(status) 连续=\(consecutiveCrashes) \(Int(delay))s后重启")
        NSLog("[Refresher] 意外退出 status=\(status) \(Int(delay))s 后重启（第 \(consecutiveCrashes) 次）")
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.stoppingRefresher else { return }
            guard let root = self.projectRoot() else { return }
            let script = root.appendingPathComponent("bridge/fetch_live.py")
            guard FileManager.default.fileExists(atPath: script.path) else { return }
            self.logLifecycle("刷新进程自动重启 第\(self.consecutiveCrashes)次")
            self.spawnRefresher(script: script)
        }
    }

    /// 挑一个不依赖 Xcode 许可的 Python 3；刷新脚本只用标准库 + 同目录模块。
    private static func pythonExecutable() -> String? {
        let fm = FileManager.default
        let candidates = [
            ProcessInfo.processInfo.environment["QT_PYTHON"],
            "/opt/anaconda3/bin/python3",
            "/usr/local/bin/python3",
            NSHomeDirectory() + "/.workbuddy/binaries/python/versions/3.13.12/bin/python3"
        ].compactMap { $0 }
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    private func stopRefresher() {
        // v3.19：先置位，令 terminationHandler 识别为主动停止，不触发反向重启。
        stoppingRefresher = true
        var pid: Int32?
        if let p = refresher, p.isRunning {
            pid = p.processIdentifier
        } else if let pidFileURL,
                  let text = try? String(contentsOf: pidFileURL, encoding: .utf8),
                  let saved = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
            pid = saved
        }
        if let pid, pid > 0 {
            kill(pid, SIGTERM)
            usleep(1_500_000)   // 给脚本 1.5s 走完分片检查并自行清理 PID 文件
            if kill(pid, 0) == 0 { kill(pid, SIGKILL) }  // 仍未退出才强杀
            NSLog("[Refresher] 已终止 PID=\(pid)")
        }
        if let pidFileURL { try? FileManager.default.removeItem(at: pidFileURL) }
        refresher = nil
    }

    /// 找出仍在运行的旧刷新进程。只匹配 python 进程，避免误杀 shell/编辑器。
    private func staleRefresherPIDs() -> [Int32] {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = ["-axo", "pid=,comm=,args="]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = Pipe()
        do { try task.run() } catch { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        let text = String(data: data, encoding: .utf8) ?? ""

        var result: [Int32] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            // ps -axo 列间用任意数量空白分隔，必须按「连续空白」切分并丢弃空串，
            // 否则多空格会让 comm/args 字段错位，误判或漏判遗留进程。
            let parts = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard parts.count >= 3 else { continue }
            let pidText = parts[0], comm = parts[1].lowercased()
            let args = parts.dropFirst(2).joined(separator: " ")
            guard comm.contains("python"),
                  args.contains("fetch_live.py"),
                  args.contains("--loop") else { continue }
            if let pid = Int32(pidText) { result.append(pid) }
        }
        return result
    }

    /// 统一委托给 Core.ProjectPaths：环境变量 → 已知工作区 → bundle 同级 → cwd。
    private func projectRoot() -> URL? {
        ProjectPaths.root(bundleURL: Bundle.main.bundleURL)
    }
}
