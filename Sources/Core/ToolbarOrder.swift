import Foundation

/// 右上角可拖拽工具按钮的身份标识。
/// rawValue 同时作为持久化键，新增按钮时只需追加 case，不做迁移。
public enum ToolbarTool: String, CaseIterable, Codable, Sendable {
    case rank
    case cli
    case marketNews
    case help
}

/// 工具栏顺序的归一化、持久化与移动逻辑（纯值语义，便于无 UI 单测）。
public enum ToolbarOrdering {
    public static let storageKey = "qt.toolbar.order.v1"

    /// 默认顺序与 ToolbarTool.allCases 一致：排行榜 / CLI / 市场新闻 / 帮助。
    public static var defaultOrder: [ToolbarTool] { ToolbarTool.allCases }

    /// 过滤无效项与重复项，并把后来版本新增的按钮补齐到末尾。
    /// 这样老用户升级后不会丢按钮，也不会因为存档里有垃圾值而错位。
    public static func normalize(_ raw: [String]) -> [ToolbarTool] {
        var seen = Set<ToolbarTool>()
        var result: [ToolbarTool] = []
        for value in raw {
            guard let tool = ToolbarTool(rawValue: value), seen.insert(tool).inserted else { continue }
            result.append(tool)
        }
        for tool in ToolbarTool.allCases where !seen.contains(tool) {
            seen.insert(tool)
            result.append(tool)
        }
        return result
    }

    public static func load(from defaults: UserDefaults = .standard) -> [ToolbarTool] {
        normalize(defaults.stringArray(forKey: storageKey) ?? [])
    }

    @discardableResult
    public static func save(_ order: [ToolbarTool], to defaults: UserDefaults = .standard) -> [ToolbarTool] {
        let normalized = normalize(order.map(\.rawValue))
        defaults.set(normalized.map(\.rawValue), forKey: storageKey)
        return normalized
    }

    /// 把 from 位置的按钮移动到 to 位置；越界或同址时原样返回。
    public static func moving(_ order: [ToolbarTool], from: Int, to: Int) -> [ToolbarTool] {
        var result = order
        guard result.indices.contains(from), result.indices.contains(to), from != to else { return result }
        let item = result.remove(at: from)
        result.insert(item, at: to)
        return result
    }
}
