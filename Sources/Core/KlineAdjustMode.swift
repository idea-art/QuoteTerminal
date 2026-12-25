import Foundation

/// K 线复权档位（v3.43）。三档与东财 fqt 一一对应：
///   qfq=前复权(fqt=1，默认) / hfq=后复权(fqt=2) / raw=除权不复权(fqt=0)。
/// 档位是全局状态，真相源为 bridge/.kline_mode（Python 与 Swift 共用）。
public enum KlineAdjustMode: String, CaseIterable, Sendable, Identifiable {
    case qfq
    case hfq
    case raw

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .qfq: return "前复权"
        case .hfq: return "后复权"
        case .raw: return "除权（不复权）"
        }
    }

    public var icon: String {
        switch self {
        case .qfq: return "chart.line.uptrend.xyaxis"
        case .hfq: return "chart.line.uptrend.xyaxis.circle"
        case .raw: return "chart.bar.xaxis"
        }
    }

    public var detail: String {
        switch self {
        case .qfq: return "历史价按拆股比例下调，最新价真实（看盘默认）"
        case .hfq: return "最新价按拆股比例上调，历史价真实（算长线收益）"
        case .raw: return "原始成交价，拆股处保留价格断崖"
        }
    }

    public var fqt: Int {
        switch self {
        case .qfq: return 1
        case .hfq: return 2
        case .raw: return 0
        }
    }

    public init(rawValueSafely s: String?) {
        let v = (s ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self = KlineAdjustMode(rawValue: v) ?? .qfq
    }
}

/// 档位状态读写：直接用文件（不依赖 Python 进程），路径由调用方给出。
public enum KlineAdjustStore {
    /// 读取档位文件；缺失/非法回退 qfq。
    public static func read(fileURL: URL) -> KlineAdjustMode {
        guard let s = try? String(contentsOf: fileURL, encoding: .utf8) else { return .qfq }
        return KlineAdjustMode(rawValueSafely: s)
    }

    /// 原子写档位文件（临时文件 + replace，避免读到半截内容）。
    public static func write(_ mode: KlineAdjustMode, to fileURL: URL) -> Bool {
        let tmp = fileURL.deletingLastPathComponent()
            .appendingPathComponent(".kline_mode.tmp")
        do {
            try mode.rawValue.write(to: tmp, atomically: true, encoding: .utf8)
            try FileManager.default.replaceItemAt(fileURL, withItemAt: tmp)
            return true
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            return false
        }
    }
}
