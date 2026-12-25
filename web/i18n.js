/* QuoteTerminal Web 中英双语层：默认跟随浏览器语言，顶栏按钮可切换并记住偏好。 */
(function () {
  var EN = {"A 股":"A-Shares","港股":"HK","美股":"US","其他":"Other","中国A股":"China A-Shares","万亿":"T","亿":"","万":"","正在连接…":"Connecting…","正在加载…":"Loading…","正在加载":"Loading ","刷新中…":"Refreshing…","刷新失败":"Refresh failed","刷新":"Refresh","暂无":"N/A","图 —":"Chart —","图 ":"Chart ","报价 ":"Quote ","行情时间 ":"Quote time "," · 行情时间 ":" · Quote time ","图表数据截至 ":"Chart data as of ","图表数据时间未知":"Chart data time unknown","探测超时":"Probe timeout","直连":"Direct","代理":"Proxy","实时 · 代理":"Live · Proxy","浏览器直连":"Browser direct","自动刷新已暂停":"Auto-refresh paused","断流 · 显示本地快照":"Disconnected · Showing local snapshot","数据陈旧 · ":"Stale · ","s 未更新":"s since last update","行情延时 · ":"Quote delayed · "," 分钟":" min","打开页面自动刷新 · 右键管理自选":"Auto-refresh on · Right-click to manage watchlist","自动刷新已关闭 · 点顶部「刷新」手动更新":"Auto-refresh off · Click Refresh above to update","数据陈旧 / 断流":"Stale / Disconnected","更新超时或连接失败，显示本地快照，可按 R 手动重试":"Update timeout or connection failed; showing local snapshot. Press R to retry.","同源后端正常抓取，圆点呼吸表示在线":"Same-origin backend healthy; pulsing dot means online","后端不可达，自动改用浏览器直连行情":"Backend unreachable; automatically switched to browser-direct quotes","本地快照（接口不可用）":"local snapshot (API unavailable)"," 只 · 本地快照（接口不可用）":" stocks · Local snapshot (API unavailable)"," 只 · 市值比例 · 实时":" stocks · Market-cap weighted · Live"," 只":" stocks"," 条":" items"," 项":" items"," 根":" bars","QuoteTerminal Web · 自选股轻量终端":"QuoteTerminal Web · Lightweight Watchlist Terminal","自选股":"Watchlist","自选股 ":"Watchlist ","数据来自腾讯公开行情接口":"Data from Tencent public quote API","日K":"1D","周K":"1W","月K":"1M","季K":"1Q","年K":"1Y","分时":"Intraday","无副图":"None","走势图加载中…":"Loading chart…","K线与分时走势图":"Candlestick & intraday chart","滚轮/↑↓ 缩放 · 拖动/←→ 平移 · Z/X 缩放 · 0 复位 · 悬停看十字光标":"Wheel / ↑↓ zoom · Drag / ←→ pan · Z/X zoom · 0 reset · Hover for crosshair","相关新闻":"Related News","相关新闻 ":"Related News ","点击标题在窗口中阅读":"Click a headline to read in a window","正在加载该股新闻…":"Loading news for this symbol…","暂无相关新闻":"No related news","  暂无新闻":"  No news","热力图":"Heatmap","基本面":"Fundamentals","主题":"Theme","CLI":"CLI","打开市场热力图窗口 (M)":"Open market heatmap (M)","打开命令行窗口 (T)":"Open command line (T)","打开个股基本面窗口 (空格)":"Open symbol fundamentals (Space)","立即刷新实时行情 (R)":"Refresh live quotes (R)","切换深浅主题":"Toggle light / dark theme","操作说明与快捷键 (?)":"Shortcuts & help (?)","操作说明":"Help","操作说明 · 键盘与鼠标":"Help · Keyboard & Mouse","对齐本地 App 键位":"Matches native app shortcuts","添加自选股":"Add Symbol","添加自选标的":"Add Watchlist Symbol","输入代码 / 名称，如 hk00700、腾讯、MU":"Enter code / name, e.g. hk00700, Tencent, MU","数据来自本地股票池，实时行情由浏览器直连公开接口获取":"Symbols from local catalog; live quotes fetched directly from public APIs"," · 右键操作":" · Right-click actions","查看该股行情":"View Quote","查看基本面":"View Fundamentals","笔记":"Notes","在 MSN 财经打开":"Open in MSN Money","在 stockanalysis 打开":"Open in stockanalysis","从自选中删除":"Remove from Watchlist","取消":"Cancel","删除":"Remove","自选股操作菜单":"Watchlist context menu","删除确认":"Confirm removal","确定要从自选中删除 <b></b> 吗？此操作只影响你当前浏览器里的自选列表。":"Remove <b></b> from your watchlist? This only affects the watchlist in this browser."," · MSN 财经":" · MSN Money","MSN 财经 · ":"MSN Money · ","可在下方按钮打开 MSN 财经的个股行情页（新标签页）。":"Use the button below to open the MSN Money quote page (new tab).","可在下方按钮打开 stockanalysis 的基本面页（新标签页）。":"Use the button below to open the stockanalysis statistics page (new tab).","已有笔记":"Has notes","查看/编辑 ":"Edit ","添加 ":"Add "," 笔记（关闭窗口自动保存）":" notes (auto-saved on close)","笔记 · ":"Notes · ","已有笔记 · 关闭窗口自动保存 · 清空内容后关闭即删除（保存在当前浏览器）":"Existing note · Auto-saved on close · Clearing and closing deletes it (stored in this browser)","新建笔记 · 关闭窗口自动保存 · 清空内容后关闭即删除（保存在当前浏览器）":"New note · Auto-saved on close · Clearing and closing deletes it (stored in this browser)","关闭窗口自动保存 · 清空内容后关闭即删除（保存在当前浏览器）":"Auto-saved on close · Clear content and close to delete (stored in this browser)","纯文本 · 关闭自动保存":"Plain text · Auto-save on close","关闭并保存":"Close & save","个股笔记":"Symbol Notes","个股笔记内容":"Symbol note content","写下这只股票的观察、逻辑或备忘…":"Write observations, thesis, or reminders for this symbol…","K 线左上 / 右键菜单打开个股笔记，关闭自动保存":"Notebook icon above the chart or right-click menu opens notes; auto-saved on close","笔记本图标":"Notebook icon","名称":"Name","代码":"Code","现价":"Price"," 现价 ":" Price ","涨跌":"Change","   涨跌 ":"   Change ","今开":"Open","  今开 ":"  Open ","最高":"High","  最高 ":"  High ","最低":"Low","  最低 ":"  Low ","昨收":"Prev Close","  昨收 ":"  Prev Close ","成交量":"Volume","  成交量 ":"  Volume ","成交额":"Turnover","  成交额 ":"  Turnover ","市盈率":"P/E","市净率":"P/B","   市净率 ":"   P/B ","市盈率 TTM":"P/E (TTM)","市净率 PB":"P/B"," 市盈率":" P/E","(静态)":"(static)"," 时间 ":" Time ","更新时间":"Updated","  开 ":"  O "," 高 ":" H ","  高 ":"  H "," 低 ":" L ","  低 ":"  L "," 收 ":" C ","  收 ":"  C ","  量 ":"  Vol "," 市值 ":" Mkt Cap "," 相关新闻 ":" Related News ","市场热力图":"Market Heatmap","热力图加载中…":"Loading heatmap…","暂无热力图数据":"No heatmap data","面积=市值 · 红涨绿跌":"Size = Market Cap · Red up / Green down","<br>涨跌 <span class=\"":"<br>Change <span class=\"","%</span><br>市值 ":"%</span><br>Mkt Cap ","<br>行业 ":"<br>Sector ","新闻阅读":"News Reader","新闻阅读 · ":"News Reader · ","浏览器打开 ↗":"Open in browser ↗"," · 来源：":" · Source:","此页面禁止内嵌，请点右上角「浏览器打开 ↗」阅读原文。":"Embedding is blocked. Click \"Open in browser ↗\" at top right to read the original.","原文页面限制在窗口内直接显示。下面按钮可在浏览器中打开完整原文（新标签页）。":"This page cannot be embedded. Use the button below to read the original in a browser (new tab).","在浏览器中阅读原文 ↗":"Read original in browser ↗","在浏览器中打开 ↗":"Open in browser ↗","该站点限制在窗口内直接显示。点击下方按钮即可在系统浏览器中打开完整页面（新标签页）。":"This site blocks embedding. Click below to open the full page in your browser (new tab).","新闻原文":"News article","输入 help 查看命令":"Type help for commands","q hk00700 / kline usAAPL --limit 20 / news 腾讯 / help":"q hk00700 / kline usAAPL --limit 20 / news Tencent / help","个股基本面":"Symbol Fundamentals","基本面 · ":"Fundamentals · ","本地缓存 · stockanalysis 口径":"Local cache · stockanalysis figures","筛选字段，如 PE、ROE、市值、营收…":"Filter fields, e.g. PE, ROE, Market Cap, Revenue…","筛选基本面字段":"Filter fundamental fields","本地基本面缓存暂无 ":"No local fundamentals cache for ","，可点右上角「基本面」窗口查看可用标的（当前缓存 ":"; open the Fundamentals window above to see available symbols ("," 只）。":" symbols).","  [缓存时间] ":"  [Cached] "," 估值总览 · 来源 ":" Valuation Overview · Source "," 基本面摘要 · 来源 ":" Fundamentals Summary · Source "," ROE（净资产收益率）":" ROE (Return on Equity)","：暂无该字段":": field unavailable","  [提示] 数据源无推导值，可稍后用「基本面」窗口更新。":"  [Note] No derived values from source; try refreshing in the Fundamentals window later."," ROCE（投入资本回报率）":" ROCE (Return on Capital Employed)"," 股东结构 · 来源 ":" Shareholders · Source "," 机构/股东持仓 · 来源 ":" Institutional / Shareholder Holdings · Source ","  ↳ 正在抓取 ":"  ↳ Fetching "," 的基本面数据…":" fundamentals…","  未能获取 ":"  Could not load "," 的基本面":" fundamentals","（数据源暂不可达）":"(data source temporarily unreachable)","  提示：可点顶部「基本面」窗口查看，或稍后重试（本地缓存 ":"  Tip: Open the Fundamentals window above or retry later ("," 只可离线查询）。":" symbols available offline).","基本面需后端代理":"Fundamentals require the backend proxy","来源 ":"Source "," · 缓存 ":" · Cached ","缓存":"Cached","实时抓取":"Live fetch","正在通过后端代理抓取 ":"Fetching fundamentals via backend proxy for "," 的完整基本面…":"…","快照模式不支持字段筛选":"Field filtering is not available in snapshot mode","后端代理暂不可用，无法抓取完整基本面。<br>可右上角「在浏览器中打开 ↗」或用右键菜单查看完整数据。":"Backend proxy unavailable; full fundamentals cannot be fetched.<br>Use \"Open in browser ↗\" above or the context menu for full data.","实时快照 · 关键指标（后端代理暂不可用）":"Live snapshot · Key metrics (backend proxy unavailable)","行情与估值":"Quotes & Valuation","估值总览":"Valuation Overview","盈利能力":"Profitability","财务健康":"Financial Health","分析师预期":"Analyst Estimates","利润表":"Income Statement","资产负债表":"Balance Sheet","现金流量":"Cash Flow","股息与回报":"Dividends & Returns","股价统计":"Price Statistics","股本结构":"Share Structure","重要日期":"Key Dates","其它":"Other","没有匹配「":"No fields matching \"","」的字段":"\"","QuoteTerminal Web CLI · 本地数据 + 浏览器直连行情":"QuoteTerminal Web CLI · Local data + browser-direct quotes","  q / quote SYM        实时报价（价/涨跌/量/额/PE/市值）":"  q / quote SYM        Live quote (price/change/vol/turnover/PE/mkt cap)","  val SYM              估值：PE / PB / 市值 / PS / EV":"  val SYM              Valuation: PE / PB / Mkt Cap / PS / EV","  fa SYM               基本面摘要（估值/盈利/股息/评级）":"  fa SYM               Fundamentals summary (valuation/earnings/dividends/ratings)","  ro SYM               ROE（净资产收益率）":"  ro SYM               ROE (Return on Equity)","  roce SYM             ROCE（投入资本回报率）":"  roce SYM             ROCE (Return on Capital Employed)","  mc SYM               市值":"  mc SYM               Market Cap","  pe SYM [--ttm|--static]   市盈率 / 市净率":"  pe SYM [--ttm|--static]   P/E / P/B","  hold SYM [--top]     股东结构（--top 只看主要股东）":"  hold SYM [--top]     Shareholders (--top: major holders only)","  inst SYM             机构持仓":"  inst SYM             Institutional holdings","  news SYM             个股新闻":"  news SYM             Symbol news","  kline SYM [--period day|week|month] [--limit N]   K线":"  kline SYM [--period day|week|month] [--limit N]   Candles","  ta SYM               技术指标 MA / MACD / KDJ / RSI":"  ta SYM               Technical indicators MA / MACD / KDJ / RSI","  watch                自选股总览":"  watch                Watchlist overview","  log                  数据源诊断":"  log                  Data source diagnostics","  help / clear         帮助 / 清屏":"  help / clear         Help / clear screen","SYM 可写代码（hk00700 / sh600519 / usAAPL）、裸代码（00700 / 000651 / TSLA）或名称（腾讯 / 格力电器）。":"SYM accepts codes (hk00700 / sh600519 / usAAPL), bare codes (00700 / 000651 / TSLA), or names (Tencent / Gree).","别名：q=quote val=valuation fa=fund/fundamentals ro=roe roce=roic mc=cap/marketcap hold=shareholders inst=institution ta=tech watch=w/list。":"Aliases: q=quote val=valuation fa=fund/fundamentals ro=roe roce=roic mc=cap/marketcap hold=shareholders inst=institution ta=tech watch=w/list.","Tab 键填入最近悬停/当前自选股代码。":"Press Tab to complete the last hovered / current watchlist code.","未知命令：":"Unknown command: ","（输入 help 查看可用命令）":"(type help for available commands)","缺少标的：例 ":"Missing symbol, e.g. ","未找到标的：":"Symbol not found: ","（可写 sh/sz/hk/us 代码、裸代码或名称）":"(use sh/sz/hk/us code, bare code, or name)","  [来源] 腾讯公开行情接口 · ":"  [Source] Tencent public quote API · ","本地暂无 ":"No local "," 的 K 线数据":" candle data","K 线数据不足（需 ≥20 根），暂无法计算技术指标":"Insufficient candle data (need ≥20 bars) for technical indicators"," 技术指标 · 基于 ":" Technical indicators · Based on "," 根日K":" daily bars","   柱 ":"   bars ","   最新收盘 ":"   Last close ","  [来源] 浏览器 K 线本地计算（对齐本地 app 指标口径）":"  [Source] Computed locally in browser (matches native app)","  [来源] 腾讯财经 K 线 · 浏览器拉取缓存":"  [Source] Tencent Finance candles · Cached in browser","QuoteTerminal Web CLI · 数据源诊断":"QuoteTerminal Web CLI · Data source diagnostics","  行情 / K线 / 新闻：腾讯公开接口（同源代理 + 浏览器直连回退）":"  Quotes / Candles / News: Tencent public API (same-origin proxy + browser-direct fallback)","  基本面缓存：":"  Fundamentals cache: "," 只（顶部「基本面」窗口可查询更多）":" symbols (open Fundamentals window above for more)","  本地股票池：":"  Local symbol catalog: "," 只 · 自选：":" symbols · Watchlist: ","  说明：网页版无本地 refresher 日志，数据异常时可用刷新按钮或检查网络。":"  Note: Web edition has no local refresher log; use Refresh or check your network if data looks stale.","QuoteTerminal Web CLI 已就绪。输入 help 查看命令。":"QuoteTerminal Web CLI ready. Type help for commands.","下列快捷键在":"These shortcuts work when","没有输入焦点":"no input is focused","时生效（输入框内只响应 Esc 与对应输入操作）。部分键位是本地 App 的映射，网页版行为见说明。":"(inside inputs, only Esc and input-specific keys apply). Some keys mirror the native app; see notes below.","全局快捷键":"Global Shortcuts","打开 CLI 工作区":"Open CLI workspace","打开市场热力图":"Open market heatmap","打开个股新闻窗口":"Open symbol news window","空格":"Space","打开个股基本面窗口":"Open symbol fundamentals","立即刷新实时行情":"Refresh live quotes now","激活自选栏键盘导航":"Activate watchlist keyboard navigation","激活 K 线键盘操作":"Activate chart keyboard controls","打开本操作说明":"Open this help window","关闭当前窗口 / 菜单":"Close current window / menu","自选栏（鼠标悬停列表，或按":"Watchlist (hover the list, or press","锁定）":"to lock)","逐行移动焦点高亮":"Move focus highlight row by row","在当前行呼出右键菜单":"Open context menu for the current row","收起右键菜单":"Dismiss context menu","右键菜单打开时":"When the context menu is open","在菜单项之间选择":"Select between menu items","确认选中项":"Confirm selected item","取消并关闭菜单":"Cancel and close menu","K 线图（鼠标悬停图表，或按":"Chart (hover the chart, or press","激活）":"to activate)","移动十字光标，到边缘时平移视图":"Move crosshair; pan view at the edges","放大（减少可见 K 线数）":"Zoom in (fewer candles)","缩小（增加可见 K 线数）":"Zoom out (more candles)","复位缩放与平移":"Reset zoom and pan","滚轮":"Wheel","缩放 K 线":"Zoom candles","拖动":"Drag","左右平移视图":"Pan view left / right","注：本地 App 的 ↑/↓ 为「横线微调」、缩放用 Z/X；网页版按你的要求把 ↑/↓ 也接成缩放，两种键位均可缩放。":"Note: In the native app ↑/↓ nudge the crosshair and Z/X zoom; in the web edition ↑/↓ also zoom as requested.","CLI 工作区（输入框内）":"CLI Workspace (inside input)","执行命令":"Run command","翻查历史命令":"Browse command history","用悬停/当前自选代码补全命令行":"Complete with last hovered / current watchlist code","关闭 CLI 窗口":"Close CLI window","新闻列表（鼠标悬停新闻区）":"News List (hover the news area)","逐条移动焦点":"Move focus item by item","打开高亮新闻的阅读窗口":"Open highlighted article in reader","鼠标":"Mouse","左键":"Left click","选中个股 / 点击新闻标题开窗":"Select symbol / click headline to open","右键":"Right click","自选行呼出操作菜单":"Open context menu on a watchlist row","悬停":"Hover","图表显示十字光标与数值":"Show crosshair and values on chart","数据状态与指标副图":"Feed Status & Indicator Panes","图表工具栏切换 K 线指标副图":"Switch candle indicator panes in the chart toolbar","触屏操作（手机 / 平板）":"Touch Controls (Phone / Tablet)","轻点":"Tap","选中个股 / 打开新闻标题":"Select symbol / open news article","长按":"Long press","自选行呼出操作菜单（同右键）":"Context menu on watchlist row (same as right-click)","单指拖动":"One-finger drag","平移 K 线并查看十字光标数值":"Pan candles and inspect crosshair values","双指捏合":"Two-finger pinch","缩放 K 线显示的根数":"Zoom the number of visible candles","轻点色块":"Tap a tile","热力图查看个股（不加入自选）":"Inspect a symbol in heatmap (does not add to watchlist)","关闭":"Close","折叠":"Collapse","最大化":"Maximize","命令行工作区":"CLI Workspace","200日均线":"200-Day MA","20日均成交量":"20-Day Avg Volume","50日均线":"50-Day MA","52周涨跌幅":"52-Week Change","EBITDA率":"EBITDA Margin","EBIT率":"EBIT Margin","EPS增速预测(3Y)":"EPS Growth Est. (3Y)","EV/盈利":"EV / Earnings","EV/自由现金流":"EV / Free Cash Flow","EV/营收":"EV / Revenue","上月空头仓位":"Short Interest (Prev Month)","人均利润":"Profit / Employee","人均营收":"Revenue / Employee","企业价值":"Enterprise Value","内部人持股":"Insider Ownership","净借贷":"Net Debt","净利润":"Net Income","净利率":"Net Margin","净现金":"Net Cash","净资产收益率 (ROE)":"Return on Equity (ROE)","分析师一致评级":"Analyst Consensus Rating","分析师数量":"Analyst Count","利息保障倍数":"Interest Coverage","加权平均资本成本 (WACC)":"WACC","员工人数":"Employees","回补天数":"Days to Cover","回购收益率":"Buyback Yield","存货周转率":"Inventory Turnover","实际税率":"Effective Tax Rate","市值":"Market Cap","市净率(有形)":"P/TBV","市现率(经营现金流)":"P/OCF","市现率(自由现金流)":"P/FCF","市盈率 (TTM)":"P/E (TTM)","市销率":"P/S","当前股本类别":"Current Share Class","总债务":"Total Debt","总资产周转率":"Asset Turnover","总资产收益率 (ROA)":"Return on Assets (ROA)","所得税":"Income Tax","投入资本回报率 (ROIC)":"Return on Invested Capital (ROIC)","折旧摊销":"Depreciation & Amortization","拆股比例":"Split Ratio","拆股类型":"Split Type","最近拆股日":"Last Split Date","机构持股":"Institutional Ownership","林奇上行空间":"Lynch Upside","林奇合理价":"Lynch Fair Value","格雷厄姆上行空间":"Graham Upside","格雷厄姆公式上行空间":"Graham Formula Upside","格雷厄姆公式价":"Graham Formula Value","格雷厄姆数":"Graham Number","每股净现金":"Net Cash / Share","每股净资产":"Book Value / Share","每股收益 (EPS)":"EPS","每股股息":"Dividend / Share","每股自由现金流":"FCF / Share","毛利润":"Gross Profit","毛利率":"Gross Margin","派息率":"Payout Ratio","流动比率":"Current Ratio","流通在外股数":"Shares Outstanding","现金及等价物":"Cash & Equivalents","盈利收益率":"Earnings Yield","目标价":"Price Target","目标价空间":"Target Upside","相对强弱指数 (RSI)":"RSI","税前利润":"Pre-Tax Income","税前利润率":"Pre-Tax Margin","空头仓位":"Short Interest","空头占流通股":"Short % of Float","空头占自由流通股":"Short % of Free Float","经营现金流":"Operating Cash Flow","股东总回报率":"Total Shareholder Return","股东权益(账面)":"Shareholders' Equity (Book)","股息同比增长":"Dividend Growth YoY","股息率":"Dividend Yield","股数同比变动":"Share Change YoY","股数环比变动":"Share Change QoQ","自由流通股":"Free Float","自由现金流":"Free Cash Flow","自由现金流收益率":"FCF Yield","自由现金流派息率":"FCF Payout Ratio","自由现金流率":"FCF Margin","营业利润":"Operating Income","营业利润率":"Operating Margin","营业收入":"Revenue","营收增速预测(3Y)":"Revenue Growth Est. (3Y)","营运资金":"Working Capital","贝塔系数 (5Y)":"Beta (5Y)","负债/EBITDA":"Debt / EBITDA","负债/自由现金流":"Debt / FCF","负债权益比":"Debt / Equity","财报日期":"Earnings Date","资本使用回报率 (ROCE)":"ROCE","资本开支":"CapEx","连续增息年数":"Consecutive Dividend Growth Years","速动比率":"Quick Ratio","除息日":"Ex-Dividend Date","预测市盈率":"Forward P/E","流通市值":"Float Market Cap","该标的无对应基本面页":"No fundamentals page for this symbol","页面无可用字段":"No usable fields on page"," · AH 对应 ":" · A/H counterpart ","腾讯公开行情接口（云端降级）":"Tencent Public Quote API (cloud fallback)","行情源无可用基本面字段":"No usable fundamentals fields from quote source","降级失败 ":"Fallback failed ","QuoteTerminal CLI · 网页版":"QuoteTerminal CLI · Web","切换 K 线技术指标副图":"Toggle candle indicator pane","  时间 ":"  Time ","  现价 ":"  Price "," 最近 ":" Last ","总市值":"Total Market Cap","换手率":"Turnover Rate","最新价":"Last Price","正在加载 ":"Loading ","涨跌幅":"Change %","（前复权）":"(forward-adjusted)","（行情快照口径）":"(quote snapshot basis)"};
  var KEY = 'qt.web.lang';
  var LONG_KEYS = Object.keys(EN).filter(function (k) { return k.length >= 5; })
    .sort(function (a, b) { return b.length - a.length; });

  function detect() {
    try {
      var saved = localStorage.getItem(KEY);
      if (saved === 'en' || saved === 'zh') return saved;
    } catch (e) {}
    return /^zh/i.test(navigator.language || '') ? 'zh' : 'en';
  }
  var lang = detect();

  function translate(s) {
    if (!s || lang === 'zh') return s;
    if (EN[s] !== undefined) return EN[s];
    var out = s;
    for (var i = 0; i < LONG_KEYS.length; i++) {
      var k = LONG_KEYS[i];
      if (out.indexOf(k) >= 0) out = out.split(k).join(EN[k]);
    }
    return out;
  }

  var ATTRS = ['title', 'placeholder', 'aria-label', 'alt'];
  function walk(root) {
    var tw = document.createTreeWalker(root, NodeFilter.SHOW_TEXT | NodeFilter.SHOW_ELEMENT, null);
    var node;
    while ((node = tw.nextNode())) {
      if (node.nodeType === 3) {
        if (!node.nodeValue || !/[\u4e00-\u9fff]/.test(node.nodeValue)) continue;
        var nv = translate(node.nodeValue.trim());
        if (nv !== node.nodeValue.trim()) node.nodeValue = nv;
      } else if (node.nodeType === 1) {
        for (var i = 0; i < ATTRS.length; i++) {
          var a = ATTRS[i], v = node.getAttribute(a);
          if (v && /[\u4e00-\u9fff]/.test(v)) {
            var tv = translate(v.trim());
            if (tv !== v.trim()) node.setAttribute(a, tv);
          }
        }
      }
    }
  }

  function apply() {
    document.documentElement.lang = lang === 'zh' ? 'zh-CN' : 'en';
    if (document.title) document.title = translate(document.title);
    walk(document.body || document.documentElement);
    var btn = document.getElementById('langBtn');
    if (btn) {
      btn.textContent = lang === 'zh' ? 'EN' : '中';
      btn.title = lang === 'zh' ? 'Switch to English' : '切换到中文';
      btn.setAttribute('aria-label', btn.title);
    }
  }

  function toggle() {
    lang = lang === 'zh' ? 'en' : 'zh';
    try { localStorage.setItem(KEY, lang); } catch (e) {}
    // 重载可保证 canvas 文本、动态窗口与局部状态全部按新语言重建
    location.reload();
  }

  var observerTimer = null;
  function observeDynamic() {
    if (!document.body || !window.MutationObserver) return;
    var mo = new MutationObserver(function () {
      if (observerTimer) return;
      observerTimer = setTimeout(function () {
        observerTimer = null;
        apply();
      }, 60);
    });
    mo.observe(document.body, {
      childList: true, subtree: true, characterData: true,
      attributes: true, attributeFilter: ATTRS
    });
  }

  function boot() {
    var btn = document.getElementById('langBtn');
    if (btn) btn.addEventListener('click', toggle);
    apply();
    observeDynamic();
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', boot);
  } else boot();

  window.QTI18n = {
    lang: function () { return lang; },
    t: translate,
    apply: apply,
    toggle: toggle
  };
  window.QTT = translate;
})();
