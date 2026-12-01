import Foundation

/// 自选股 → GuruFocus 个股基本面 summary 页链接映射 + WebView 净化脚本。
///
/// URL 规则（用户确认样例 + 站点实测）：
/// - 港股腾讯 hk00700   → https://www.gurufocus.com/stock/HKSE:00700/summary
/// - 美股苹果 usAAPL    → https://www.gurufocus.com/stock/AAPL/summary
/// - 沪市茅台 sh600519  → https://www.gurufocus.com/stock/SHSE:600519/summary
/// - 深市平安 sz000001  → https://www.gurufocus.com/stock/SZSE:000001/summary
///
/// 站点代码规范：港股 `HKSE:` + 5 位零填充；沪市 `SHSE:`、深市 `SZSE:` + 6 位；
/// 美股纯 ticker 无前缀。大宗 / 外汇 / 指数等内部码（cm…）无对应页面，返回 nil，
/// UI 据此不显示菜单项，避免打开必然 404 的空页。
///
/// 净化脚本：仍加载原始 URL（保留站点自身 JS 渲染的 ROE / ROCE / Moat 等数据），
/// 只在文档开始/结束注入 CSS + JS，去掉 Cookie 同意横幅、登录/订阅弹窗、遮罩层与
/// 定价引导；选择器刻意避开表格/数值主体，防止误伤用户要读的基本面数据。
/// 纯字符串与纯函数放在 Core 层，供 UI 与 CoreSmoke 共用。
public enum GuruFocusLink {
    public static let base = "https://www.gurufocus.com"

    /// 内部代码 → summary 页 URL；不支持的标的返回 nil。
    public static func url(for code: String) -> URL? {
        guard let symbol = symbol(for: code) else { return nil }
        return URL(string: "\(base)/stock/\(symbol)/summary")
    }

    /// 内部代码 → GuruFocus symbol（大写）。纯函数，便于离线回归。
    public static func symbol(for code: String) -> String? {
        let s = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !s.isEmpty else { return nil }

        if s.hasPrefix("hk") {
            let raw = String(s.dropFirst(2))
            // 内部码统一 5 位零填充，GuruFocus 同样用 5 位，直接拼接。
            guard raw.count == 5, raw.allSatisfy(\.isNumber) else { return nil }
            return "HKSE:" + raw
        }
        if s.hasPrefix("us") {
            let raw = String(s.dropFirst(2))
            guard !raw.isEmpty,
                  raw.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }) else { return nil }
            return raw.uppercased()
        }
        if s.hasPrefix("sh") {
            let raw = String(s.dropFirst(2))
            guard raw.count == 6, raw.allSatisfy(\.isNumber) else { return nil }
            return "SHSE:" + raw
        }
        if s.hasPrefix("sz") {
            let raw = String(s.dropFirst(2))
            guard raw.count == 6, raw.allSatisfy(\.isNumber) else { return nil }
            return "SZSE:" + raw
        }
        return nil
    }

    /// 是否对该 URL 注入净化脚本（含 www 与裸域，排除钓鱼相似域）。
    public static func isGuruFocus(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "gurufocus.com" || host == "www.gurufocus.com"
    }

    // MARK: - 净化脚本

    /// CSS 规则集。刻意不用 `[class*="ad"]` 这类宽泛选择器——会误伤 `addWatchlist`
    /// 等主体控件与数据表格；只针对明确的 Cookie / 模态 / 订阅 / 定价引导容器。
    public static let noiseCSSRules: [String] = [
        // 0) Cookie / GDPR 同意横幅
        "[id*=\"cookie-consent\" i], [id*=\"cookiebanner\" i], [class*=\"cookie-banner\" i], [class*=\"cookie-consent\" i], [class*=\"consent-banner\" i], [class*=\"gdpr\" i], [class*=\"cc-banner\" i] { display:none !important; }",
        // 1) 弹窗遮罩 / 模态框（role 语义 + 明确 overlay 类名，不匹配普通容器）
        "[role=\"dialog\"], [role=\"alertdialog\"], [aria-modal=\"true\"], [class*=\"modal-backdrop\" i], [class*=\"modal-overlay\" i], [class*=\"popup-overlay\" i], [class*=\"overlay-mask\" i] { display:none !important; }",
        // 2) 订阅 / 升级 / 注册引导弹层
        "[class*=\"newsletter\" i], [class*=\"subscribe-modal\" i], [class*=\"paywall\" i], [class*=\"upgrade-modal\" i], [class*=\"register-modal\" i], [class*=\"signup-popup\" i] { display:none !important; }",
        // 3) 内联定价引导链接与 Premium 角标（站点实测：指向 /pricing 的推广项）
        "a[href*=\"/pricing\"], a[href*=\"/subscribe\"], img[alt*=\"Premium\" i] { display:none !important; }",
        // 4) 悬浮广告位（精确类名，不碰表格与图表）
        "[class*=\"floating-ad\" i], [class*=\"sticky-ad\" i], [class*=\"ad-overlay\" i] { display:none !important; }",
        // 5) ★ 付费墙 / 模糊内容：绝不 display:none（那会把 Summary 数据主体整块删掉，
        //    表现为「标签栏以下整片空白」）。只解除站点施加的模糊/淡出/遮罩滤镜，
        //    数据本来就在 DOM 里，去掉滤镜即可正常阅读。真正的 fixed 浮层由
        //    cleanupScript 的计算样式指纹识别后隐藏。
        // display:revert 把站点自带的 display:none 回滚到 UA 默认值（div→block / tr→table-row），
        // 既不会像 display:block 那样破坏表格行，也能确保被付费墙隐藏的数据真正出现。
        "[class*=\"paywall\" i], [class*=\"blur-content\" i], [class*=\"content-lock\" i], [class*=\"signup-wall\" i], [class*=\"read-more-content\" i] { display:revert !important; filter:none !important; -webkit-filter:none !important; opacity:1 !important; visibility:visible !important; -webkit-mask-image:none !important; mask-image:none !important; }",
    ]

    /// 在 documentStart 注入：拦截原生 alert/confirm/prompt，并预设 Cookie 同意标记，
    /// 从源头降低横幅/弹窗初始化概率（页面 inline script 常据此决定是否弹）。
    public static let suppressDialogsScript: String = #"""
(function () {
  try { window.alert = function () {}; } catch (e) {}
  try { window.confirm = function () { return true; }; } catch (e) {}
  try { window.prompt = function () { return null; }; } catch (e) {}
  try {
    var marks = ["gf_cookie_consent", "cookie_consent", "consentGiven", "user_consent"];
    for (var i = 0; i < marks.length; i++) {
      try {
        if (!localStorage.getItem(marks[i])) { localStorage.setItem(marks[i], "accepted"); }
      } catch (e) {}
    }
  } catch (e) {}
  try {
    if (document.cookie.indexOf("cookie_consent=") < 0) {
      document.cookie = "cookie_consent=accepted; path=/; max-age=31536000";
    }
  } catch (e) {}
})();
"""#

    /// 把规则集拼成 JS 字符串（单引号包裹，规则内部只用双引号，避免引号冲突）。
    private static var rulesJS: String {
        "[" + noiseCSSRules.map { "'" + $0 + "'" }.joined(separator: ",") + "].join('\\n')"
    }

    /// 在 documentEnd 注入：插入 CSS + 主动点击「接受」类按钮 + MutationObserver
    /// 持续清理站点延迟插入的弹窗/遮罩。定时任务与 MSN 净化保持一致（600/2000/5000ms）。
    /// 脚本主体用 raw string（#"""…"""#），内部正则的反斜杠全部字面化，
    /// 避免 Swift 把 `\(` 误判为字符串插值；动态 CSS 通过 __gfRules 全局量注入。
    public static let cleanupScript: String = "var __gfRules = " + rulesJS + ";\n" + #"""
    (function () {
      // ★ Cloudflare 验证页豁免（重开白屏的根因修复）：
      // GuruFocus 被 CF 拦截时返回「请稍候…/Just a moment/Attention Required」验证页，
      // 该页自身靠 JS challenge 完成验证并 reload。此前净化脚本的 sweep()/isDarkCurtain
      // 会 remove() 掉验证容器（role=dialog / 大面积遮罩），破坏 challenge → 永久空白。
      // 检测到验证特征立即原样返回：不注入 CSS、不删任何节点、不挂 observer。
      function isCFChallenge() {
        try {
          var t = (document.title || '') + ' ' +
                  (document.body ? (document.body.innerText || '').substring(0, 500) : '');
          return /just a moment|请稍候|attention required|checking your browser|ray id|security service|正在进行安全验证|security check|verify you are human|one moment/i.test(t);
        } catch (e) { return false; }
      }
      if (isCFChallenge()) { return; }

      // ★ 去破坏化：永不从 DOM 中 remove 节点。
      // 2026-11-24 实测修正：此前 hide() 无条件 display:none，配合旧的 paywall 规则
      // 会把 Summary 数据主体整块隐藏（截图：标签栏以下纯白，底部导航被顶上来）。
      // 现在隐藏前先做「内容主体保护」，命中则改为解除模糊而非隐藏。
      function isContentNode(el) {
        try {
          if (el.querySelector('table, canvas, svg')) return true;
          var t = (el.innerText || '').trim();
          if (t.length > 160) return true;
        } catch (e) {}
        return false;
      }

      // 解除站点自身的模糊 / 渐隐 / 锁内容效果——数据本来就在 DOM 里，
      // 去滤镜即可阅读，绝不能把容器 display:none。
      function reveal(el) {
        try {
          // ★ 绝不能移除行内 display 声明：站点 mega-menu 靠 inline display:none 收起，
          //   一旦移除就会像截图里那样整张 Tools 菜单被错误展开。只去滤镜即可。
          el.style.setProperty('filter', 'none', 'important');
          el.style.setProperty('-webkit-filter', 'none', 'important');
          el.style.setProperty('opacity', '1', 'important');
          el.style.setProperty('visibility', 'visible', 'important');
          el.style.setProperty('mask-image', 'none', 'important');
          el.style.setProperty('-webkit-mask-image', 'none', 'important');
          el.style.setProperty('clip-path', 'none', 'important');
        } catch (e) {}
      }

      // 真浮层判定：绝对/固定定位 + 覆盖大面积视口 + 文本很少，才允许隐藏。
      function isOverlayNode(el) {
        try {
          var cs = window.getComputedStyle(el);
          if (cs.position !== 'fixed' && cs.position !== 'absolute') return false;
          var r = el.getBoundingClientRect();
          var vw = window.innerWidth || document.documentElement.clientWidth;
          var vh = window.innerHeight || document.documentElement.clientHeight;
          if (r.width < vw * 0.5 || r.height < vh * 0.35) return false;
          if ((el.innerText || '').trim().length > 160) return false;
          return true;
        } catch (e) { return false; }
      }

      function hide(el) {
        if (!el) return;
        // 数据主体（表格 / 图表 / 长正文）一律不隐藏；只解除其模糊效果。
        if (isContentNode(el)) { reveal(el); return; }
        try { el.style.setProperty('display', 'none', 'important'); } catch (e) {}
      }

      // 付费墙 / 模糊容器：按几何判定区分「真浮层」与「内容容器」。
      function revealOrHide(el) {
        if (isOverlayNode(el)) { hide(el); } else { reveal(el); }
      }

      var CSS = __gfRules;
      try {
        var style = document.createElement('style');
        style.id = 'qt-gurufocus-clean-style';
        style.textContent = CSS;
        (document.head || document.documentElement).appendChild(style);
      } catch (e) {}

      // 主动点击 Cookie 接受按钮。★ 必须限定在 cookie/consent 容器内：
      // 旧版匹配过宽的 "OK"/"Accept" 会误点站点业务按钮，曾导致内容区被折叠。
      function acceptCookies() {
        try {
          var btns = document.querySelectorAll('button,[role=button],a');
          for (var i = 0; i < btns.length; i++) {
            var t = (btns[i].innerText || '').trim();
            if (!/^(接受全部|全部接受|接受|同意|我同意|知道了|Accept all|Accept|I agree|Got it)$/i.test(t)) continue;
            var p = btns[i], inConsent = false;
            for (var k = 0; k < 5 && p; k++) {
              var id = p.id || '';
              var cn = (typeof p.className === 'string') ? p.className : '';
              if (/cookie|consent|gdpr/i.test(id + ' ' + cn)) { inConsent = true; break; }
              p = p.parentElement;
            }
            if (inConsent) { try { btns[i].click(); } catch (e) {} }
          }
        } catch (e) {}
      }

      // 按明确选择器移除动态插入的弹窗/横幅；不触碰 ROE/ROCE/Moat 所在表格。
      function sweep(root) {
        // ★ 刻意不含 paywall / blur-content / content-lock：那些是内容容器，
        //   隐藏它们正是「半屏空白」的根因。统一交给 revealOrHide() 按几何判定处理。
        var sel = '[id*="cookie-consent" i],[class*="cookie-banner" i],[class*="cookie-consent" i],' +
                  '[class*="consent-banner" i],[class*="modal-backdrop" i],[class*="modal-overlay" i],' +
                  '[class*="popup-overlay" i],[class*="overlay-mask" i],[class*="newsletter" i],' +
                  '[class*="subscribe-modal" i],[class*="upgrade-modal" i],' +
                  '[class*="signup-popup" i],[role="dialog"],[aria-modal="true"]';
        try {
          var nodes = (root || document).querySelectorAll(sel);
          for (var i = 0; i < nodes.length; i++) {
            hide(nodes[i]);   // 非破坏性：只隐藏，不 remove
          }
        } catch (e) {}
      }

      // ===== 滚动触发的半透明黑色遮挡（付费墙 / 内容锁）=====
      // GuruFocus 下滚到一定深度会插入全屏 fixed 深色遮罩 + 模糊层。
      // 不依赖具体类名（Cloudflare 下拿不到源码），改用「计算样式指纹」识别：
      //   fixed/sticky + 高 z-index + 覆盖大面积视口 + (深色半透明背景 | 黑色渐变 | backdrop blur)。
      // 保护：含数据表格 / 数值主体 / 大面积正文的节点一律不动，避免误伤 ROE/ROCE/Moat。
      function isDarkCurtain(el) {
        try {
          var cs = window.getComputedStyle(el);
          // 必须是覆盖层定位：fixed（全屏浮层）或 sticky（吸顶渐隐）。
          if (cs.position !== 'fixed' && cs.position !== 'sticky') return false;
          var z = parseInt(cs.zIndex || '0', 10);
          if (isNaN(z) || z < 10) return false;          // z-index 低于 10 基本是普通吸顶控件
          var r = el.getBoundingClientRect();
          var vw = window.innerWidth || document.documentElement.clientWidth;
          var vh = window.innerHeight || document.documentElement.clientHeight;
          if (r.width < vw * 0.5 || r.height < vh * 0.35) return false;  // 必须覆盖大面积视口
          // 保护：表格 / 表单 / 大面积正文（用户要读的数据主体）不碰。
          if (el.querySelector('table')) return false;
          var txt = (el.innerText || '').trim();
          if (txt.length > 120) return false;
          // 背景特征：解析 rgb(a) 首组数值，判「暗色 + 半透明/实心黑」；
          // 渐变（background-image）里也含 rgba(...) 会被同一正则抓到，故无需分支。
          var bg = (cs.backgroundColor || '') + ' ' + (cs.backgroundImage || '');
          var m = bg.match(/rgba?\(\s*(\d{1,3})\s*,\s*(\d{1,3})\s*,\s*(\d{1,3})\s*(?:,\s*([\d.]+))?\s*\)/i);
          var darkBG = false;
          if (m) {
            var sum = parseInt(m[1], 10) + parseInt(m[2], 10) + parseInt(m[3], 10);
            var alpha = (m[4] !== undefined) ? parseFloat(m[4]) : 1;
            // RGB 之和 < 240 ≈ 深灰/黑系；alpha>0.15 排除完全透明背景。
            darkBG = sum < 240 && alpha > 0.15;
          }
          var blackGrad = /gradient/i.test(bg) && /(rgba\(\s*0\s*,\s*0\s*,\s*0|black|#000)/i.test(bg);
          // 模糊遮罩：backdrop-filter: blur() 且覆盖大面积。
          var blur = /blur\s*\(/i.test(cs.backdropFilter || '') || /blur\s*\(/i.test(cs.webkitBackdropFilter || '');
          return darkBG || blackGrad || blur;
        } catch (e) { return false; }
      }

      function killDarkCurtains(root) {
        try {
          var nodes = (root || document).querySelectorAll('div,section,aside');
          for (var i = 0; i < nodes.length; i++) {
            if (isDarkCurtain(nodes[i])) {
              hide(nodes[i]);   // 非破坏性：只隐藏，不 remove
            }
          }
        } catch (e) {}
      }

      // ★ 主动解除付费墙对数据主体的模糊 / 淡出 / 遮罩效果。
      // 这里「只去滤镜、不隐藏节点」是修复半屏空白的关键：GuruFocus 的 Summary
      // 数据本来就在 DOM 中，只是被 CSS filter/opacity/mask 视觉遮住或容器被误隐藏。
      function revealLockedContent(root) {
        var sel = '[class*="paywall" i],[class*="blur-content" i],[class*="content-lock" i],' +
                  '[class*="signup-wall" i],[class*="gate-overlay" i],[class*="gradient-overlay" i],' +
                  '[class*="read-more-overlay" i],[class*="blur-overlay" i]';
        try {
          var nodes = (root || document).querySelectorAll(sel);
          for (var i = 0; i < nodes.length; i++) revealOrHide(nodes[i]);
        } catch (e) {}
      }

      // 解除站点的滚动锁（付费墙常给 body/html 加 overflow:hidden 阻止下滑）。
      function unlockScroll() {
        try {
          document.body.style.overflow = 'auto';
          document.documentElement.style.overflow = 'auto';
        } catch (e) {}
      }

      function fullSweep(root) {
        sweep(root);
        revealLockedContent(root);
        killDarkCurtains(root);
        unlockScroll();
      }

      acceptCookies();
      fullSweep(document);
      window.addEventListener('load', function () { acceptCookies(); fullSweep(document); });
      setTimeout(function () { acceptCookies(); fullSweep(document); }, 600);
      setTimeout(function () { fullSweep(document); }, 2000);
      setTimeout(function () { fullSweep(document); }, 5000);

      // ★ 用户实测：下滚到一定深度才出现遮挡 → 滚动时高频清理（节流 100ms）。
      var lastScrollSweep = 0;
      function onScroll() {
        var now = Date.now();
        if (now - lastScrollSweep < 100) return;
        lastScrollSweep = now;
        fullSweep(document);
      }
      window.addEventListener('scroll', onScroll, { passive: true });
      window.addEventListener('touchmove', onScroll, { passive: true });

      // SPA / 延迟脚本：持续清理动态插入的节点（含属性变化，遮罩可能由 class/style 切换显隐）。
      try {
        var obs = new MutationObserver(function (muts) {
          for (var i = 0; i < muts.length; i++) {
            var added = muts[i].addedNodes;
            for (var j = 0; j < added.length; j++) {
              var n = added[j];
              if (!n || n.nodeType !== 1) continue;
              var id = n.id || '';
              var cn = (typeof n.className === 'string') ? n.className : '';
              if (/paywall|blur-content|content-lock|signup-wall|gate-overlay|gradient-overlay|read-more-overlay/i.test(id + ' ' + cn)) {
                revealOrHide(n);   // 内容容器去模糊；真浮层才隐藏
              } else if (/cookie-consent|cookie-banner|consent-banner|modal-backdrop|modal-overlay|popup-overlay|overlay-mask|newsletter|subscribe-modal|upgrade-modal|signup-popup/i.test(id + ' ' + cn)) {
                hide(n);           // 纯浮层才隐藏
              }
              if (isDarkCurtain(n)) { hide(n); }
            }
            // 遮罩也可能通过切换 class/style 由透明变可见。
            if (muts[i].type === 'attributes' && muts[i].target) {
              if (isDarkCurtain(muts[i].target)) {
                hide(muts[i].target);
              }
            }
          }
        });
        obs.observe(document.documentElement, {
          childList: true, subtree: true, attributes: true,
          attributeFilter: ['class', 'style']
        });
      } catch (e) {}
    })();
    """#
}
