import Foundation

/// 项目根目录的统一解析。避免 DataStore / CoreSmoke / App delegate 各自
/// 硬编码同一条绝对路径——迁移工作区时只改一处即可。
///
/// 解析优先级：
/// 1. 环境变量 QUOTE_TERMINAL_ROOT（部署/迁移时显式指定）
/// 2. 已知的相对路径 fallback（开发态：相对于用户主目录）
/// 3. 传入的 bundle 同级目录（App bundle 就在项目根下时）
public enum ProjectPaths {
    public static let envKey = "QUOTE_TERMINAL_ROOT"
    /// 工作区相对主目录的路径。迁移项目时只需改这一个常量。
    public static let workspaceRelative = "WorkBuddy/2026-11-19-09-30-38/QuoteTerminal"

    /// 返回包含 bridge/fetch_live.py 的项目根目录。
    /// - Parameter bundleURL: App bundle 位置（可选，用于 bundle 同级回退）。
    public static func root(bundleURL: URL? = nil) -> URL? {
        var candidates: [URL] = []
        // 0) 自包含部署版：bridge/ 随 App 打包在 Contents/Resources 内。
        //    放在最前，确保部署到 /Applications 后不再依赖开发工作区。
        if let bundleURL {
            candidates.append(bundleURL.appendingPathComponent("Contents/Resources"))
        }
        if let env = ProcessInfo.processInfo.environment[envKey], !env.isEmpty {
            candidates.append(URL(fileURLWithPath: env))
        }
        candidates.append(
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(workspaceRelative)
        )
        if let bundleURL { candidates.append(bundleURL.deletingLastPathComponent()) }
        candidates.append(URL(fileURLWithPath: FileManager.default.currentDirectoryPath))

        for url in candidates where isRoot(url) { return url }
        return nil
    }

    /// 即便根目录尚不存在（首次运行、fetch_live.py 未就绪）也返回最合理的路径，
    /// 供 BridgeStore 定位 bridge.json —— 避免完全无路径可用。
    public static func fallbackRoot(bundleURL: URL? = nil) -> URL {
        if let bundleURL {
            let inBundle = bundleURL.appendingPathComponent("Contents/Resources")
            if isRoot(inBundle) { return inBundle }
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(workspaceRelative)
    }

    public static func bridgeFile(bundleURL: URL? = nil) -> URL {
        (root(bundleURL: bundleURL) ?? fallbackRoot(bundleURL: bundleURL))
            .appendingPathComponent("bridge/bridge.json")
    }

    /// 高频轻量补丁文件（quotes/minutes/news），与 bridge.json 同目录，共用目录 fd 监听。
    public static func livePatchFile(bundleURL: URL? = nil) -> URL {
        (root(bundleURL: bundleURL) ?? fallbackRoot(bundleURL: bundleURL))
            .appendingPathComponent("bridge/live.json")
    }

    private static func isRoot(_ url: URL) -> Bool {
        FileManager.default.fileExists(
            atPath: url.appendingPathComponent("bridge/fetch_live.py").path
        )
    }
}
