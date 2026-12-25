import Foundation
import Combine
import AppKit

/// 应用界面语言：跟随系统 / 简体中文 / English。
public enum AppLanguage: String, CaseIterable, Identifiable {
    case system = "system"
    case zhHans = "zh-Hans"
    case en = "en"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .system: return L10n.t("跟随系统")
        case .zhHans: return "简体中文"
        case .en: return "English"
        }
    }
}

/// 轻量本地化层：中文原文作 key，英文表提供译文，未命中时安全回退中文原文。
/// - 默认跟随 macOS 首选语言（zh / en），可在 File 菜单手动切换并即时生效。
public final class L10n: ObservableObject {
    public static let shared = L10n()
    public static let didChangeNotification = Notification.Name("QuoteTerminal.languageDidChange")
    private static let prefsKey = "QuoteTerminal.appLanguage"

    private let defaults: UserDefaults
    @Published public var language: AppLanguage {
        didSet {
            defaults.set(language.rawValue, forKey: Self.prefsKey)
            defaults.synchronize()
            resolved = Self.resolve(language, defaults: defaults)
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
            // SwiftUI Scene 的 WindowGroup 标题不总是随 @ObservedObject 即时重建，
            // 直接同步主窗口标题，避免切语言后标题栏残留旧语言。
            DispatchQueue.main.async {
                let titles = ["QuoteTerminal · 自选股", "QuoteTerminal · Watchlist"]
                for window in NSApp.windows {
                    if titles.contains(window.title) {
                        window.title = self.t("QuoteTerminal · 自选股")
                    }
                }
            }
        }
    }
    @Published public private(set) var resolved: String

    private var tables: [String: [String: String]] = [:]

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let initial = AppLanguage(rawValue: defaults.string(forKey: Self.prefsKey) ?? "") ?? .system
        self.resolved = Self.resolve(initial, defaults: defaults)
        self.language = initial
    }

    /// 解析当前有效语言代码："zh-Hans" 或 "en"。
    public static func resolve(_ lang: AppLanguage, defaults: UserDefaults = .standard) -> String {
        switch lang {
        case .zhHans: return "zh-Hans"
        case .en: return "en"
        case .system:
            // -AppleLanguages 启动参数 > 用户语言列表 > Locale.current
            let preferred = defaults.stringArray(forKey: "AppleLanguages")
                ?? NSLocale.preferredLanguages
            for code in preferred {
                let lower = code.lowercased()
                if lower.hasPrefix("zh") { return "zh-Hans" }
                if lower.hasPrefix("en") { return "en" }
            }
            return "en"
        }
    }

    public static func t(_ key: String, _ args: CVarArg...) -> String {
        shared.t(key, args)
    }

    public func t(_ key: String, _ args: [CVarArg] = []) -> String {
        let value = table(for: resolved)[key]
            ?? table(for: resolved == "zh-Hans" ? "en" : "zh-Hans")[key]
            ?? key
        guard !args.isEmpty else { return value }
        return String(format: value, arguments: args)
    }

    private func table(for code: String) -> [String: String] {
        if let cached = tables[code] { return cached }
        var dict: [String: String] = [:]
        // SwiftPM .process("Resources") 打包后的 .lproj 结构，兼容平铺与子目录两种布局
        let candidates = [
            Bundle.module.url(forResource: code, withExtension: "lproj")
                .flatMap { $0.appendingPathComponent("Localizable.strings") },
            Bundle.module.url(forResource: "Localizable", withExtension: "strings", subdirectory: "\(code).lproj"),
            Bundle.module.path(forResource: "Localizable", ofType: "strings", inDirectory: nil, forLocalization: code)
                .flatMap { URL(fileURLWithPath: $0) },
        ]
        for url in candidates.compactMap({ $0 }) {
            if let n = NSDictionary(contentsOf: url) as? [String: String] {
                dict = n
                break
            }
        }
        tables[code] = dict
        return dict
    }
}
