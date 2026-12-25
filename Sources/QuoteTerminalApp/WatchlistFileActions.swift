import AppKit
import Core
import Foundation
import UniformTypeIdentifiers

/// File 菜单的「导出自选股 / 导入自选股」动作实现（标准 XML 格式）。
enum WatchlistFileActions {
    private static let dirKey = "QuoteTerminal.xmlDirectory"

    // MARK: - 导出

    static func exportWatchlist() {
        let items = BridgeStore.shared.watchlist
        guard !items.isEmpty else {
            alert(title: "没有可导出的自选股", message: "当前自选列表为空，请先添加自选股。")
            return
        }
        let panel = NSSavePanel()
        panel.title = "导出自选股（XML）"
        panel.nameFieldLabel = "保存为："
        panel.allowedContentTypes = [.xml]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd"
        panel.nameFieldStringValue = "QuoteTerminal-watchlist-\(fmt.string(from: Date())).xml"
        if let dir = UserDefaults.standard.string(forKey: dirKey), !dir.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: dir)
        }
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            UserDefaults.standard.set(url.deletingLastPathComponent().path, forKey: dirKey)
            do {
                try WatchlistXML.write(items: items, to: url)
                info(title: "导出成功",
                     message: "已将 \(items.count) 只自选股导出到：\n\(url.lastPathComponent)")
            } catch {
                alert(title: "导出失败", message: error.localizedDescription)
            }
        }
    }

    // MARK: - 导入

    static func importWatchlist() {
        let panel = NSOpenPanel()
        panel.title = "导入自选股（XML）"
        panel.prompt = "导入"
        panel.allowedContentTypes = [.xml, .plainText]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        if let dir = UserDefaults.standard.string(forKey: dirKey), !dir.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: dir)
        }
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            UserDefaults.standard.set(url.deletingLastPathComponent().path, forKey: dirKey)
            do {
                let data = try Data(contentsOf: url)
                let doc = try WatchlistXML.parse(data: data)
                guard !doc.items.isEmpty else {
                    alert(title: "未找到自选股", message: "该 XML 文件中没有有效的自选股条目。")
                    return
                }
                confirmImport(items: doc.items, fileName: url.lastPathComponent)
            } catch {
                alert(title: "导入失败", message: error.localizedDescription)
            }
        }
    }

    private static func confirmImport(items: [WatchItem], fileName: String) {
        let a = NSAlert()
        a.messageText = "导入自选股"
        a.informativeText = "「\(fileName)」中包含 \(items.count) 只自选股。\n\n"
            + "「合并追加」保留当前列表并补入新标的（按代码去重）；\n"
            + "「替换现有」用文件中的清单替换当前自选列表。"
        a.addButton(withTitle: "合并追加")
        a.addButton(withTitle: "替换现有")
        a.addButton(withTitle: "取消")
        a.alertStyle = .informational
        let r = a.runModal()
        switch r {
        case .alertFirstButtonReturn:
            apply(items: items, mode: .merge)
        case .alertSecondButtonReturn:
            apply(items: items, mode: .replace)
        default:
            break
        }
    }

    private static func apply(items: [WatchItem], mode: BridgeStore.WatchlistImportMode) {
        let before = Set(BridgeStore.shared.watchlist.map { $0.code.lowercased() })
        let applied = BridgeStore.shared.importWatchlist(items, mode: mode)
        let added = applied.filter { !before.contains($0.lowercased()) }.count
        info(title: "导入完成",
             message: "已导入 \(applied.count) 只自选股"
                + (added > 0 ? "（新增 \(added) 只）。" : "（均已存在）。")
                + "\n行情与 K 线正在后台补齐。")
    }

    // MARK: - 提示

    private static func alert(title: String, message: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = message
        a.alertStyle = .warning
        a.addButton(withTitle: "好")
        a.runModal()
    }

    private static func info(title: String, message: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = message
        a.alertStyle = .informational
        a.addButton(withTitle: "好")
        a.runModal()
    }
}
