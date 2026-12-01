import SwiftUI
import Core

/// 图表工作区配色（v2.56）。
///
/// 工作区（控制栏 / 面板标题条 / 坐标刻度 / 分段控件）绘制在**自定义**的绘图区底色上，
/// 而非系统窗口底色。此时系统语义色不再可靠：
///
/// - `Color.secondary` / `Color.primary` 是**静态**语义色，绑定窗口 appearance，
///   不会随自定义底色反色 —— 一旦 appearance 与绘图区底色不同步
///   （深色主题下窗口 appearance 短暂不同步、离屏渲染、窗口切换动画中），
///   就会出现「深底黑字」的不可读组合；
/// - `.secondary`（hierarchical）虽会自适应，但依据的是 appearance，不是我们的底色。
///
/// 因此这里一律**由绘图区底色显式推导**：次级文字取与底色相反的墨色，
/// 面板底色在底色上做一档明暗区分。这样工作区在任何 appearance 下都恒有对比度。
struct WorkTheme {
    /// 绘图区底色
    let background: Color
    /// 面板底色（控制栏 / 面板标题条）：比绘图区略作区分
    let panel: Color
    /// 次级文字（刻度、标签、未选中分段项）
    let secondary: Color
    /// 三级文字（更弱的辅助说明）
    let tertiary: Color
    /// 分隔线
    let hairline: Color

    init(palette: ChartPalette) {
        let r = Double(palette.background.0)
        let g = Double(palette.background.1)
        let b = Double(palette.background.2)
        background = Color(red: r, green: g, blue: b)
        // 相对亮度（Rec. 709）
        let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let lightBase = luma > 0.5
        secondary = lightBase ? Color.black.opacity(0.55) : Color.white.opacity(0.62)
        tertiary = lightBase ? Color.black.opacity(0.38) : Color.white.opacity(0.40)
        panel = lightBase ? Color.black.opacity(0.045) : Color.white.opacity(0.055)
        hairline = lightBase ? Color.black.opacity(0.12) : Color.white.opacity(0.14)
    }

    /// 分段控件的未选中轨道底色
    var stripTrack: Color { tertiary.opacity(0.35) }
}
