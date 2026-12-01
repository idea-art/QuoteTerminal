import Foundation

/// TradingView 独立股票热力图的链接映射 + 红涨绿跌注入脚本 + Cookie 横幅屏蔽。
///
/// 背景：TradingView 官方热力图配色只有「经典 / 色盲 / 单色」三套，经典配色是
/// 绿涨跌红（green = gaining, red = falling, grey = flat，颜色越深波动越大），
/// 没有中国习惯的红涨绿跌。这里通过 WKUserScript 在页面内对所有涨跌色块做
/// 精确色彩映射，复刻 TradingView 原生热力图并把配色改成与 QuoteTerminal 自选股
/// 完全一致的色调：涨=珊瑚红 #EC5D4E、跌=亮绿 #73DE68、平盘=灰（保持不变）。
///
/// ★ 色值对齐（2026-11-21）：自选股截图采样得到涨 rgb(236,93,78)、跌 rgb(115,222,104)。
///   单纯的 R↔G 通道交换会产生偏紫红（如浅绿→(184,96,128)），与自选股珊瑚红不符。
///   因此改用带约束最小二乘求得的 3×3 色彩矩阵（灰阶行和≈1，平盘不变）：
///     R' = 0.2649R + 1.8300G - 1.0953B
///     G' = 1.0132R - 0.0397G + 0.0266B
///     B' = 0.1887R - 0.6187G + 1.4267B
///   验证：涨绿(96,184,128)→(222,93,87)珊瑚红、跌红(216,72,72)→(110,218,99)亮绿、
///         灰阶(190,190,190)→(190,190,189) 完全不变。深浅语义保留。
///
/// DOM 实测（2026-11-21）：TradingView 热力图色块画在 Web Worker 的大 canvas 上，
/// 图例色条是 DOM `<div style=background>`。故 canvas 用 feColorMatrix 滤镜、
/// 图例用 JS 计算同一矩阵；Cookie 横幅在主文档 DOM（按钮 class 含 acceptAll/rejectAll，
/// 带 hash 后缀），用前缀选择器点击「全部接受」+ CSS 隐藏兜底。
///
/// 纯 Foundation，供 UI 注入与 CoreSmoke 离线断言共用。
public enum HeatmapLink {

    /// 分组 → TradingView dataSource 代码。
    /// 港股用国企指数 HSCEI，A股用 AllCN，美股用 AllUSA；其他组无对应热力图。
    public static func dataSource(for group: WatchGroup) -> String? {
        switch group {
        case .hk:      return "HSCEI"
        case .aShare:  return "AllCN"
        case .us:      return "AllUSA"
        case .bulk, .other:   return nil   // 大宗/其他组无对应股票热力图
        }
    }

    /// 分组 → 原生热力图市场（v2.35 起替代 WebView）。其他组无对应数据源。
    public static func market(for group: WatchGroup) -> HeatmapMarket? {
        switch group {
        case .aShare: return .a
        case .hk:     return .hk
        case .us:     return .us
        case .bulk, .other:  return nil
        }
    }

    /// 分组 → 完整热力图 URL（fragment 为已百分号编码的 JSON，与官方链接完全一致）。
    public static func url(for group: WatchGroup) -> URL? {
        guard let ds = dataSource(for: group) else { return nil }
        let s = "https://cn.tradingview.com/heatmap/stock/"
            + "#%7B%22dataSource%22%3A%22\(ds)%22%2C%22blockColor%22%3A%22change%22"
            + "%2C%22blockSize%22%3A%22market_cap_basic%22%2C%22grouping%22%3A%22sector%22%7D"
        return URL(string: s)
    }

    /// 窗口标题。
    public static func title(for group: WatchGroup) -> String {
        switch group {
        case .aShare: return "中国A股 · 热力图（红涨绿跌）"
        case .hk:     return "港股 · 热力图（红涨绿跌）"
        case .us:     return "美股 · 热力图（红涨绿跌）"
        case .bulk:   return "大宗 · 行情"
        case .other:  return "市场热力图"
        }
    }

    /// 是否为 TradingView 热力图页面（用于决定是否注入反转脚本）。
    public static func isHeatmap(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        let isTV = host == "tradingview.com" || host.hasSuffix(".tradingview.com")
        return isTV && url.path.contains("/heatmap/")
    }

    /// 注入到 WKWebView 的脚本：在 document end 执行。
    /// 0) Cookie 横幅：点「全部接受」+ CSS 隐藏兜底；
    /// 1) canvas 色块：feColorMatrix 精确映射（对齐自选股红绿）；
    /// 2) 图例 DOM：JS 计算同一矩阵。
    public static let colorFlipScript: String = #"""
(function () {
  'use strict';

  // ===== 0) 屏蔽 TradingView Cookie 横幅 =====
  // 实测：主文档 DOM，按钮 class 含 acceptAll/rejectAll（带 hash 后缀且会变），
  // 容器 class 含 toastGroup / toastCommonBase / contentContainerWrapper。
  function killCookieBanner() {
    try {
      var accept = document.querySelector('[class*="acceptAll"]');
      if (accept && accept.tagName === 'BUTTON') { accept.click(); }
    } catch (e) {}
    if (!document.getElementById('qt-cookie-css')) {
      var cc = document.createElement('style');
      cc.id = 'qt-cookie-css';
      cc.textContent = '[class*="toastGroup"],[class*="toastCommonBase"],'
        + '[class*="contentContainerWrapper"],[class*="cookieBanner"],'
        + '[class*="consentBar"]{display:none !important}';
      (document.head || document.documentElement).appendChild(cc);
    }
  }
  killCookieBanner();
  [300, 1000, 2500, 5000].forEach(function (t) { setTimeout(killCookieBanner, t); });

  // ===== 1) Canvas 色块：feColorMatrix 精确映射到自选股红绿 =====
  // 归一化 0-1 矩阵；灰阶行和≈1，平盘不变。
  // R'=.2649R+1.83G-1.0953B  G'=1.0132R-.0397G+.0266B  B'=.1887R-.6187G+1.4267B
  var MATRIX = '0.2649 1.83 -1.0953 0 0  '
             + '1.0132 -0.0397 0.0266 0 0  '
             + '0.1887 -0.6187 1.4267 0 0  '
             + '0 0 0 1 0';
  function installCanvasFilter() {
    if (document.getElementById('qt-flip-rg-defs')) return;
    var svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
    svg.setAttribute('id', 'qt-flip-rg-defs');
    svg.setAttribute('width', '0'); svg.setAttribute('height', '0');
    svg.style.cssText = 'position:absolute;width:0;height:0;pointer-events:none';
    svg.innerHTML = '<defs><filter id="qtFlipRG" color-interpolation-filters="sRGB">'
      + '<feColorMatrix type="matrix" values="' + MATRIX + '"/>'
      + '</filter></defs>';
    (document.body || document.documentElement).appendChild(svg);
    var css = document.createElement('style');
    css.setAttribute('id', 'qt-flip-rg-css');
    css.textContent = 'canvas[width]{filter:url(#qtFlipRG) !important;-webkit-filter:url(#qtFlipRG) !important}';
    (document.head || document.documentElement).appendChild(css);
  }
  installCanvasFilter();

  // ===== 2) HTML 图例色条：解析颜色 → 涨跌识别 → 应用同一矩阵 =====
  var MARK = 'data-qt-flip';

  function parseColor(s) {
    if (!s) return null;
    s = String(s).trim();
    var m = /^rgba?\(\s*([\d.]+)[,\s]+([\d.]+)[,\s]+([\d.]+)(?:[,\s/]+([\d.]+))?/.exec(s);
    if (m) return [+m[1], +m[2], +m[3], m[4] == null ? 1 : +m[4]];
    m = /^#([0-9a-f]{6})$/i.exec(s);
    if (m) return [parseInt(m[1].slice(0,2),16), parseInt(m[1].slice(2,4),16), parseInt(m[1].slice(4,6),16), 1];
    m = /^#([0-9a-f]{3})$/i.exec(s);
    if (m) return [parseInt(m[1][0]+m[1][0],16), parseInt(m[1][1]+m[1][1],16), parseInt(m[1][2]+m[1][2],16), 1];
    return null;
  }

  function kindOf(c) {
    if (!c) return null;
    var r = c[0], g = c[1], b = c[2], a = c[3];
    if (a != null && a < 0.12) return null;
    if (b > r + 14 && b > g + 14) return null;              // 蓝色 UI 跳过
    if (Math.max(r, g, b) < 45) return null;                // 过暗跳过
    if (g > r * 1.10 && g > b * 1.02) return 'up';          // 绿=涨
    if (r > g * 1.10 && r > b * 1.02) return 'down';        // 红=跌
    return null;                                             // 灰阶/平盘跳过
  }

  // 与 canvas 完全相同的矩阵（0-255 域，逐通道 clamp）
  function flip(c) {
    var r=c[0], g=c[1], b=c[2];
    var nr = 0.2649*r + 1.8300*g - 1.0953*b;
    var ng = 1.0132*r - 0.0397*g + 0.0266*b;
    var nb = 0.1887*r - 0.6187*g + 1.4267*b;
    function cl(v){ return Math.round(Math.max(0, Math.min(255, v))); }
    return 'rgb(' + cl(nr) + ',' + cl(ng) + ',' + cl(nb) + ')';
  }

  function processOne(el) {
    if (!el || el.nodeType !== 1) return;
    if (el.tagName === 'CANVAS') return;                     // canvas 交给滤镜处理
    if (el.getAttribute && el.getAttribute(MARK) === '1') return;
    var color = null;
    try {
      if (el.style && el.style.backgroundColor) color = parseColor(el.style.backgroundColor);
    } catch (e) {}
    var usedComputed = false;
    if (!color) {
      try {
        var cs = window.getComputedStyle(el);
        color = parseColor(cs.backgroundColor);
        usedComputed = true;
      } catch (e) {}
    }
    if (!kindOf(color)) return;
    var newColor = flip(color);
    try {
      el.style.setProperty('background-color', newColor, 'important');
      if (usedComputed) el.style.setProperty('background', newColor, 'important');
      el.setAttribute(MARK, '1');
    } catch (e) {}
  }

  function sweep() {
    var nodes = document.querySelectorAll('div, span, td, li');
    for (var i = 0; i < nodes.length; i++) processOne(nodes[i]);
  }

  sweep();
  [120, 450, 1000, 2200, 4500].forEach(function (t) { setTimeout(sweep, t); });
  window.addEventListener('load', function () { installCanvasFilter(); killCookieBanner(); sweep(); });

  var queued = false;
  try {
    var obs = new MutationObserver(function (muts) {
      var any = false;
      for (var i = 0; i < muts.length; i++) {
        if (muts[i].addedNodes && muts[i].addedNodes.length) { any = true; break; }
      }
      if (any && !queued) { queued = true; setTimeout(function () { queued = false; killCookieBanner(); sweep(); }, 90); }
    });
    obs.observe(document.documentElement, { childList: true, subtree: true });
  } catch (e) {}
})();
"""#
}
