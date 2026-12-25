import Foundation

/// 自选股纯文本笔记存储（按股票代码持久化到本地 bridge/notes/<code>.txt）。
///
/// - 部署版随 App bundle 落在 Contents/Resources/bridge/notes/，开发版在工作区 bridge/notes/；
/// - 纯 UTF-8 文本，用户可直接用任意文本编辑器查看/备份；
/// - 内容为空（仅空白）时删除文件，避免留下空笔记并让图标恢复未写状态；
/// - 保存后广播 `.stockNotesDidChange`，供 K 线左上角图标实时刷新。
public enum StockNotes {

    public static let didChangeNotification = Notification.Name("QuoteTerminal.stockNotesDidChange")

    /// 代码归一化为安全文件名（hk09980 → hk09980.txt）。
    public static func sanitizedCode(_ code: String) -> String {
        let s = code.lowercased().filter { $0.isLetter || $0.isNumber }
        return s.isEmpty ? "unknown" : s
    }

    public static func directory(bundleURL: URL = Bundle.main.bundleURL) -> URL {
        let root = ProjectPaths.root(bundleURL: bundleURL)
            ?? ProjectPaths.fallbackRoot(bundleURL: bundleURL)
        return root.appendingPathComponent("bridge/notes", isDirectory: true)
    }

    public static func fileURL(for code: String, bundleURL: URL = Bundle.main.bundleURL) -> URL {
        directory(bundleURL: bundleURL).appendingPathComponent(sanitizedCode(code) + ".txt")
    }

    public static func read(for code: String, bundleURL: URL = Bundle.main.bundleURL) -> String {
        guard let data = try? Data(contentsOf: fileURL(for: code, bundleURL: bundleURL)) else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    @discardableResult
    public static func save(_ text: String, for code: String,
                            bundleURL: URL = Bundle.main.bundleURL) -> Bool {
        let url = fileURL(for: code, bundleURL: bundleURL)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
            } else {
                try text.data(using: .utf8)?.write(to: url, options: .atomic)
            }
            NotificationCenter.default.post(name: didChangeNotification, object: nil,
                                            userInfo: ["code": code])
            return true
        } catch {
            NSLog("[StockNotes] 保存失败 \(code): \(error)")
            return false
        }
    }

    public static func hasNote(for code: String, bundleURL: URL = Bundle.main.bundleURL) -> Bool {
        !read(for: code, bundleURL: bundleURL).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
