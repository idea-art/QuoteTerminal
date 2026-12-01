import Foundation

/// v3.32：悬停代码暂存区（进程内内存）。
/// 侧栏鼠标悬停自选行时把代码写入这里；CLI 输入行按 Tab 时读取并补全。
/// 只接受 CLI 可识别的规范代码（ASCII 字母 / 数字），保证填入后能被 CliLocalExecutor.resolve 识别。
/// 注意：鼠标从侧栏移到 CLI 输入框时会触发 hover=false，因此离开行时不清空——
/// 保留最近一次有效悬停代码，正是「提取到内存、Tab 填入」的语义。
public final class CliHoverCode {
    public static let shared = CliHoverCode()
    private let lock = NSLock()
    private var stored: String?
    private init() {}

    /// 写入最近悬停代码；非法代码拒绝（保留上一次有效值）。
    @discardableResult
    public func store(_ raw: String?) -> String? {
        guard let s = Self.normalized(raw) else { return nil }
        lock.lock(); stored = s; lock.unlock()
        return s
    }

    public func current() -> String? {
        lock.lock(); defer { lock.unlock() }
        return stored
    }

    public func clear() {
        lock.lock(); stored = nil; lock.unlock()
    }

    /// 规范化：trim → lowercased → 仅 ASCII 字母数字。
    /// CLI resolve 精确匹配时大小写不敏感，故小写后仍能被 watchlist 识别（如 usAAPL → usaapl）。
    public static func normalized(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !s.isEmpty, CliLocalExecutor.isPlausibleCode(s) else { return nil }
        return s
    }
}

/// v3.32：CLI 输入行 Tab 补全（纯函数，便于离线断言）。
public enum CliCompletion {
    /// 无符号命令：Tab 不应往里塞代码。
    private static let noSymbolCommands: Set<String> = ["help", "clear", "log", "watch"]

    /// 把 hoverCode 填入 input 的符号位，返回补全后的整行；不需要/无法补全时返回 nil。
    /// - 空行 → `q CODE `（直接回车即可查报价）
    /// - 命令后无参数 → `CMD CODE `
    /// - 已有符号参数 → 替换符号位、保留 `--limit` 等后续选项
    /// - 用户输入残缺代码（非命令开头）→ 整体替换为规范代码
    public static func applying(input: String, hoverCode raw: String?) -> String? {
        guard let code = CliHoverCode.normalized(raw) else { return nil }
        let trimmed = input.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return "q \(code) " }

        var parts = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard let cmd = parts.first else { return "q \(code) " }
        if noSymbolCommands.contains(cmd.lowercased()) { return nil }

        // 输入不是已知命令：视为残缺代码，整体替换（如 hk00 → hk00700）。
        if CliParser.aliases[cmd.lowercased()] == nil { return "\(code) " }
        if parts.count == 1 { return "\(cmd) \(code) " }

        // 命令后已有参数：从第 1 位起找第一个非 `--` 参数（符号位）替换为规范代码，
        // 保留后续 `--limit` 等选项。ArraySlice 索引与原数组一致，无需偏移换算。
        if let idx = parts.dropFirst().firstIndex(where: { !$0.hasPrefix("--") }) {
            parts[idx] = code
        } else {
            parts.insert(code, at: 1)
        }
        return parts.joined(separator: " ") + " "
    }
}
