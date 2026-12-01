import Foundation

/// 外部 WebView 窗口尺寸的持久化键与夹取逻辑（纯函数，只依赖 Foundation）。
///
/// 需求：用户调整好某个网页窗口后关闭，下次打开「同一网站」的任意页面时按记忆的尺寸恢复。
/// 「同一网站」= scheme + host（**按站点共享，不区分具体页面**）：
/// - GuruFocus 下腾讯 `HKSE:00700` 与苹果 `AAPL` 共用一个尺寸；
/// - MSN 下所有个股页共用一个尺寸；
/// - 不同站点（gurufocus.com vs msn.cn）各自独立记忆。
/// - 端口参与区分（本地/测试服务），path / query / fragment 一律忽略。
///
/// 尺寸单独存宽高（NSSize 属于 AppKit，不放 Core），由 App 层负责 UserDefaults 落盘。
public enum WebWindowFrameKey {

    /// URL → 站点级偏好键。返回 nil 表示不可用（无 scheme/host，如 about:blank）。
    public static func normalize(_ url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), !scheme.isEmpty,
              let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        if let port = url.port { return "\(scheme)://\(host):\(port)" }
        return "\(scheme)://\(host)"
    }

    /// 把读回的尺寸夹取到合理区间，防止偏好被篡改/残留异常值导致窗口失控。
    /// 返回 nil 表示尺寸非法（NaN/Inf/非正数），调用方应回退到默认尺寸。
    public static func clamped(width: Double, height: Double,
                               minWidth: Double, minHeight: Double,
                               maxWidth: Double, maxHeight: Double) -> (w: Double, h: Double)? {
        guard width.isFinite, height.isFinite, width > 0, height > 0,
              minWidth > 0, minHeight > 0, maxWidth >= minWidth, maxHeight >= minHeight else { return nil }
        let w = min(max(width, minWidth), maxWidth)
        let h = min(max(height, minHeight), maxHeight)
        return (w, h)
    }

    /// UserDefaults suite 名：独立命名空间，避免与 RankView / DraggableToolbar 等键冲突。
    public static let defaultsSuite = "QuoteTerminal.webWindowFrames"
}
