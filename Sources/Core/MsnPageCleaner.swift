import Foundation

/// MSN 财经个股页 WebView 净化脚本。
///
/// 设计：仍加载原始 URL（保留 MSN 自身 JS 渲染的行情与图表），
/// 只在文档开始/结束注入 CSS + JS，隐藏 Cookie 同意横幅、广告、顶部导航、
/// 侧栏与相关推荐，并让行情主体占满宽度。
/// - 只针对 msn.cn / *.msn.cn 域名生效；stockanalysis.com 等外部站点保持原样。
/// - 纯字符串常量放在 Core 层，便于 CoreSmoke 离线回归。
public enum MsnPageCleaner {

    /// 是否对该 URL 注入净化脚本。
    public static func isMSN(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "msn.cn" || host.hasSuffix(".msn.cn")
    }

    /// CSS 规则集（每条形如 JS 字符串字面量内容，选择器用双引号）。
    /// 注意：绝不使用宽泛的 `[class*="ad"]`——会误伤 `addWatchlist` 等主体控件。
    ///
    /// ⚠️ DOM 实测（务必先读再改，见 README v2.16）：
    /// ```
    /// mainSideContentLayout
    /// ├── #leftStickyRail.mainContentArea  ← 左侧迷你自选列表（用户要去掉的"最新访问区"）
    /// └── sideContentArea                   ← ⚠️ 主行情区的父容器，绝不能隐藏！
    ///     └── #financeDetailComposition.mainContentGrid
    ///         ├── #fdc_header       股票名/价格(mainPrice)
    ///         ├── #fdc_quoteChart   K线图(#finance_details_card_v3)
    ///         └── #fdc_quoteProps   财务(factsTableV3)
    /// ```
    /// `quoteView` / `itemChartEmptyWrapper` 是 #leftStickyRail 里的迷你列表项，不是主行情图。
    /// `navigationBarContainer` 是 K线周期按钮(1天/5天/1月…)，`financeDetailHeader_root` 是价格头部，
    /// 两者都必须保留。v2.15 曾误隐藏三者导致行情区消失，v2.16 修正并加 CoreSmoke 防回归断言。
    public static let noiseCSSRules: [String] = [
        // 0) Cookie 同意横幅
        "#cmp-banner-sdk, [id*=\"cmp-banner\"], [class*=\"consent\"], [class*=\"cookie-banner\"] { display:none !important; }",
        // 1) 顶部广告横幅（截图里的 Booking 卡片：bannerAds / displayAds 容器，客户端注入）
        "[class*=\"bannerAds\"], [class*=\"bannerAdsContainer\"], [class*=\"displayAds\"], [class*=\"displayAdsContainer\"], [class*=\"nativeAd\"], [class*=\"sponsor\"], iframe, ins, [class*=\"AdSlot\"] { display:none !important; }",
        // 2) 左侧迷你自选列表（用户说的"最新访问区"）——用精确 id，不碰 sideContentArea
        "#leftStickyRail, #FinanceWatchlistPageV2 .miniViewContiner-DS-EntryPoint1-1 { display:none !important; }",
        // 3) 顶部站点条 / 空白占位（都不在行情区内）
        "#topStrip, .topStrip-DS-EntryPoint1-1, .fixedCommonHeader-DS-EntryPoint1-1, .windowsHeaderSpace-DS-EntryPoint1-1 { display:none !important; }",
        // 4) 右栏：广告 + 资讯/洞察卡片（id 精确，主行情在 #financeDetailComposition 内，不受影响）
        "#fdc_sideCards, #rightRailAds_undefined, .sideRailCardContainer-DS-EntryPoint1-1, .sideCard-DS-EntryPoint1-1 { display:none !important; }",
        // 5) 其它广告位（精确类名，避免误伤主体）
        "[class*=\"adsContainer\"], [class*=\"simpleAdContainer\"], [class*=\"rightRailSimpleAd\"], [class*=\"financeNewsContainer\"] { display:none !important; }",
        // 6) 相关推荐 / 页脚（filmstrip 是顶部横条推荐，非行情）
        ".filmstrip-DS-EntryPoint1-1, [class*=\"filmstrip\"], [class*=\"filmStrip\"], [class*=\"Footer\"], footer { display:none !important; }",

        // ===== 布局重构 v2.20：强制全宽铺满（根因：MSN 内部大量固定 612/580px 卡片容器）=====
        // DOM 实测（548KB 样本）：这些容器全部写死宽度，父容器铺满也没用 —— 必须逐个覆盖。
        //   .mainSideContentLayout: grid 1fr 612px 1fr（多套媒体查询）
        //   .mainContentGrid:        grid 300px × 4
        //   .cardContainer / .aggregationCardContainer:  width 612px
        //   .mainCard / .intervalRow / .suggest:          width 580px
        //   .financeDetailHeader_root / .floatingBar:     width 612/924px
        // 统一策略：外层拆 grid → 所有卡片容器 width:100% + max-width:none + box-sizing。
        "html, body { margin:0 !important; padding:0 !important; width:100% !important; max-width:none !important; background:#0f1a2b !important; }",
        // 外层布局：拆掉所有 grid（含媒体查询里的 1fr 612px 1fr），改流式块级
        "[class*=\"mainSideContentLayout\"], [class*=\"mainContentLayout\"], [class*=\"mainSideContentLayout2\"] { display:block !important; width:100% !important; max-width:none !important; min-height:initial !important; grid-template-columns:none !important; }",
        ".sideContentArea-DS-EntryPoint1-1 { display:block !important; width:100% !important; max-width:none !important; margin:0 !important; padding:0 8px !important; box-sizing:border-box !important; }",
        // 主行情 4×300px grid 拆成单列
        "[class*=\"mainContentGrid\"] { display:block !important; width:100% !important; max-width:none !important; grid-template-columns:none !important; }",
        "#financeDetailComposition > div, [class*=\"mainContentArea\"] { width:100% !important; max-width:none !important; margin-left:0 !important; margin-right:0 !important; box-sizing:border-box !important; }",
        // ★ 核心修复：所有写死 612/580/924px 的卡片容器强制全宽（这是右侧空白的真正来源）
        "[class*=\"cardContainer\"], [class*=\"aggregationCardContainer\"], [class*=\"mainCard\"], [class*=\"intervalRow\"], [class*=\"financeDetailHeader_root\"], [class*=\"floatingBar\"], [class*=\"financeDetailsCard\"], [class*=\"factsTable\"], [class*=\"itemChart\"] { width:100% !important; max-width:none !important; min-width:0 !important; box-sizing:border-box !important; }",
        // 头部 grid（hasOpenAccountBtn 那套 calc(100%-120px) 120px）也拉平
        "[class*=\"hasOpenAccountBtn\"] { display:block !important; width:100% !important; max-width:none !important; }",
    ]

    /// 主行情区必须保留的关键节点——CoreSmoke 用它们断言"未被隐藏"，防止再次误伤。
    public static let protectedSelectors: [String] = [
        "sideContentArea", "mainContentGrid", "financeDetailComposition",
        "fdc_header", "fdc_quoteChart", "fdc_quoteProps",
        "financeDetailHeader_root", "navigationBarContainer", "finance_details_card_v3",
    ]

    /// 在 documentStart 注入：让页面的 getCookieConsentRequired() 恒返回 false，
    /// 从源头阻止 Cookie 横幅初始化（页面 inline script 里的函数声明会被不可配置属性吞掉）。
    public static let cookieOverrideScript: String = #"""
(function () {
  try {
    Object.defineProperty(window, "getCookieConsentRequired", {
      value: function () { return false; },
      writable: false, configurable: false
    });
  } catch (e) {}
})();
"""#

    /// 在 documentEnd 注入：插入 CSS + 持续清理动态插入的 Cookie 横幅/广告节点。
    private static var rulesJS: String {
        "[" + noiseCSSRules.map { "'" + $0 + "'" }.joined(separator: ",") + "].join('\\n')"
    }

    public static let cleanupScript: String = """
    (function () {
      var CSS = \(rulesJS);
      try {
        var style = document.createElement('style');
        style.id = 'qt-msn-clean-style';
        style.textContent = CSS;
        (document.head || document.documentElement).appendChild(style);
      } catch (e) {}

      // 识别并移除客户端注入的推广卡片：带“广告/推广/券商开户/sponsored”文案且体积小的浮动块。
      function killPromo(root) {
        var nodes = (root || document).querySelectorAll('div,aside,section');
        for (var i = 0; i < nodes.length; i++) {
          var n = nodes[i];
          var cls = (typeof n.className === 'string') ? n.className : '';
          if (/promo|sponsor|advert|broker|openAccount|推广|开户/i.test(cls)) {
            try { n.remove(); } catch (e) {}
            continue;
          }
          // 文案特征：含“推广券商开户”或“广告”且是叶子卡片（避免误伤行情主体）
          var txt = (n.innerText || '').trim();
          if (txt.length > 0 && txt.length < 80 &&
              /推广券商开户|券商开户|ADVERTISEMENT|^广告$|广告\\s*$/.test(txt) &&
              n.querySelector('button,[role=button],svg,[class*=close]')) {
            try { n.remove(); } catch (e) {}
          }
        }
      }
      // 把 JS 运行时写到卡片上的 inline 固定宽度清掉（媒体查询/脚本可能覆盖 CSS）
      function flattenWidths(root) {
        var nodes = (root || document).querySelectorAll('[class*=cardContainer],[class*=aggregationCard],[class*=mainCard],[class*=intervalRow],[class*=mainContentGrid],[class*=mainSideContentLayout]');
        for (var i = 0; i < nodes.length; i++) {
          var st = nodes[i].style;
          if (st && st.width) st.setProperty('width', '100%', 'important');
        }
      }
      // 运行时宽度归一：AI洞察等区块由 JS 客户端渲染/portal，SSR 无 class 可枚举。
      // 按“实际渲染宽度”识别：块级容器被锁在 500~820px 且明显窄于窗口 → 强制全宽。
      // 只作用于块级容器(有子元素)，不碰叶子(按钮/小卡片/SVG)，避免误伤快速比较卡与图表。
      function normalizeWidths() {
        try {
          var vw = document.documentElement.clientWidth || window.innerWidth;
          var all = document.querySelectorAll('div,section');
          for (var i = 0; i < all.length; i++) {
            var el = all[i];
            if (el.children.length === 0) continue;           // 叶子节点跳过
            var w = parseFloat(window.getComputedStyle(el).width) || 0;
            if (w >= 500 && w <= 820 && (vw - w) > 100) {
              el.style.setProperty('width', '100%', 'important');
              el.style.setProperty('max-width', 'none', 'important');
              el.style.setProperty('box-sizing', 'border-box', 'important');
            }
          }
        } catch (e) {}
      }
      function sweep() {
        try {
          var banner = document.getElementById('cmp-banner-sdk');
          if (banner) banner.remove();
        } catch (e) {}
        killPromo(document);
        flattenWidths(document);
        normalizeWidths();
        // 主动点击各种语言的“接受/同意”按钮，写入用户选择
        try {
          var btns = document.querySelectorAll('button,[role=button],a');
          for (var i = 0; i < btns.length; i++) {
            var t = (btns[i].innerText || '').trim();
            if (/^(接受全部|全部接受|接受|同意|我同意|知道了|Accept all|Accept|I agree|OK)$/i.test(t)) {
              try { btns[i].click(); } catch (e) {}
            }
          }
        } catch (e) {}
      }
      sweep();
      window.addEventListener('load', sweep);
      // 页面为 SPA，行情图异步渲染完后再清一次宽度
      setTimeout(sweep, 800);
      setTimeout(sweep, 2500);
      setTimeout(sweep, 5000);

      // 页面为 SPA：动态插入的横幅/广告节点持续清理
      try {
        var obs = new MutationObserver(function (muts) {
          for (var i = 0; i < muts.length; i++) {
            var added = muts[i].addedNodes;
            for (var j = 0; j < added.length; j++) {
              var n = added[j];
              if (!n || n.nodeType !== 1) continue;
              var id = n.id || '';
              var cn = (n.className && n.className.baseVal !== undefined) ? n.className.baseVal : (n.className || '');
              if (/cmp-banner|consent|cookie-banner/i.test(id + ' ' + cn)) {
                try { n.remove(); } catch (e) {}
              }
              // 动态注入的推广/广告卡片与固定宽度容器，节流处理（observer 回调里直接跑）
              if (/promo|sponsor|advert|bannerAds|displayAds|nativeAd/i.test(cn)) {
                try { n.remove(); } catch (e) {}
              }
            }
          }
        });
        obs.observe(document.documentElement, { childList: true, subtree: true });
      } catch (e) {}
    })();
    """
}
