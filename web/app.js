(function () {
  'use strict';

  var seed = window.QT_SEED || {};
  var LS_WATCH = 'qt.web.watchlist';
  var LS_THEME = 'qt.web.theme';
  var LS_LIVE = 'qt.web.live';
  var LS_IND = 'qt.web.ind';

  function loadJSON(key, fallback) {
    try { var v = localStorage.getItem(key); return v ? JSON.parse(v) : fallback; }
    catch (e) { return fallback; }
  }
  function saveJSON(key, v) { try { localStorage.setItem(key, JSON.stringify(v)); } catch (e) {} }

  var state = {
    watchlist: loadJSON(LS_WATCH, seed.watchlist || []),
    quotes: Object.assign({}, seed.quotes || {}),
    klines: Object.assign({}, seed.klines || {}),
    minutes: Object.assign({}, seed.minutes || {}),
    news: Object.assign({}, seed.news || {}),
    code: null,
    period: 'day',
    offset: 0,
    count: 60,
    hover: null,
    drag: null,
    live: loadJSON(LS_LIVE, true) !== false,
    indicator: loadJSON(LS_IND, 'none') || 'none',
    fetched: {}
  };
  if (!state.watchlist.length) state.watchlist = (seed.watchlist || []).slice();
  state.code = state.watchlist[0] ? state.watchlist[0].code : null;

  var $ = function (id) { return document.getElementById(id); };
  var chart = $('chart');
  var ctx = chart.getContext('2d');

  function css(name) { return getComputedStyle(document.body).getPropertyValue(name).trim(); }
  function colors() {
    return { text: css('--text'), muted: css('--muted'), grid: css('--grid'),
      up: css('--up'), down: css('--down'), accent: css('--accent'), bg: css('--panel') };
  }
  function cls(v) { return v > 0 ? 'up' : (v < 0 ? 'down' : 'flat'); }
  function num(v, d) { var n = Number(v); return isFinite(n) ? n : (d || 0); }
  function fmt(v, d) { return Number(v).toFixed(d === undefined ? 2 : d); }
  function compact(v) {
    var a = Math.abs(v);
    if (window.QTI18n && window.QTI18n.lang() === 'en') {
      if (a >= 1e12) return (v / 1e12).toFixed(2) + 'T';
      if (a >= 1e9) return (v / 1e9).toFixed(2) + 'B';
      if (a >= 1e6) return (v / 1e6).toFixed(2) + 'M';
      if (a >= 1e3) return (v / 1e3).toFixed(2) + 'K';
      return String(Math.round(v));
    }
    if (a >= 1e8) return (v / 1e8).toFixed(2) + '亿';
    if (a >= 1e4) return (v / 1e4).toFixed(2) + '万';
    return String(Math.round(v));
  }
  function marketOf(code) {
    if (/^(sh|sz|bj)/.test(code)) return QTT('A 股');
    if (/^hk/.test(code)) return QTT('港股');
    if (/^us/.test(code)) return QTT('美股');
    return QTT('其他');
  }
  function groupOrder(m) { return m === QTT('A 股') ? 0 : m === QTT('港股') ? 1 : m === QTT('美股') ? 2 : 3; }

  /* ---------- 自选列表 ---------- */
  // 悬停代码暂存区：CLI 输入区 Tab 补全用（对齐本地 CliHoverCode 的语义）。
  var hoverCode = null;
  function setHoverCode(c) { hoverCode = c; }
  // 笔记小图标（与 K 线头部 .note-btn 同款 notebook 轮廓，高亮状态用 .watch-note 呈现）
  var WATCH_NOTE_SVG = '<svg viewBox="0 0 16 16" width="13" height="13" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M3.5 2.25h6.8l2.2 2.2v9.3h-9z"/><path d="M10.3 2.25v2.2h2.2"/><path d="M5.5 7h5M5.5 9.5h5M5.5 12h3.2"/></svg>';
  function noteMark(code) {
    return !!(window.QTWindows && window.QTWindows.notes && window.QTWindows.notes.has(code));
  }
  function renderWatchlist() {
    var box = $('watchlist');
    box.innerHTML = '';
    var groups = {};
    state.watchlist.forEach(function (w) {
      var m = marketOf(w.code);
      (groups[m] = groups[m] || []).push(w);
    });
    Object.keys(groups).sort(function (a, b) { return groupOrder(a) - groupOrder(b); }).forEach(function (m) {
      var head = document.createElement('div');
      head.className = 'watch-group';
      head.textContent = m;
      box.appendChild(head);
      groups[m].forEach(function (w) {
        var q = state.quotes[w.code] || {};
        var noted = noteMark(w.code);
        var row = document.createElement('div');
        row.className = 'watch-row' + (w.code === state.code ? ' on' : '');
        row.title = w.code + QTT(' · 右键操作');
        var left = document.createElement('div');
        var nameRow = document.createElement('div');
        nameRow.className = 'watch-name-row';
        var nm = document.createElement('div');
        nm.className = 'watch-name';
        nm.textContent = q.name || w.name || w.code;
        nameRow.appendChild(nm);
        if (noted) {
          var nmark = document.createElement('span');
          nmark.className = 'watch-note';
          nmark.title = QTT('已有笔记');
          nmark.setAttribute('aria-label', QTT('已有笔记'));
          nmark.innerHTML = WATCH_NOTE_SVG;
          nameRow.appendChild(nmark);
        }
        var cd = document.createElement('div');
        cd.className = 'watch-code';
        cd.textContent = w.code;
        left.appendChild(nameRow); left.appendChild(cd);
        var right = document.createElement('div');
        var pr = document.createElement('div');
        pr.className = 'watch-price ' + cls(q.change);
        pr.textContent = q.price ? fmt(q.price) : '—';
        var pc = document.createElement('div');
        pc.className = 'watch-pct ' + cls(q.change);
        pc.textContent = q.change_percent ? (q.change_percent > 0 ? '+' : '') + fmt(q.change_percent) + '%' : '—';
        right.appendChild(pr); right.appendChild(pc);
        row.appendChild(left); row.appendChild(right);
        // 悬浮/键盘焦点放大覆盖层（对齐本地 watchRow：底层维持紧凑，覆盖层放大标题 + 强调条）
        var hov = document.createElement('div');
        hov.className = 'watch-hover';
        hov.setAttribute('aria-hidden', 'true');
        var hm = document.createElement('span');
        hm.className = 'wh-main';
        var hn = document.createElement('span');
        hn.className = 'wh-name';
        hn.textContent = q.name || w.name || w.code;
        hm.appendChild(hn);
        if (noted) {
          var hmark = document.createElement('span');
          hmark.className = 'watch-note';
          hmark.innerHTML = WATCH_NOTE_SVG;
          hm.appendChild(hmark);
        }
        var hc = document.createElement('span');
        hc.className = 'wh-code';
        hc.textContent = w.code.toUpperCase();
        hov.appendChild(hm); hov.appendChild(hc);
        row.appendChild(hov);
        row.setAttribute('data-code', w.code);
        row.addEventListener('mouseenter', function () { setHoverCode(w.code); });
        row.addEventListener('click', function () {
          if (suppressRowClick) { suppressRowClick = false; return; }
          select(w.code);
        });
        row.addEventListener('contextmenu', function (e) {
          e.preventDefault();
          showCtxMenu(e.clientX, e.clientY, w.code, q.name || w.name || w.code);
        });
        if (window.QTDevice && window.QTDevice.isTouch) attachRowTouch(row, w.code, q.name || w.name || w.code);
        box.appendChild(row);
      });
    });
    $('sideFoot').textContent = state.live ? QTT('打开页面自动刷新 · 右键管理自选') : QTT('自动刷新已关闭 · 点顶部「刷新」手动更新');
  }

  /* ---------- 自选右键菜单 / 删除确认 ---------- */
  var ctxTarget = null; // { code, name } 当前右键目标
  var suppressRowClick = false; // 长按呼出菜单后吞掉紧随的 click，避免误切个股
  // 触摸长按 ≈ 桌面右键，仅在触摸设备绑定
  function attachRowTouch(row, code, name) {
    var timer = null, startX = 0, startY = 0;
    function cancel() { if (timer) { clearTimeout(timer); timer = null; } }
    row.addEventListener('touchstart', function (e) {
      if (e.touches.length !== 1) { cancel(); return; }
      var t = e.touches[0]; startX = t.clientX; startY = t.clientY;
      timer = setTimeout(function () {
        timer = null;
        suppressRowClick = true;
        showCtxMenu(startX, startY, code, name);
        if (navigator.vibrate) { try { navigator.vibrate(12); } catch (err) {} }
        // 兜底：某些浏览器长按后不派发 click，超时后复位避免吞掉下一次轻点
        setTimeout(function () { suppressRowClick = false; }, 700);
      }, 500);
    }, { passive: true });
    row.addEventListener('touchmove', function (e) {
      if (!timer || !e.touches.length) return;
      var t = e.touches[0];
      if (Math.abs(t.clientX - startX) > 10 || Math.abs(t.clientY - startY) > 10) cancel();
    }, { passive: true });
    row.addEventListener('touchend', cancel, { passive: true });
    row.addEventListener('touchcancel', cancel, { passive: true });
  }
  function hideCtxMenu() { $('ctxMenu').classList.add('hidden'); }
  function showCtxMenu(x, y, code, name) {
    ctxTarget = { code: code, name: name };
    $('ctxHead').textContent = name + ' · ' + code;
    var menu = $('ctxMenu');
    // stockanalysis 对指数/大宗/外汇无对应页，禁用该项避免打开 404
    var saBtn = menu.querySelector('[data-act="stockanalysis"]');
    if (saBtn) {
      var hasSa = !!(window.QTLinks && window.QTLinks.stockanalysis(code));
      saBtn.classList.toggle('disabled', !hasSa);
      saBtn.disabled = !hasSa;
    }
    menu.classList.remove('hidden');
    // 定位在鼠标处，靠右/靠下时翻转，避免超出视口
    var w = menu.offsetWidth, h = menu.offsetHeight;
    var left = x, top = y;
    if (left + w > window.innerWidth - 6) left = window.innerWidth - w - 6;
    if (top + h > window.innerHeight - 6) top = window.innerHeight - h - 6;
    menu.style.left = Math.max(6, left) + 'px';
    menu.style.top = Math.max(6, top) + 'px';
  }
  function closeDelConfirm() { $('delConfirm').classList.add('hidden'); }
  function openDelConfirm() {
    if (!ctxTarget) return;
    hideCtxMenu();
    $('delMsg').innerHTML = QTT('确定要从自选中删除 <b></b> 吗？此操作只影响你当前浏览器里的自选列表。');
    $('delMsg').querySelector('b').textContent = ctxTarget.name + '（' + ctxTarget.code + '）';
    $('delConfirm').classList.remove('hidden');
    $('delCancel').focus();
  }
  function confirmDelete() {
    if (!ctxTarget) { closeDelConfirm(); return; }
    var code = ctxTarget.code;
    state.watchlist = state.watchlist.filter(function (x) { return x.code !== code; });
    saveJSON(LS_WATCH, state.watchlist);
    if (state.code === code) state.code = state.watchlist.length ? state.watchlist[0].code : null;
    ctxTarget = null;
    closeDelConfirm();
    renderAll();
  }
  $('ctxMenu').addEventListener('click', function (e) {
    var btn = e.target.closest ? e.target.closest('.ctx-item') : null;
    if (!btn) return;
    var act = btn.getAttribute('data-act');
    var t = ctxTarget;
    if (act === 'view') { var c = t && t.code; hideCtxMenu(); ctxTarget = null; if (c) select(c); }
    else if (act === 'fund') {
      if (!t) return;
      var fc = t.code;
      hideCtxMenu(); ctxTarget = null;
      if (fc && fc !== state.code) select(fc);
      if (window.QTWindows && window.QTWindows.openFund) window.QTWindows.openFund();
      else $('fundBtn').click();
    }
    else if (act === 'notes') {
      if (!t) return;
      var nc = t.code, nn = t.name;
      hideCtxMenu(); ctxTarget = null;
      if (window.QTWindows && window.QTWindows.openNotes) window.QTWindows.openNotes(nc, nn);
    }
    else if (act === 'delete') openDelConfirm();
    else if (act === 'msn') {
      if (!t) return;
      hideCtxMenu();
      var url = window.QTLinks ? window.QTLinks.msn(t.code) : null;
      if (window.QTWindows && window.QTWindows.openExternal) window.QTWindows.openExternal(t.name + QTT(' · MSN 财经'), QTT('MSN 财经 · ') + t.code, url, QTT('可在下方按钮打开 MSN 财经的个股行情页（新标签页）。'));
      else window.open(url, '_blank', 'noopener');
      ctxTarget = null;
    } else if (act === 'stockanalysis') {
      if (!t) return;
      hideCtxMenu();
      var url2 = window.QTLinks ? window.QTLinks.stockanalysis(t.code) : null;
      if (!url2) { ctxTarget = null; return; }
      if (window.QTWindows && window.QTWindows.openExternal) window.QTWindows.openExternal(t.name + ' · stockanalysis', 'stockanalysis.com · ' + t.code, url2, QTT('可在下方按钮打开 stockanalysis 的基本面页（新标签页）。'));
      else window.open(url2, '_blank', 'noopener');
      ctxTarget = null;
    }
  });
  $('delCancel').addEventListener('click', function () { ctxTarget = null; closeDelConfirm(); });
  $('delOk').addEventListener('click', confirmDelete);
  $('delConfirm').addEventListener('click', function (e) { if (e.target === $('delConfirm')) { ctxTarget = null; closeDelConfirm(); } });
  document.addEventListener('click', function (e) {
    if ($('ctxMenu').classList.contains('hidden')) return;
    if (e.target.closest && e.target.closest('#ctxMenu')) return;
    hideCtxMenu();
  });
  // Esc 优先关闭菜单/确认框，再交给浮窗层处理
  document.addEventListener('keydown', function (e) {
    if (e.key !== 'Escape') return;
    if (!$('delConfirm').classList.contains('hidden')) {
      e.stopImmediatePropagation(); ctxTarget = null; closeDelConfirm();
    } else if (!$('ctxMenu').classList.contains('hidden')) {
      e.stopImmediatePropagation(); hideCtxMenu();
    }
  }, true);

  /* ---------- 行情头 ---------- */
  function renderHead() {
    var q = state.quotes[state.code] || {};
    var name = q.name || (state.watchlist.filter(function (w) { return w.code === state.code; })[0] || {}).name || state.code;
    var box = $('quoteHead');
    box.innerHTML = '';
    var title = document.createElement('div');
    title.className = 'quote-title';
    // K 线头部左上角、股票名称左上方的笔记本图标（与右键菜单「笔记」同源入口）
    var noteOn = !!(window.QTWindows && window.QTWindows.notes && window.QTWindows.notes.has(state.code));
    var noteBtn = document.createElement('button');
    noteBtn.type = 'button';
    noteBtn.className = 'note-btn' + (noteOn ? ' has-note' : '');
    noteBtn.title = (noteOn ? QTT('查看/编辑 ') : QTT('添加 ')) + state.code + QTT(' 笔记（关闭窗口自动保存）');
    noteBtn.setAttribute('aria-label', noteBtn.title);
    noteBtn.innerHTML = '<svg viewBox="0 0 16 16" width="14" height="14" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M3.5 2.25h6.8l2.2 2.2v9.3h-9z"/><path d="M10.3 2.25v2.2h2.2"/><path d="M5.5 7h5M5.5 9.5h5M5.5 12h3.2"/></svg>';
    noteBtn.addEventListener('click', function () {
      if (window.QTWindows && window.QTWindows.openNotes) window.QTWindows.openNotes(state.code, name);
    });
    title.appendChild(noteBtn);
    var meta = [
      [QTT('名称'), name, 'quote-name'],
      [QTT('代码'), state.code || '', 'quote-code'],
      [QTT('现价'), q.price ? fmt(q.price) : '—', 'quote-price ' + cls(q.change)],
      [QTT('涨跌'), (q.change > 0 ? '+' : '') + fmt(q.change) + ' / ' + (q.change_percent > 0 ? '+' : '') + fmt(q.change_percent) + '%', 'quote-chg ' + cls(q.change)]
    ];
    meta.forEach(function (m) {
      var s = document.createElement('span');
      s.className = m[2];
      s.textContent = m[1];
      title.appendChild(s);
    });
    box.appendChild(title);
    var line = document.createElement('div');
    line.className = 'quote-meta';
    [[QTT('今开'), q.open], [QTT('最高'), q.high], [QTT('最低'), q.low], [QTT('昨收'), q.prev_close],
     [QTT('成交量'), q.volume ? compact(q.volume) : null], [QTT('成交额'), q.amount ? compact(q.amount) : null],
     [QTT('市盈率'), q.pe_ratio], [QTT('市净率'), q.pb_ratio]].forEach(function (m) {
      var s = document.createElement('span');
      s.textContent = m[0] + ' ' + (m[1] || m[1] === 0 ? (typeof m[1] === 'number' ? fmt(m[1]) : m[1]) : '—');
      line.appendChild(s);
    });
    var t = document.createElement('span');
    t.className = 'quote-time';
    t.textContent = QTT('行情时间 ') + (q.time || seed.captured_at || '—');
    line.appendChild(t);
    box.appendChild(line);
  }

  /* ---------- 新闻 ---------- */
  // 热力图点击的个股常不在自选池、seed 里没有预置新闻，导致新闻区空白。
  // 这类标的按需拉取实时个股新闻：同源代理优先，失败回退浏览器直连（接口 CORS 放行）。
  var newsLoading = {};
  function fetchNews(code, force) {
    if (!code) return;
    if (state.news[code] && state.news[code].length && !force) return;
    if (newsLoading[code]) return;
    newsLoading[code] = true;
    if (state.code === code) renderNews(); // 立即显示"正在加载…"，避免先闪现"暂无"
    function apply(items) {
      newsLoading[code] = false;
      if (items && items.length) state.news[code] = items;
      if (state.code === code) renderNews();
    }
    function fail() { newsLoading[code] = false; }
    QT_API.news(code, function (err, items) {
      if (err) return fail();
      apply(items);
    });
  }
  function renderNews() {
    var list = state.news[state.code] || [];
    $('newsCount').textContent = '(' + list.length + ')';
    var box = $('newsList');
    box.innerHTML = '';
    list.forEach(function (n) {
      var a = document.createElement('a');
      a.className = 'news-item';
      a.href = n.url;
      a.rel = 'noopener noreferrer';
      a.addEventListener('click', function (ev) {
        ev.preventDefault();
        if (window.QTWindows && window.QTWindows.openNews) window.QTWindows.openNews(n);
        else window.open(n.url, '_blank', 'noopener,noreferrer');
      });
      var t = document.createElement('span');
      t.className = 'news-time';
      t.textContent = (n.time || '').slice(5, 16);
      var s = document.createElement('span');
      s.className = 'news-title';
      s.textContent = n.title;
      s.title = n.title + ' · ' + (n.src || '');
      a.appendChild(t); a.appendChild(s);
      // 悬浮放大覆盖层：只放大标题，不显示时间/来源（对齐本地 newsCell）
      var hov = document.createElement('span');
      hov.className = 'news-hover';
      hov.setAttribute('aria-hidden', 'true');
      hov.textContent = n.title;
      a.appendChild(hov);
      box.appendChild(a);
    });
    if (!list.length) {
      var e = document.createElement('div');
      e.className = 'news-empty';
      e.textContent = newsLoading[state.code] ? QTT('正在加载该股新闻…') : QTT('暂无相关新闻');
      box.appendChild(e);
    }
  }

  /* ---------- 周期聚合 ---------- */
  function periodKey(date, p) {
    var y = Number(date.slice(0, 4)), m = Number(date.slice(5, 7)), d = Number(date.slice(8, 10));
    if (p === 'day') return date;
    if (p === 'month') return date.slice(0, 7);
    if (p === 'quarter') return y + '-Q' + (Math.floor((m - 1) / 3) + 1);
    if (p === 'year') return String(y);
    var dt = new Date(Date.UTC(y, m - 1, d));
    var wd = dt.getUTCDay() || 7;
    dt.setUTCDate(dt.getUTCDate() - wd + 4);
    var iy = dt.getUTCFullYear();
    var jan4 = new Date(Date.UTC(iy, 0, 4));
    var wk = Math.round(((dt - jan4) / 86400000 + jan4.getUTCDay() - 2) / 7) + 1;
    return iy + '-W' + (wk < 10 ? '0' + wk : wk);
  }
  function aggregate(bars, p) {
    if (p === 'day') return bars.slice();
    var out = [], cur = null;
    bars.forEach(function (b) {
      var k = periodKey(b.date, p);
      if (!cur || cur.key !== k) {
        cur = { key: k, date: b.date, open: b.open, high: b.high, low: b.low, close: b.close, volume: b.volume };
        out.push(cur);
      } else {
        cur.high = Math.max(cur.high, b.high);
        cur.low = Math.min(cur.low, b.low);
        cur.close = b.close;
        cur.volume += b.volume;
      }
    });
    return out;
  }
  function ma(bars, n) {
    var out = [];
    for (var i = 0; i < bars.length; i++) {
      if (i < n - 1) { out.push(null); continue; }
      var s = 0;
      for (var j = i - n + 1; j <= i; j++) s += bars[j].close;
      out.push(s / n);
    }
    return out;
  }
  /* ---------- 逐 bar 指标序列（供 K 线副图绘制，与 CLI ta 同口径） ---------- */
  function emaSeries(vals, n) {
    var out = [], k = 2 / (n + 1);
    for (var i = 0; i < vals.length; i++) out.push(i ? vals[i] * k + out[i - 1] * (1 - k) : vals[i]);
    return out;
  }
  // Wilder RSI(14)：首根有效值出现在第 p+1 根，前 p 根为 null
  function rsiSeries(bars, p) {
    p = p || 14;
    var out = [], ag = 0, al = 0;
    for (var i = 0; i < bars.length; i++) {
      if (!i) { out.push(null); continue; }
      var ch = bars[i].close - bars[i - 1].close;
      var g = ch > 0 ? ch : 0, l = ch < 0 ? -ch : 0;
      if (i <= p) { ag += g / p; al += l / p; out.push(null); }
      else {
        ag = (ag * (p - 1) + g) / p;
        al = (al * (p - 1) + l) / p;
        out.push(al === 0 ? 100 : 100 - 100 / (1 + ag / al));
      }
    }
    return out;
  }
  function macdSeries(bars) {
    var closes = bars.map(function (b) { return b.close; });
    var e12 = emaSeries(closes, 12), e26 = emaSeries(closes, 26);
    var dif = closes.map(function (_, i) { return e12[i] - e26[i]; });
    var dea = emaSeries(dif, 9);
    var hist = dif.map(function (v, i) { return 2 * (v - dea[i]); });
    return { dif: dif, dea: dea, hist: hist };
  }

  /* ---------- Canvas ---------- */
  function barsForDraw() {
    var raw = state.klines[state.code] || [];
    var arr = aggregate(raw, state.period);
    state.count = Math.min(state.count, Math.max(10, arr.length));
    state.offset = Math.max(0, Math.min(state.offset, arr.length - state.count));
    var start = Math.max(0, arr.length - state.count - state.offset);
    return arr.slice(start, start + state.count);
  }
  // rAF 合帧：高频鼠标/滚轮事件只排一帧；且仅在像素尺寸真的变化时重设 canvas.width/height，
  // 避免每帧赋相同值导致画布被浏览器清空、上下文状态重置（借鉴 OpenTick 的 resize/draw 分离）。
  var drawScheduled = false;
  function drawNow() {
    drawScheduled = false;
    var rect = chart.getBoundingClientRect();
    if (!rect.width || !rect.height) return;
    var dpr = window.devicePixelRatio || 1;
    var pw = Math.round(rect.width * dpr), ph = Math.round(rect.height * dpr);
    if (chart.width !== pw || chart.height !== ph) { chart.width = pw; chart.height = ph; }
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    var W = rect.width, H = rect.height;
    var c = colors();
    ctx.clearRect(0, 0, W, H);
    ctx.fillStyle = c.bg;
    ctx.fillRect(0, 0, W, H);
    if (!state.code) return;
    if (state.period === 'minute') drawMinute(W, H, c);
    else drawKline(W, H, c);
  }
  function draw() {
    if (drawScheduled) return;
    drawScheduled = true;
    if (window.requestAnimationFrame) requestAnimationFrame(drawNow);
    else drawNow();
  }
  function axis(ctxRef, x0, y0, w, h, min, max, c, labels) {
    ctxRef.strokeStyle = c.grid;
    ctxRef.lineWidth = 0.5;
    ctxRef.fillStyle = c.muted;
    ctxRef.font = '10px -apple-system, "PingFang SC", sans-serif';
    ctxRef.textBaseline = 'middle';
    for (var i = 0; i <= 4; i++) {
      var y = Math.round(y0 + h * i / 4) + 0.5;
      ctxRef.beginPath(); ctxRef.moveTo(x0, y); ctxRef.lineTo(x0 + w, y); ctxRef.stroke();
      var val = max - (max - min) * i / 4;
      ctxRef.fillText(fmt(val, val > 100 ? 1 : 2), x0 + w + 6, y);
    }
    if (labels && labels.length) {
      ctxRef.textAlign = 'center';
      ctxRef.textBaseline = 'top';
      var step = Math.max(1, Math.floor(labels.length / 5));
      for (var j = 0; j < labels.length; j += step) {
        ctxRef.fillText(labels[j], x0 + w * (j + 0.5) / labels.length, y0 + h + 5);
      }
      ctxRef.textAlign = 'left';
    }
  }
  function drawKline(W, H, c) {
    var bars = barsForDraw();
    if (!bars.length) return;
    var padL = 8, padR = 62, padT = 10, padB = 24;
    var full = state.klines[state.code] || [];
    var start = Math.max(0, full.length - state.count - state.offset);
    // 指标副图：仅在 K 线模式且画布足够高时启用；分时模式保持原布局。
    var showInd = state.indicator !== 'none' && H >= 240;
    var indH = showInd ? Math.max(58, Math.min(106, (H - padT - padB) * 0.22)) : 0;
    var volH = Math.max(34, (H - padT - padB) * (showInd ? 0.14 : 0.18));
    var mainH = H - padT - padB - volH - indH - (showInd ? 16 : 8);
    var volTop = padT + mainH + 8;
    var indTop = volTop + volH + 8;
    var plotW = W - padL - padR;
    var hi = -Infinity, lo = Infinity, maxVol = 0;
    bars.forEach(function (b) { hi = Math.max(hi, b.high); lo = Math.min(lo, b.low); maxVol = Math.max(maxVol, b.volume); });
    var pad = (hi - lo) * 0.06 || hi * 0.01 || 1;
    hi += pad; lo -= pad;
    var yOf = function (v) { return padT + mainH - (v - lo) / (hi - lo) * mainH; };
    var bw = plotW / bars.length;
    var cw = Math.max(1, Math.min(14, bw * 0.66));
    axis(ctx, padL, padT, plotW, mainH, lo, hi, c, showInd ? null : bars.filter(function (b, i) {
      return i % Math.ceil(bars.length / 6) === 0;
    }).map(function (b) { return b.date.slice(5); }));
    var lines = [[5, '#5b9bd5'], [10, '#d69b3e'], [20, '#c96fa8'], [60, '#5aa88a']];
    lines.forEach(function (cfg) {
      var m = ma(full, cfg[0]);
      ctx.strokeStyle = cfg[1];
      ctx.lineWidth = 1;
      ctx.beginPath();
      var began = false;
      for (var i = 0; i < bars.length; i++) {
        var v = m[start + i];
        if (v == null || v < lo || v > hi) { began = false; continue; }
        var x = padL + bw * (i + 0.5), y = yOf(v);
        if (!began) { ctx.moveTo(x, y); began = true; } else { ctx.lineTo(x, y); }
      }
      ctx.stroke();
    });
    bars.forEach(function (b, i) {
      var x = padL + bw * (i + 0.5);
      var up = b.close >= b.open;
      ctx.strokeStyle = up ? c.up : c.down;
      ctx.fillStyle = up ? c.up : c.down;
      ctx.lineWidth = 1;
      var yo = yOf(b.open), yc = yOf(b.close), yh = yOf(b.high), yl = yOf(b.low);
      ctx.beginPath(); ctx.moveTo(Math.round(x) + 0.5, yh); ctx.lineTo(Math.round(x) + 0.5, yl); ctx.stroke();
      var top = Math.min(yo, yc), h = Math.max(1.2, Math.abs(yo - yc));
      ctx.fillRect(x - cw / 2, top, cw, h);
      var vy = volTop + volH - (b.volume / maxVol) * volH;
      ctx.globalAlpha = 0.65;
      ctx.fillRect(x - cw / 2, vy, cw, volTop + volH - vy);
      ctx.globalAlpha = 1;
    });
    // 日期刻度：有副图时放副图底部，避免夹在成交量与副图之间
    if (showInd) {
      ctx.fillStyle = c.muted; ctx.font = '10px -apple-system, "PingFang SC", sans-serif';
      ctx.textBaseline = 'top'; ctx.textAlign = 'center';
      var step = Math.max(1, Math.ceil(bars.length / 6));
      for (var d = 0; d < bars.length; d += step) {
        ctx.fillText(bars[d].date.slice(5), padL + bw * (d + 0.5), indTop + indH + 3);
      }
      ctx.textAlign = 'left';
      drawIndPane(state.indicator, full, start, bars.length, padL, indTop, plotW, indH, bw, cw, c);
    }
    if (state.hover != null && state.hover >= 0 && state.hover < bars.length) {
      var i = state.hover, x = padL + bw * (i + 0.5);
      ctx.strokeStyle = c.muted; ctx.setLineDash([3, 3]); ctx.lineWidth = 0.5;
      ctx.beginPath(); ctx.moveTo(x, padT); ctx.lineTo(x, showInd ? indTop + indH : volTop + volH); ctx.stroke();
      ctx.setLineDash([]);
      var b = bars[i];
      ctx.fillStyle = c.accent;
      ctx.font = '10px -apple-system, "PingFang SC", sans-serif';
      ctx.fillText(b.date + QTT('  开 ') + fmt(b.open) + QTT(' 高 ') + fmt(b.high) + QTT(' 低 ') + fmt(b.low) + QTT(' 收 ') + fmt(b.close), padL + 6, H - 8);
    }
  }
  // 指标副图：RSI(14) / MACD(12,26,9)，按全量历史计算后切片，缩放平移时数值连续
  function drawIndPane(kind, full, start, len, padL, top, plotW, h, bw, cw, c) {
    ctx.strokeStyle = c.grid; ctx.lineWidth = 0.5;
    ctx.beginPath(); ctx.moveTo(padL, Math.round(top + h) + 0.5); ctx.lineTo(padL + plotW, Math.round(top + h) + 0.5); ctx.stroke();
    ctx.font = '10px -apple-system, "PingFang SC", sans-serif';
    var hiIdx = (state.hover != null && state.hover >= 0 && state.hover < len) ? state.hover : len - 1;
    if (kind === 'rsi') {
      var rsi = rsiSeries(full, 14).slice(start, start + len);
      var yR = function (v) { return top + h - (v / 100) * h; };
      [0, 30, 70, 100].forEach(function (v) {
        var y = Math.round(yR(v)) + 0.5;
        ctx.strokeStyle = c.grid;
        ctx.setLineDash(v === 30 || v === 70 ? [3, 3] : []);
        ctx.lineWidth = 0.5;
        ctx.beginPath(); ctx.moveTo(padL, y); ctx.lineTo(padL + plotW, y); ctx.stroke();
        ctx.setLineDash([]);
        ctx.fillStyle = c.muted; ctx.textBaseline = 'middle';
        ctx.fillText(String(v), padL + plotW + 6, y);
      });
      ctx.strokeStyle = c.accent; ctx.lineWidth = 1.2;
      ctx.beginPath();
      var began = false;
      for (var i = 0; i < rsi.length; i++) {
        if (rsi[i] == null) { began = false; continue; }
        var rx = padL + bw * (i + 0.5), ry = yR(Math.max(0, Math.min(100, rsi[i])));
        if (!began) { ctx.moveTo(rx, ry); began = true; } else { ctx.lineTo(rx, ry); }
      }
      ctx.stroke();
      ctx.fillStyle = c.accent; ctx.textBaseline = 'top';
      ctx.fillText('RSI(14) ' + (rsi[hiIdx] == null ? '—' : fmt(rsi[hiIdx], 1)), padL + 6, top + 3);
    } else if (kind === 'macd') {
      var md = macdSeries(full);
      var dif = md.dif.slice(start, start + len), dea = md.dea.slice(start, start + len), hist = md.hist.slice(start, start + len);
      var mx = 0;
      dif.concat(dea, hist).forEach(function (v) { if (v != null) mx = Math.max(mx, Math.abs(v)); });
      mx = mx || 1;
      var yM = function (v) { return top + h / 2 - (v / mx) * (h / 2 - 4); };
      var y0 = Math.round(yM(0)) + 0.5;
      ctx.strokeStyle = c.grid; ctx.setLineDash([3, 3]); ctx.lineWidth = 0.5;
      ctx.beginPath(); ctx.moveTo(padL, y0); ctx.lineTo(padL + plotW, y0); ctx.stroke(); ctx.setLineDash([]);
      ctx.fillStyle = c.muted; ctx.textBaseline = 'middle';
      ctx.fillText('0', padL + plotW + 6, y0);
      for (var k = 0; k < hist.length; k++) {
        var hx = padL + bw * (k + 0.5), hy = yM(hist[k]);
        ctx.fillStyle = hist[k] >= 0 ? c.up : c.down;
        ctx.globalAlpha = 0.7;
        ctx.fillRect(hx - cw / 2, Math.min(hy, y0), cw, Math.max(1, Math.abs(hy - y0)));
        ctx.globalAlpha = 1;
      }
      [[dif, c.accent], [dea, '#5b9bd5']].forEach(function (pair) {
        ctx.strokeStyle = pair[1]; ctx.lineWidth = 1;
        ctx.beginPath();
        for (var j = 0; j < pair[0].length; j++) {
          var px = padL + bw * (j + 0.5), py = yM(pair[0][j]);
          j ? ctx.lineTo(px, py) : ctx.moveTo(px, py);
        }
        ctx.stroke();
      });
      ctx.fillStyle = c.accent; ctx.textBaseline = 'top';
      ctx.fillText('MACD(12,26,9)  DIF ' + fmt(dif[hiIdx], 2) + '  DEA ' + fmt(dea[hiIdx], 2) + '  HIST ' + fmt(hist[hiIdx], 2), padL + 6, top + 3);
    }
  }
  function drawMinute(W, H, c) {
    var pts = state.minutes[state.code] || [];
    if (!pts.length) return;
    var q = state.quotes[state.code] || {};
    var base = num(q.prev_close, pts[0].p) || pts[0].p;
    var padL = 54, padR = 62, padT = 10, padB = 24;
    var volH = Math.max(38, (H - padT - padB) * 0.18);
    var mainH = H - padT - padB - volH - 8;
    var plotW = W - padL - padR;
    var dev = 0, maxVol = 0, sumCv = 0, sumCa = 0;
    pts.forEach(function (p) {
      dev = Math.max(dev, Math.abs(p.p - base));
      maxVol = Math.max(maxVol, p.cv || 0);
      sumCv += p.cv || 0; sumCa += p.ca || 0;
    });
    dev = Math.max(dev * 1.15, base * 0.004, 0.01);
    var hi = base + dev, lo = base - dev;
    var yOf = function (v) { return padT + mainH - (v - lo) / (hi - lo) * mainH; };
    ctx.strokeStyle = c.grid; ctx.lineWidth = 0.5;
    for (var i = 0; i <= 4; i++) {
      var y = Math.round(padT + mainH * i / 4) + 0.5;
      ctx.beginPath(); ctx.moveTo(padL, y); ctx.lineTo(padL + plotW, y); ctx.stroke();
      var val = hi - (hi - lo) * i / 4;
      ctx.fillStyle = c.muted; ctx.font = '10px -apple-system, "PingFang SC", sans-serif';
      ctx.textBaseline = 'middle';
      ctx.fillText(fmt(val), padL + plotW + 6, y);
      ctx.textAlign = 'right';
      ctx.fillText(fmt((val - base) / base * 100, 2) + '%', padL - 6, y);
      ctx.textAlign = 'left';
    }
    var xOf = function (i) { return padL + plotW * i / Math.max(1, pts.length - 1); };
    ctx.strokeStyle = c.muted; ctx.setLineDash([3, 3]);
    ctx.beginPath(); ctx.moveTo(padL, yOf(base)); ctx.lineTo(padL + plotW, yOf(base)); ctx.stroke();
    ctx.setLineDash([]);
    ctx.strokeStyle = c.accent; ctx.lineWidth = 1.4; ctx.beginPath();
    pts.forEach(function (p, i) { var x = xOf(i), y = yOf(p.p); i ? ctx.lineTo(x, y) : ctx.moveTo(x, y); });
    ctx.stroke();
    var runCv = 0, runCa = 0;
    ctx.strokeStyle = c.up; ctx.lineWidth = 1; ctx.beginPath();
    pts.forEach(function (p, i) {
      runCv += p.cv || 0; runCa += p.ca || 0;
      if (!runCv) return;
      var x = xOf(i), y = yOf(runCa / runCv);
      i ? ctx.lineTo(x, y) : ctx.moveTo(x, y);
    });
    ctx.stroke();
    pts.forEach(function (p, i) {
      var prev = i ? pts[i - 1].p : base;
      var vh = maxVol ? (p.cv || 0) / maxVol * volH : 0;
      ctx.fillStyle = p.p >= prev ? c.up : c.down;
      ctx.globalAlpha = 0.6;
      ctx.fillRect(xOf(i) - 1, padT + mainH + 8 + volH - vh, 2, vh);
      ctx.globalAlpha = 1;
    });
    ctx.fillStyle = c.muted; ctx.font = '10px -apple-system, "PingFang SC", sans-serif'; ctx.textBaseline = 'top';
    [0, Math.floor(pts.length / 2), pts.length - 1].forEach(function (i) {
      ctx.textAlign = i === 0 ? 'left' : i === pts.length - 1 ? 'right' : 'center';
      ctx.fillText(pts[i].t, xOf(i), padT + mainH + 8 + volH + 5);
    });
    ctx.textAlign = 'left';
    if (state.hover != null && state.hover >= 0 && state.hover < pts.length) {
      var p = pts[state.hover], x = xOf(state.hover);
      ctx.strokeStyle = c.muted; ctx.setLineDash([3, 3]); ctx.lineWidth = 0.5;
      ctx.beginPath(); ctx.moveTo(x, padT); ctx.lineTo(x, padT + mainH + 8 + volH); ctx.stroke(); ctx.setLineDash([]);
      ctx.fillStyle = c.accent; ctx.fillText(p.t + '  ' + fmt(p.p) + '  ' + fmt((p.p - base) / base * 100, 2) + '%', padL + 6, H - 14);
    }
  }

  /* ---------- 交互 ---------- */
  function select(code) {
    if (!code) return;
    state.code = code;
    state.offset = 0;
    state.hover = null;
    state.count = Math.min(60, Math.max(10, (state.klines[code] || []).length));
    renderAll();
    if (state.period === 'minute') fetchMinute(code); else fetchKline(code);
    fetchNews(code);
  }
  function renderAll() { renderWatchlist(); renderHead(); renderNews(); draw(); }
  function setPeriod(p) {
    state.period = p;
    state.offset = 0;
    state.hover = null;
    Array.prototype.forEach.call($('periods').children, function (b) { b.classList.toggle('on', b.dataset.p === p); });
    if (p === 'minute') fetchMinute(state.code); else fetchKline(state.code);
    renderChartTime();
    draw();
  }
  $('periods').addEventListener('click', function (e) {
    if (e.target && e.target.dataset && e.target.dataset.p) setPeriod(e.target.dataset.p);
  });
  // 指针移动逻辑抽成函数，鼠标与触摸共用，保证桌面端行为不变。
  function chartPointer(x) {
    var r = chart.getBoundingClientRect();
    if (state.drag != null) {
      var plotW = r.width - 70;
      var bars = state.period === 'minute' ? (state.minutes[state.code] || []) : barsForDraw();
      var shift = Math.round((state.drag - x) / Math.max(1, plotW / bars.length));
      if (shift) {
        var len = state.period === 'minute' ? 0 : (aggregate(state.klines[state.code] || [], state.period)).length;
        state.offset = Math.max(0, Math.min(state.offset + shift, Math.max(0, len - state.count)));
        state.drag = x;
        draw();
      }
      return;
    }
    var n = state.period === 'minute' ? (state.minutes[state.code] || []).length : barsForDraw().length;
    var pw = r.width - 70;
    state.hover = n ? Math.max(0, Math.min(n - 1, Math.floor((x - 8) / Math.max(1, pw / n)))) : null;
    draw();
  }
  chart.addEventListener('mousemove', function (e) {
    chartPointer(e.clientX - chart.getBoundingClientRect().left);
  });
  chart.addEventListener('mousedown', function (e) { if (state.period !== 'minute') state.drag = e.clientX - chart.getBoundingClientRect().left; });
  window.addEventListener('mouseup', function () { state.drag = null; });
  chart.addEventListener('mouseleave', function () { state.hover = null; state.drag = null; draw(); });
  chart.addEventListener('wheel', function (e) {
    if (state.period === 'minute') return;
    e.preventDefault();
    var len = aggregate(state.klines[state.code] || [], state.period).length;
    state.count = Math.max(10, Math.min(len, state.count + (e.deltaY > 0 ? 6 : -6)));
    state.offset = Math.max(0, Math.min(state.offset, len - state.count));
    draw();
  }, { passive: false });

  /* 键盘交互：鼠标悬浮 K 线区时生效，键位对齐本地 app。
     ↑/↓ 与 Z/X 缩放（本地 Z/X），←/→ 移光标并在边缘平移，0 复位视图。 */
  var chartHover = false;
  // Safari：鼠标已停在图表上时不会补发 mouseenter，且未聚焦的页面收不到方向键。
  // 因此在 mousemove / focus 时也激活，并在悬浮时把焦点交给 canvas。
  function focusChart() {
    if (document.activeElement === chart) return;
    try { chart.focus({ preventScroll: true }); } catch (err) { chart.focus(); }
  }
  chart.addEventListener('mouseenter', function () { chartHover = true; focusChart(); });
  chart.addEventListener('mousemove', function () { if (!chartHover) { chartHover = true; focusChart(); } });
  chart.addEventListener('focus', function () { chartHover = true; });
  chart.addEventListener('mouseleave', function () { chartHover = false; });
  function chartLen() {
    return state.period === 'minute' ? 0 : aggregate(state.klines[state.code] || [], state.period).length;
  }
  function chartZoom(factor) {
    var len = chartLen();
    if (!len) return;
    state.count = Math.max(10, Math.min(len, Math.round(state.count / factor)));
    state.offset = Math.max(0, Math.min(state.offset, len - state.count));
    draw();
  }
  function chartMove(delta) {
    var n = state.period === 'minute' ? (state.minutes[state.code] || []).length : barsForDraw().length;
    if (!n) return;
    var cur = state.hover == null ? Math.floor(n / 2) : state.hover;
    var next = Math.max(0, Math.min(n - 1, cur + delta));
    if (next === cur) {
      var len = chartLen();
      state.offset = Math.max(0, Math.min(state.offset + (delta < 0 ? 1 : -1), Math.max(0, len - state.count)));
    }
    state.hover = next;
    draw();
  }
  function chartReset() {
    var len = chartLen();
    state.count = len ? Math.min(60, len) : 60;
    state.offset = 0; state.hover = null; draw();
  }
  // 监听 window 捕获阶段：Safari 中焦点可能停留在 body，事件到不了 chart 元素；
  // window 捕获能最先拿到方向键，preventDefault 才能挡住 Safari 的页面滚动。
  window.addEventListener('keydown', function (e) {
    if (!chartActive() || !state.code) return;
    // 用 activeElement 而非 e.target：捕获阶段事件可能来自 window，target 失真。
    var el = document.activeElement || {};
    var tag = (el.tagName || '').toUpperCase();
    var editable = el.isContentEditable || tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT';
    if (editable || e.ctrlKey || e.metaKey || e.altKey) return;
    var k = e.key, hit = true;
    if (k === 'ArrowUp' || k === 'z' || k === 'Z') chartZoom(1.15);
    else if (k === 'ArrowDown' || k === 'x' || k === 'X') chartZoom(1 / 1.15);
    else if (k === 'ArrowLeft') chartMove(-1);
    else if (k === 'ArrowRight') chartMove(1);
    else if (k === '0') chartReset();
    else hit = false;
    if (hit) { e.preventDefault(); e.stopImmediatePropagation(); }
  }, true);
  // 键盘导航区（自选栏 / 新闻）激活时，方向键必须交给下方导航处理器；
  // 否则 chartHover 残留或 canvas 仍持有焦点会让先注册的图表处理器抢先
  // stopImmediatePropagation，导致按 [ 后 ↑↓ 只缩放K线、无法选择自选股。
  function chartActive() {
    if (navZone === 'sidebar' || navZone === 'news' || sidebarLocked) return false;
    return chartHover || document.activeElement === chart;
  }

  /* ---------- 触摸交互（仅触摸设备绑定；桌面端不会触发 touch 事件，行为不变） ----------
     单指：轻点显示十字光标 / 左右拖动平移；双指：捏合缩放。 */
  if (window.QTDevice && window.QTDevice.isTouch && chart) {
    var pinchDist = 0; // 双指上一帧距离
    function touchX(t) { return t.clientX - chart.getBoundingClientRect().left; }
    function dist2(a, b) { var dx = a.clientX - b.clientX, dy = a.clientY - b.clientY; return Math.sqrt(dx * dx + dy * dy); }
    chart.addEventListener('touchstart', function (e) {
      if (e.touches.length === 1) {
        var x = touchX(e.touches[0]);
        chartPointer(x); // 轻点立即显示十字光标与数值
        if (state.period !== 'minute') state.drag = x;
        chartHover = true; focusChart();
      } else if (e.touches.length === 2) {
        state.drag = null;
        pinchDist = dist2(e.touches[0], e.touches[1]);
      }
    }, { passive: true });
    chart.addEventListener('touchmove', function (e) {
      if (e.touches.length === 1) {
        e.preventDefault(); // 阻止页面滚动，保证拖动平滑
        chartPointer(touchX(e.touches[0]));
      } else if (e.touches.length === 2) {
        e.preventDefault();
        var d = dist2(e.touches[0], e.touches[1]);
        if (pinchDist > 0 && d > 0) chartZoom(d / pinchDist);
        pinchDist = d;
      }
    }, { passive: false });
    function endTouch(e) {
      if (e.touches.length === 0) { state.drag = null; pinchDist = 0; }
      else if (e.touches.length === 1) {
        pinchDist = 0; // 双指回落到单指：重置拖动基准
        if (state.period !== 'minute') state.drag = touchX(e.touches[0]);
      }
    }
    chart.addEventListener('touchend', endTouch, { passive: true });
    chart.addEventListener('touchcancel', endTouch, { passive: true });
  }

  /* ---------- 键盘导航状态机（对齐本地 SidebarKeyNav / WatchlistNav） ----------
     区域：sidebar（鼠标悬停自选栏或 [ 锁定）/ news（悬停新闻区）/ chart（上面处理）。
     右键菜单打开时方向键优先在菜单内移动。 */
  var navZone = null;          // 'sidebar' | 'news' | null
  var sidebarLocked = false;   // [ 锁定侧栏
  var navRow = -1;             // 侧栏焦点行下标
  var navNews = -1;            // 新闻焦点条下标
  var menuSel = -1;            // 右键菜单选中项下标（在可用项里）
  // 键盘模式：方向键导航进入后抑制鼠标悬浮覆盖层；鼠标有意移动（>6px）退出，
  // 对齐本地 MarketNews/StockNews KeyController 的 keyboardMode 互斥模型。
  var kbMode = null;           // null | 'sidebar' | 'news'
  var kbAnchor = null;         // { x, y } 进入键盘模式时的鼠标位置
  function enterKbMode(zone) {
    kbMode = zone;
    kbAnchor = { x: lastPointer.x, y: lastPointer.y };
    if (zone === 'news') $('newsList').classList.add('kb-mode');
    else $('watchlist').classList.add('kb-mode');
  }
  function exitKbMode() {
    if (!kbMode) return;
    kbMode = null; kbAnchor = null;
    $('newsList').classList.remove('kb-mode');
    $('watchlist').classList.remove('kb-mode');
  }
  var lastPointer = { x: -1, y: -1 };
  // Safari 对 transform/opacity 合成层元素的 :hover 刷新不可靠（鼠标已停其上时不重算），
  // 与之前键盘修复同源。这里用 mousemove 主动驱动 .is-hover，跨浏览器一致。
  var hoverEl = null;
  function setHoverEl(el) {
    if (el === hoverEl) return;
    if (hoverEl) hoverEl.classList.remove('is-hover');
    hoverEl = el || null;
    if (hoverEl) hoverEl.classList.add('is-hover');
  }
  document.addEventListener('mousemove', function (e) {
    lastPointer.x = e.clientX; lastPointer.y = e.clientY;
    // 用命中测试找到当前鼠标所在的可悬浮行（覆盖层 pointer-events:none，会命中底层行）
    var hit = document.elementFromPoint(e.clientX, e.clientY);
    var row = hit && hit.closest ? hit.closest('.watch-row, .news-item') : null;
    // 键盘模式由 CSS 的 .kb-mode 规则压制 .is-hover 显示，这里照常跟踪位置即可
    setHoverEl(row);
    if (!kbMode || !kbAnchor) return;
    var dx = e.clientX - kbAnchor.x, dy = e.clientY - kbAnchor.y;
    if (dx * dx + dy * dy > 36) { // 6px 阈值，忽略手抖
      exitKbMode();
      markFocus(newsItems(), -1); navNews = -1;
      markFocus(sidebarRows(), -1); navRow = -1;
    }
  }, { passive: true });
  // 鼠标离开文档时清掉悬浮态
  document.addEventListener('mouseleave', function () { setHoverEl(null); });

  function sidebarRows() { return Array.prototype.slice.call($('watchlist').querySelectorAll('.watch-row')); }
  function newsItems() { return Array.prototype.slice.call($('newsList').querySelectorAll('.news-item')); }
  function menuItems() {
    return Array.prototype.slice.call($('ctxMenu').querySelectorAll('.ctx-item')).filter(function (b) {
      return !b.classList.contains('disabled') && !b.disabled;
    });
  }
  function markFocus(list, idx) {
    list.forEach(function (el, i) { el.classList.toggle('kb-focus', i === idx); });
    if (idx >= 0 && list[idx] && list[idx].scrollIntoView) list[idx].scrollIntoView({ block: 'nearest' });
  }
  function clearNavFocus() {
    markFocus(sidebarRows(), -1);
    markFocus(newsItems(), -1);
  }
  function menuOpen() { return !$('ctxMenu').classList.contains('hidden'); }
  function markMenuSel() {
    var items = menuItems();
    items.forEach(function (b, i) { b.classList.toggle('sel', i === menuSel); });
    if (menuSel >= 0 && items[menuSel] && items[menuSel].scrollIntoView) items[menuSel].scrollIntoView({ block: 'nearest' });
  }
  function syncNavRowToCode() {
    var rows = sidebarRows();
    if (!rows.length) { navRow = -1; return; }
    var idx = -1;
    for (var i = 0; i < rows.length; i++) { if (rows[i].getAttribute('data-code') === state.code) { idx = i; break; } }
    navRow = idx >= 0 ? idx : 0;
  }
  function activateSidebar(lock) {
    navZone = 'sidebar';
    if (lock) {
      // 仅 [ 键盘锁定才设焦点高亮，避免鼠标悬浮时选中行与悬浮行"双放大覆盖层"
      sidebarLocked = true;
      // [ 表示把键盘控制权从 K 线交回自选栏：彻底放下图表的悬浮/焦点态，
      // 防止方向键被图表处理器截走（chartActive 里另有 navZone 双保险）。
      chartHover = false;
      if (document.activeElement === chart) {
        try { chart.blur(); } catch (err) {}
      }
      syncNavRowToCode();
      markFocus(sidebarRows(), navRow);
    } else {
      markFocus(sidebarRows(), -1);
    }
    markFocus(newsItems(), -1);
  }
  function activateChartKeys() {
    sidebarLocked = false; navZone = null;
    exitKbMode();
    clearNavFocus();
    chartHover = true; focusChart();
  }
  function moveNavRow(delta) {
    var rows = sidebarRows();
    if (!rows.length) return;
    if (navRow < 0) syncNavRowToCode();
    enterKbMode('sidebar');
    navRow = Math.max(0, Math.min(rows.length - 1, navRow + delta));
    var code = rows[navRow].getAttribute('data-code');
    if (code) select(code); // 焦点行即当前个股，空格/S 作用于它（select 会重建行）
    markFocus(sidebarRows(), navRow); // 重建后再高亮
  }
  function moveNavNews(delta) {
    var items = newsItems();
    if (!items.length) return;
    enterKbMode('news');
    navNews = Math.max(0, Math.min(items.length - 1, navNews + delta));
    markFocus(items, navNews);
  }
  function openMenuForRow() {
    var rows = sidebarRows();
    if (!rows.length) return;
    if (navRow < 0) syncNavRowToCode();
    var row = rows[navRow];
    var code = row.getAttribute('data-code');
    var q = state.quotes[code] || {};
    var r = row.getBoundingClientRect();
    showCtxMenu(r.left + 8, r.bottom - 2, code, q.name || code);
    menuSel = 0; markMenuSel();
  }
  // 区域悬停：鼠标进入自选栏/新闻区切换导航区；[ 锁定时不被鼠标离开清除。
  // 鼠标重新进入某区域视为恢复鼠标交互 → 退出键盘模式（对齐本地 mouseMoved 退出 keyboardMode）。
  $('watchlist').addEventListener('mouseenter', function () { exitKbMode(); if (!sidebarLocked) activateSidebar(false); });
  $('watchlist').addEventListener('mouseleave', function () { if (!sidebarLocked && navZone === 'sidebar') { navZone = null; exitKbMode(); clearNavFocus(); } });
  $('newsList').addEventListener('mouseenter', function () { exitKbMode(); if (!sidebarLocked) { navZone = 'news'; navNews = -1; markFocus(newsItems(), -1); } });
  $('newsList').addEventListener('mouseleave', function () { if (navZone === 'news') { navZone = null; exitKbMode(); markFocus(newsItems(), -1); } });

  window.addEventListener('keydown', function (e) {
    var tag = (e.target && e.target.tagName || '').toUpperCase();
    if (tag === 'INPUT' || tag === 'TEXTAREA' || e.ctrlKey || e.metaKey || e.altKey) return;

    // 右键菜单打开：↑↓ 选择、Enter 确认、← 关闭（Esc 交给下方 document 监听统一处理）
    if (menuOpen()) {
      var items = menuItems();
      if (e.key === 'ArrowDown' || e.key === 'ArrowUp') {
        e.preventDefault(); e.stopImmediatePropagation();
        if (!items.length) return;
        menuSel = menuSel < 0 ? 0 : Math.max(0, Math.min(items.length - 1, menuSel + (e.key === 'ArrowDown' ? 1 : -1)));
        markMenuSel(); return;
      }
      if (e.key === 'Enter') {
        e.preventDefault(); e.stopImmediatePropagation();
        if (menuSel >= 0 && items[menuSel]) items[menuSel].click();
        return;
      }
      if (e.key === 'ArrowLeft') { e.preventDefault(); e.stopImmediatePropagation(); hideCtxMenu(); return; }
      if (e.key === 'Escape') return; // 交给下方 document 监听统一关闭菜单
      e.preventDefault(); e.stopImmediatePropagation(); // 菜单模态：吞掉其它键，避免误触全局热键
      return;
    }

    // [ 锁定自选栏 / ] 激活 K 线（App.js 内消费，避免与全局热键重复）
    if (e.key === '[') { e.preventDefault(); e.stopImmediatePropagation(); activateSidebar(true); return; }
    if (e.key === ']') { e.preventDefault(); e.stopImmediatePropagation(); activateChartKeys(); return; }

    if (navZone === 'sidebar') {
      if (e.key === 'ArrowDown') { e.preventDefault(); e.stopImmediatePropagation(); moveNavRow(1); return; }
      if (e.key === 'ArrowUp') { e.preventDefault(); e.stopImmediatePropagation(); moveNavRow(-1); return; }
      if (e.key === 'ArrowRight') { e.preventDefault(); e.stopImmediatePropagation(); openMenuForRow(); return; }
    } else if (navZone === 'news') {
      if (e.key === 'ArrowDown') { e.preventDefault(); e.stopImmediatePropagation(); moveNavNews(1); return; }
      if (e.key === 'ArrowUp') { e.preventDefault(); e.stopImmediatePropagation(); moveNavNews(-1); return; }
      if (e.key === 'Enter') {
        e.preventDefault(); e.stopImmediatePropagation();
        var items2 = newsItems();
        if (navNews >= 0 && items2[navNews]) items2[navNews].click();
        return;
      }
    }
  }, true);

  /* ---------- 网络：浏览器直连公开接口 ---------- */
  // 统一快照时间为 YYYY/MM/DD HH:MM:SS（与港股格式一致）：
  // A股为 14 位连写 20261218105956，港股为 2026/12/18 10:44:49，均为北京时间。
  function formatQuoteTime(t) {
    t = String(t || '').trim();
    var m = t.match(/^(\d{4})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})$/);
    if (m) return m[1] + '/' + m[2] + '/' + m[3] + ' ' + m[4] + ':' + m[5] + ':' + m[6];
    m = t.match(/^(\d{4})[-\/](\d{2})[-\/](\d{2})\s+(\d{2}):(\d{2}):(\d{2})/);
    if (m) return m[1] + '/' + m[2] + '/' + m[3] + ' ' + m[4] + ':' + m[5] + ':' + m[6];
    return t;
  }
  function parseSnapshot(code, v) {
    function at(i) { return v[i] || ''; }
    function f(i) { return num(at(i)); }
    var price = f(3), prev = f(4);
    var amount = f(37);
    if (/^(sh|sz|bj)/.test(code) && amount > 0 && amount < 1e7) amount *= 10000;
    var t = formatQuoteTime(at(30));
    if (/^(hk|sh|sz|bj)/.test(code) && f(5) === 0 && f(33) === 0 && f(34) === 0 && prev > 0 && Math.abs(price - prev) > 1e-9) {
      price = prev;
      return { code: code, name: at(1), price: price, prev_close: prev, open: 0, high: 0, low: 0,
        volume: 0, amount: 0, change: 0, change_percent: 0, time: t };
    }
    return { code: code, name: at(1), price: price, prev_close: prev, open: f(5), high: f(33), low: f(34),
      volume: Math.round(f(36)), amount: amount, change: f(31), change_percent: f(32),
      turnover_rate: f(38), pe_ratio: f(39), pb_ratio: f(46) > 0 ? f(46) : f(47),
      market_cap: f(45), time: t };
  }
  // 腾讯美股接口要求代码大写（usMU），而本地池统一存小写（usmu）；请求前标准化。
  function apiCode(code) {
    return /^us/i.test(code) ? 'us' + code.slice(2).toUpperCase() : code;
  }
  // 分享网关要求每个请求携带 sharecode；从当前 URL 提取后附加到同源 API。
  function shareQuery() {
    var m = /(?:^|[?&])sharecode=([^&]+)/.exec(window.location.search || '');
    return m ? '&sharecode=' + encodeURIComponent(m[1]) : '';
  }

  /* ---------- 统一后端契约与自动探测（借鉴 OpenTick OT.connect） ---------- */
  // 启动时探测 /api/health，成功用同源代理（港股叠加新浪 rt_hk 实时源），
  // 失败自动降级浏览器直连公开接口；任一接口代理失效即记住降级，避免每处各写一套兜底。
  var QT_API = {
    backend: 'proxy',   // 'proxy' | 'direct'
    probed: false,
    contract: null,
    lastError: '',
    failStreak: 0,      // 连续代理失败次数；单次接口失败只做本次直连回退，不全局降级
    probe: function (cb) {
      var self = this, done = false;
      var timer = setTimeout(function () {
        if (done) return;
        done = true; self.probed = true; self.backend = 'direct'; self.lastError = QTT('探测超时');
        if (cb) cb(false);
      }, 3000);
      // 统一走 proxyFetch 自动附 sharecode（shareQuery 返回 "&sharecode=..."，直接拼到无 ? 的路径会 404）
      self.proxyFetch('/api/health')
        .then(function (r) { return r.json(); })
        .then(function (j) {
          if (done) return;
          done = true; clearTimeout(timer);
          self.probed = true; self.backend = (j && j.ok) ? 'proxy' : 'direct';
          self.contract = j || null;
          if (j && j.ok) self.failStreak = 0;
          if (cb) cb(!!(j && j.ok));
        })
        .catch(function (e) {
          if (done) return;
          done = true; clearTimeout(timer);
          self.probed = true; self.backend = 'direct';
          self.lastError = String((e && e.message) || e);
          if (cb) cb(false);
        });
    },
    noteSuccess: function () { this.failStreak = 0; },
    // 仅连续多次代理请求失败才全局降级；单个接口偶发 502 只影响该次请求（直连回退），
    // 避免把中文搜索、基本面等依赖代理的能力一起拖垮。
    degrade: function () {
      if (this.backend !== 'proxy') return;
      this.failStreak++;
      if (this.failStreak >= 3) this.backend = 'direct';
    },
    proxyFetch: function (path) {
      var self = this, q = shareQuery();
      var url = path + (q ? (path.indexOf('?') >= 0 ? q : '?' + q.slice(1)) : '');
      return fetch(url, { cache: 'no-store' })
        .then(function (r) {
          if (!r.ok) throw new Error('api ' + r.status);
          self.noteSuccess();
          return r;
        });
    },
    quotes: function (codes, cb) {
      var self = this, apiCodes = codes.map(apiCode);
      function direct() {
        return fetch('https://qt.gtimg.cn/q=' + apiCodes.join(','), { cache: 'no-store' })
          .then(function (r) { return r.arrayBuffer(); })
          .then(function (buf) { return { text: new TextDecoder('gbk').decode(buf), via: QTT('直连') }; });
      }
      function fallback(err) {
        self.degrade();
        direct().then(function (res) { cb(null, res); }, function (e) { cb(e || err); });
      }
      if (self.backend === 'direct') return fallback(null);
      self.proxyFetch('/api/quotes?codes=' + encodeURIComponent(apiCodes.join(',')))
        .then(function (r) { return r.json(); })
        .then(function (j) {
          if (!j.ok || !j.text) throw new Error(j.error || 'empty');
          cb(null, { text: j.text, via: QTT('代理') });
        })
        .catch(fallback);
    },
    kline: function (param, cb) {
      var self = this;
      function direct() {
        return fetch('https://web.ifzq.gtimg.cn/appstock/app/fqkline/get?param=' + encodeURIComponent(param),
          { cache: 'no-store' }).then(function (r) { if (!r.ok) throw new Error('direct ' + r.status); return r.json(); });
      }
      function fallback(err) {
        self.degrade();
        direct().then(function (j) { cb(null, j); }, function (e) { cb(e || err); });
      }
      if (self.backend === 'direct') return fallback(null);
      self.proxyFetch('/api/kline?param=' + encodeURIComponent(param))
        .then(function (r) { return r.json(); })
        .then(function (j) { if (!j || !j.data) throw new Error('empty'); cb(null, j); })
        .catch(fallback);
    },
    minute: function (code, cb) {
      var self = this;
      function direct() {
        return fetch('https://web.ifzq.gtimg.cn/appstock/app/minute/query?code=' + encodeURIComponent(code),
          { cache: 'no-store' }).then(function (r) { if (!r.ok) throw new Error('direct ' + r.status); return r.json(); });
      }
      function fallback(err) {
        self.degrade();
        direct().then(function (j) { cb(null, j); }, function (e) { cb(e || err); });
      }
      if (self.backend === 'direct') return fallback(null);
      self.proxyFetch('/api/minute?code=' + encodeURIComponent(code))
        .then(function (r) { return r.json(); })
        .then(function (j) { if (!j || !j.data) throw new Error('empty'); cb(null, j); })
        .catch(fallback);
    },
    news: function (code, cb) {
      var self = this;
      function direct() {
        function getType(t) {
          var url = 'https://proxy.finance.qq.com/ifzqgtimg/appstock/news/info/search'
            + '?_appver=1.0&page=1&symbol=' + encodeURIComponent(apiCode(code)) + '&n=10&type=' + t;
          return fetch(url, { cache: 'no-store' }).then(function (r) { return r.json(); });
        }
        function map(o) {
          return (((o.data || {}).data) || []).map(function (x) {
            return { id: x.id || '', title: (x.title || '').trim(), time: x.time || '',
              src: x.src || '', url: x.url || '' };
          }).filter(function (x) { return x.title && x.url; });
        }
        return getType(2).then(function (o) {
          var items = map(o); return items.length ? items : getType(1).then(function (o2) { return map(o2); });
        });
      }
      function fallback(err) {
        self.degrade();
        direct().then(function (items) { cb(null, items); }, function (e) { cb(e || err); });
      }
      if (self.backend === 'direct') return fallback(null);
      self.proxyFetch('/api/news?code=' + encodeURIComponent(apiCode(code)))
        .then(function (r) { return r.json(); })
        .then(function (j) { if (!j.ok) throw new Error(j.error || 'empty'); cb(null, j.items || []); })
        .catch(fallback);
    },
    search: function (q, cb) {
      var self = this;
      function direct() {
        var url = 'https://smartbox.gtimg.cn/s3/?t=all&q=' + encodeURIComponent(q);
        return fetch(url, { cache: 'no-store' }).then(function (r) { return r.arrayBuffer(); })
          .then(function (buf) {
            var text = new TextDecoder('gbk').decode(buf);
            var m = /^\s*\w+\s*=\s*"([^"]*)"/.exec(text);
            var body = m ? m[1] : text, out = [], seen = {};
            body.split('^').forEach(function (seg) {
              var f = seg.split('~');
              if (f.length < 5 || f[4].indexOf('GP') !== 0) return;
              var mk = f[0].toLowerCase(), cd = f[1].toLowerCase(), nm = f[2];
              if (['sh', 'sz', 'bj', 'hk', 'us'].indexOf(mk) < 0) return;
              try { nm = JSON.parse('"' + nm + '"'); } catch (e) {}
              if (mk === 'us') cd = cd.replace(/\.(oq|n|am|ps|ny|otc)$/, '');
              var full = mk + cd;
              if (seen[full] || !cd) return;
              seen[full] = 1; out.push({ code: full, name: nm });
            });
            return out;
          });
      }
      function fallback(err) {
        self.degrade();
        direct().then(function (items) { cb(null, items); }, function (e) { cb(e || err); });
      }
      if (self.backend === 'direct') return fallback(null);
      self.proxyFetch('/api/search?q=' + encodeURIComponent(q))
        .then(function (r) { return r.json(); })
        .then(function (j) { cb(null, j.items || []); })
        .catch(fallback);
    },
    fundamentals: function (code, cb) {
      if (this.backend === 'direct') return cb(new Error(QTT('基本面需后端代理')));
      this.proxyFetch('/api/fundamentals?code=' + encodeURIComponent(code))
        .then(function (r) { return r.json(); })
        .then(function (j) { if (!j.ok) throw new Error(j.error || 'empty'); cb(null, j); },
              function (e) { cb(e); });
    }
  };

  /* ---------- 连接状态徽章与断流 / 陈旧检测 ---------- */
  // 不以「上次请求结束」为准，而以「最后成功更新时间」为准；
  // 结合行情快照本身的时间戳，盘中港股/代理若退化为 15 分钟延时也能显式提示。
  var feed = {
    state: 'connecting',
    lastOkAt: 0,
    lastVia: '',
    failCount: 0,
    lastQuoteTime: ''
  };
  function quoteLagMinutes() {
    var c = state.code || (state.watchlist[0] && state.watchlist[0].code);
    var q = c && state.quotes[c];
    var t = q && q.time;
    if (!t) return -1;
    var m = /^(\d{4})\/(\d{2})\/(\d{2})\s+(\d{2}):(\d{2}):(\d{2})$/.exec(t);
    if (!m) return -1;
    var ts = new Date(+m[1], +m[2] - 1, +m[3], +m[4], +m[5], +m[6]).getTime();
    return (Date.now() - ts) / 60000;
  }
  function isTradingHours() {
    var d = new Date(), day = d.getDay(), t = d.getHours() * 60 + d.getMinutes();
    if (day === 0 || day === 6) return false;
    return (t >= 570 && t <= 905) || (t >= 1290 || t <= 300);
  }
  function updateFeedBadge() {
    var el = $('mktStatus'); if (!el) return;
    var age = feed.lastOkAt ? Math.max(0, Math.round((Date.now() - feed.lastOkAt) / 1000)) : -1;
    var st, text;
    if (!state.live) { st = 'cached'; text = QTT('自动刷新已暂停'); }
    else if (feed.failCount >= 2 || age > 180) { st = 'offline'; text = QTT('断流 · 显示本地快照'); }
    else if (age > 45) { st = 'stale'; text = QTT('数据陈旧 · ') + age + QTT('s 未更新'); }
    else if (age < 0) { st = 'connecting'; text = QTT('正在连接…'); }
    else {
      st = feed.lastVia === QTT('直连') ? 'direct' : 'live';
      text = (st === 'live' ? QTT('实时 · 代理') : QTT('浏览器直连')) + ' · ' + age + 's';
      var lag = quoteLagMinutes();
      if (lag > 10 && isTradingHours()) { st = 'stale'; text = QTT('行情延时 · ') + Math.round(lag) + QTT(' 分钟'); }
    }
    feed.state = st;
    el.setAttribute('data-state', st);
    el.textContent = text;
    el.title = text + (feed.lastQuoteTime ? QTT(' · 行情时间 ') + feed.lastQuoteTime : '');
  }
  // 统一解析腾讯快照文本（同源代理返回 UTF-8 text，直连返回 GBK buffer）
  function applySnapshotText(text) {
    var re = /v_([a-zA-Z0-9]+)="([^"]*)"/g, m, n = 0;
    while ((m = re.exec(text)) !== null) {
      var parts = m[2].split('~');
      if (parts.length < 35) continue;
      var key = /^us/i.test(m[1]) ? 'us' + m[1].slice(2).toLowerCase() : m[1];
      state.quotes[key] = parseSnapshot(key, parts);
      n++;
    }
    return n;
  }
  // 优先走 QT_API（同源后端代理，含港股新浪实时叠加），失败由契约层自动降级浏览器直连。
  // manual=true 时给按钮明确的成功/失败反馈；自动轮询不碰按钮，避免每 5s 闪烁。
  function fetchQuotes(manual) {
    var codes = state.watchlist.map(function (w) { return w.code; });
    if (!codes.length) return;
    var btn = $('refreshBtn');
    if (manual) btn.textContent = QTT('刷新中…');
    QT_API.quotes(codes, function (err, res) {
      if (err || !res) {
        feed.failCount++;
        updateFeedBadge();
        if (manual) {
          btn.textContent = QTT('刷新失败');
          btn.classList.remove('refreshed');
          setTimeout(function () { if (btn.textContent === QTT('刷新失败')) btn.textContent = QTT('刷新'); }, 2200);
        }
        return;
      }
      applySnapshotText(res.text);
      feed.lastOkAt = Date.now();
      feed.failCount = 0;
      feed.lastVia = res.via || '';
      var q = state.quotes[state.code];
      feed.lastQuoteTime = (q && q.time) || '';
      updateFeedBadge();
      var now = new Date().toLocaleTimeString('zh-CN', { hour12: false });
      $('dataTime').textContent = QTT('报价 ') + now;
      renderWatchlist(); renderHead(); draw();
      if (manual) {
        btn.textContent = '✓ ' + now;
        btn.classList.add('refreshed');
        setTimeout(function () {
          if (btn.textContent.indexOf('✓') === 0) { btn.textContent = QTT('刷新'); btn.classList.remove('refreshed'); }
        }, 2200);
      }
    });
  }
  // 顶栏显示图表数据的真实时间（分时最后一点 / K线最后一根日期），便于判断新鲜度。
  // 按周期分别记录，切换日K/分时不会串味。
  function renderChartTime() {
    var el = $('chartTime');
    if (!el) return;
    var t = state.period === 'minute' ? (state.chartTimeM || '') : (state.chartTimeK || '');
    el.textContent = t ? (QTT('图 ') + t) : QTT('图 —');
    el.title = t ? (QTT('图表数据截至 ') + t) : QTT('图表数据时间未知');
  }

  // 腾讯 K线要求美股 ticker 大写；且裸 usMU 只返回零星数据，需带交易所后缀
  // (.OQ 纳斯达克 / .N 纽交所) 才有完整历史。按候选轮换，取第一个 >=5 根的结果。
  function klineCandidates(code) {
    var api = apiCode(code);
    if (/^us/i.test(code)) return [api + '.OQ', api + '.N', api];
    return [api];
  }
  function fetchKline(code, force) {
    if (!code || (state.fetched[code + '_k'] && !force)) return;
    var cands = klineCandidates(code), idx = 0;
    // 统一走 QT_API（同源代理优先，失败自动降级直连）
    function getJson(api, cb) {
      QT_API.kline(api + ',day,,,180,qfq', function (err, j) {
        if (err) return attempt();
        cb(j);
      });
    }
    function attempt() {
      if (idx >= cands.length) return; // 全部候选都不足，不标记，允许重试
      var api = cands[idx++];
      getJson(api, function (j) {
        var d = (j.data || {})[api] || {};
        var rows = d.qfqday || d.day || [];
        if (rows.length < 5) return attempt(); // 数据不足，换下一个候选
        var bars = rows.map(function (r) {
          return { date: r[0], open: num(r[1]), close: num(r[2]), high: num(r[3]), low: num(r[4]), volume: num(r[5]) };
        });
        state.klines[code] = bars;
        state.fetched[code + '_k'] = true;
        state.count = Math.min(state.count, bars.length);
        state.chartTimeK = bars.length ? bars[bars.length - 1].date : '';
        renderChartTime();
        draw();
      });
    }
    attempt();
  }
  function fetchMinute(code, force) {
    if (!code || (state.fetched[code + '_m'] && !force)) return;
    var api = apiCode(code);
    function render(j) {
      var d = (((j.data || {})[api] || {}).data || {}).data || [];
      if (!d.length) return; // 空数据不标记，允许重试
      state.minutes[code] = d.map(function (line) {
        var p = String(line).trim().split(/\s+/);
        return { t: p[0], p: num(p[1]), cv: num(p[2]), ca: num(p[3]) };
      });
      state.fetched[code + '_m'] = true;
      var lastT = String(d[d.length - 1]).trim().split(/\s+/)[0] || '';
      state.chartTimeM = lastT.length === 4 ? lastT.slice(0, 2) + ':' + lastT.slice(2) : lastT;
      renderChartTime();
      draw();
    }
    QT_API.minute(api, function (err, j) { if (!err) render(j); });
  }

  /* ---------- 添加自选 ---------- */
  function openModal() { $('modal').classList.remove('hidden'); $('searchInput').value = ''; $('searchResults').innerHTML = ''; $('searchInput').focus(); }
  function closeModal() { $('modal').classList.add('hidden'); }
  $('addBtn').addEventListener('click', openModal);
  $('closeModal').addEventListener('click', closeModal);
  $('modal').addEventListener('click', function (e) { if (e.target === $('modal')) closeModal(); });
  document.addEventListener('keydown', function (e) { if (e.key === 'Escape') closeModal(); });
  var searchSeq = 0;
  $('searchInput').addEventListener('input', function () {
    var raw = $('searchInput').value.trim();
    var q = raw.toLowerCase();
    var my = ++searchSeq;
    var box = $('searchResults');
    if (!q) { box.innerHTML = ''; return; }

    function rank(it) {
      var lc = it.code.toLowerCase().replace(/^(us|hk|sh|sz|bj)/, '');
      var nm = (it.name || '').toLowerCase();
      if (lc === q) return 0;
      if (lc.indexOf(q) === 0) return 1;
      if (nm.indexOf(q) === 0) return 2;
      if (nm.indexOf(q) >= 0) return 3;
      return 4;
    }
    function render(list) {
      if (my !== searchSeq) return; // 输入已变化，丢弃过期结果
      box.innerHTML = '';
      list.sort(function (a, b) { return rank(a) - rank(b); });
      list.slice(0, 12).forEach(function (it) {
        var row = document.createElement('div');
        row.className = 'search-row';
        var a = document.createElement('span'); a.textContent = it.name || it.code;
        var b = document.createElement('span'); b.textContent = it.code;
        row.appendChild(a); row.appendChild(b);
        row.addEventListener('click', function () {
          closeModal();
          addAndSelect(it.code, it.name); // 加入自选 + 拉行情/K线/新闻 + 选中
        });
        box.appendChild(row);
      });
    }

    // 1) 本地池命中：立即渲染，无需等待网络
    var merged = [], seen = {};
    Object.keys(state.quotes).forEach(function (c) {
      var nm = state.quotes[c].name || '';
      if (c.toLowerCase().indexOf(q) >= 0 || nm.toLowerCase().indexOf(q) >= 0) {
        if (!seen[c]) { seen[c] = 1; merged.push({ code: c, name: nm || c }); }
      }
    });
    render(merged.slice());

    // 2) 远端股票词表补充：覆盖不在本地池的股票（如格力电器 sz000651）
    QT_API.search(raw, function (err, items) {
      if (err || my !== searchSeq) return; /* 远端失败时保留本地结果 */
      (items || []).forEach(function (it) {
        if (it.code && !seen[it.code]) { seen[it.code] = 1; merged.push(it); }
      });
      render(merged.slice());
    });
  });

  /* ---------- 主题 / 刷新 / 启动 ---------- */
  function applyTheme(t) {
    document.body.dataset.theme = t;
    try { localStorage.setItem(LS_THEME, t); } catch (e) {}
    draw();
  }
  applyTheme(loadJSON(LS_THEME, 'dark') === 'light' ? 'light' : 'dark');
  $('themeBtn').addEventListener('click', function () { applyTheme(document.body.dataset.theme === 'light' ? 'dark' : 'light'); });
  // 指标副图切换（RSI / MACD，选择持久化）
  var indBtns = $('indBtns');
  function syncIndBtns() {
    if (!indBtns) return;
    Array.prototype.forEach.call(indBtns.querySelectorAll('button[data-ind]'), function (b) {
      b.classList.toggle('on', b.getAttribute('data-ind') === state.indicator);
    });
  }
  if (indBtns) indBtns.addEventListener('click', function (ev) {
    var t = ev.target;
    while (t && t !== indBtns && t.tagName !== 'BUTTON') t = t.parentNode;
    if (!t || t === indBtns || !t.getAttribute('data-ind')) return;
    state.indicator = t.getAttribute('data-ind') || 'none';
    saveJSON(LS_IND, state.indicator);
    syncIndBtns();
    draw();
  });
  syncIndBtns();
  $('refreshBtn').addEventListener('click', function () {
    state.fetched = {};
    fetchQuotes(true);
    if (state.period === 'minute') fetchMinute(state.code, true); else fetchKline(state.code, true);
  });

  updateFeedBadge();
  QT_API.probe(function () { updateFeedBadge(); });
  renderAll();
  fetchQuotes();
  if (state.period === 'minute') fetchMinute(state.code); else fetchKline(state.code);
  renderChartTime();

  // 轮询：报价 5 秒（与后端 TTL_QUOTE 对齐）；分时 15 秒；日K 60 秒。
  // 仅在开启自动刷新且页面可见时执行，避免后台标签页堆积无效请求。
  var POLL_MS = 5000, pollTick = 0;
  setInterval(function () {
    if (!state.live || document.hidden || !state.code) return;
    pollTick++;
    fetchQuotes();
    if (state.period === 'minute') {
      if (pollTick % 3 === 0) fetchMinute(state.code, true);
    } else if (pollTick % 12 === 0) {
      fetchKline(state.code, true);
    }
  }, POLL_MS);

  // 状态看门狗：即使某次请求挂起，也能按「最后成功更新时间」自动切到陈旧/断流。
  setInterval(updateFeedBadge, 3000);
  // 降级直连后每 60s 静默复探后端，恢复即切回代理（重新获得港股新浪实时价）。
  setInterval(function () {
    if (QT_API.backend === 'direct' && state.live && !document.hidden) {
      QT_API.probe(function (ok) { if (ok) fetchQuotes(); });
    }
  }, 60000);

  // 从后台切回前台立即补齐报价与图表，不必等下一个 5 秒周期。
  document.addEventListener('visibilitychange', function () {
    if (document.hidden || !state.live || !state.code) return;
    fetchQuotes();
    if (state.period === 'minute') fetchMinute(state.code, true);
    else fetchKline(state.code, true);
  });
  if (window.ResizeObserver) new ResizeObserver(function () { draw(); }).observe(chart.parentNode);
  else window.addEventListener('resize', draw);

  function addAndSelect(code, name) {
    if (!code) return;
    if (!state.watchlist.some(function (w) { return w.code === code; })) {
      state.watchlist.push({ code: code, name: name || code, market: '' });
      saveJSON(LS_WATCH, state.watchlist);
      fetchQuotes();
      fetchKline(code);
    }
    select(code);
  }
  // 仅查看：切换到该股（K线/新闻/行情头跟随），但不写入自选列表。
  // 供热力图点击使用——用户的意图是"查看"而非"加入自选"。
  function previewStock(code) {
    if (!code) return;
    select(code); // 切当前标的 + renderAll(含新闻) + 拉K线
    // 若该股不在自选池，没有快照，补拉单只报价填行情头（同样不写 watchlist）
    if (!state.quotes[code] || !state.quotes[code].name) {
      QT_API.quotes([code], function (err, res) {
        if (!err && applySnapshotText(res.text) > 0) renderHead();
      });
    }
  }

  /* ---------- 任意标的解析与按需补数（供 CLI 查询非本地池股票） ---------- */
  // 裸代码补全市场前缀：000651->sz000651, 00700->hk00700, TSLA->ustsla
  function normalizeBareCode(s) {
    s = String(s || '').trim().toLowerCase();
    // 已带市场前缀：完整保留，不剥前缀重新推断（否则 sz000651 会被误判为 bj000651）
    var pref = /^(sh|sz|bj|hk|us)(.+)$/.exec(s);
    if (pref) {
      var rest = pref[2];
      if (pref[1] === 'us' && /^[a-z0-9]+/i.test(rest)) {
        return 'us' + rest.replace(/\.(oq|n|am|ps|ny|otc)$/, '');
      }
      return pref[1] + rest;
    }
    // 裸代码推断：6 位 A 股（6/9→沪，4/8→北交，其余 0/2/3→深），5 位港股，字母→美股
    if (/^\d{6}$/.test(s)) return (/^[69]/.test(s) ? 'sh' : (/^[48]/.test(s) ? 'bj' : 'sz')) + s;
    if (/^\d{5}$/.test(s)) return 'hk' + s;
    if (/^[a-z][a-z0-9.]*$/.test(s)) return 'us' + s.replace(/\.(oq|n|am|ps|ny|otc)$/, '');
    return null;
  }
  // 解析符号到标准 code：本地池精确/名称 -> 裸代码补全 -> 远端词表。回调 cb(code|null)
  function resolveCode(sym, cb) {
    var s = String(sym || '').trim().toLowerCase();
    if (!s) return cb(null);
    var keys = Object.keys(state.quotes);
    var hit = keys.filter(function (c) { return c === s || c.slice(2).toLowerCase() === s; })[0]
      || keys.filter(function (c) { return (state.quotes[c].name || '').toLowerCase() === s; })[0]
      || keys.filter(function (c) { return (state.quotes[c].name || '').toLowerCase().indexOf(s) === 0; })[0];
    if (hit) return cb(hit);
    var norm = normalizeBareCode(s);
    if (norm && state.quotes[norm]) return cb(norm);
    // 已带明确市场前缀的规范代码（如 sz000651 / hk00981 / usTSLA）：直接采用，无需词表二次确认
    if (/^(sh|sz|bj|hk|us)\d{5,6}$/.test(norm) || /^us[a-z][a-z0-9]*$/.test(norm)) return cb(norm);
    QT_API.search(s, function (err, items) {
      items = items || [];
      var bare = s.replace(/^(sh|sz|bj|hk|us)/, '');
      var exact = items.filter(function (it) {
        return it.code === norm || it.code.slice(2).toLowerCase() === bare;
      })[0];
      cb(exact ? exact.code : (items[0] ? items[0].code : (norm || null)));
    });
  }
  // 按需把 code 的行情/K线/新闻补齐到 state（独立实现，不改动现有 fetch 流程），完成回调 cb(code)
  function ensureRemote(code, cb) {
    var tasks = [];
    // 行情总是拉一次：CLI 查询一律取实时快照，避免本地 seed 的旧价格（如 11-30）误导。
    tasks.push(function (next) {
      QT_API.quotes([code], function (err, res) {
        if (!err && res) applySnapshotText(res.text);
        next();
      });
    });
    if (!(state.klines[code] || []).length) {
      tasks.push(function (next) {
        var cands = klineCandidates(code), i = 0;
        function attempt() {
          if (i >= cands.length) return next();
          var api = cands[i++];
          QT_API.kline(api + ',day,,,180,qfq', function (err, j) {
            if (err) return attempt();
            var d = (j.data || {})[api] || {}, rows = d.qfqday || d.day || [];
            if (rows.length < 5) return attempt();
            state.klines[code] = rows.map(function (r) {
              return { date: r[0], open: num(r[1]), close: num(r[2]), high: num(r[3]), low: num(r[4]), volume: num(r[5]) };
            });
            next();
          });
        }
        attempt();
      });
    }
    if (!(state.news[code] || []).length) {
      tasks.push(function (next) {
        QT_API.news(code, function (err, items) {
          if (!err && items && items.length) state.news[code] = items;
          next();
        });
      });
    }
    (function run(i) { if (i >= tasks.length) return cb(code); tasks[i](function () { run(i + 1); }); })(0);
  }

  window.QTApp = {
    api: QT_API,
    feed: function () { return Object.assign({}, feed); },
    indicator: function () { return state.indicator; },
    select: select,
    resolveCode: resolveCode,
    ensureRemote: ensureRemote,
    addAndSelect: addAndSelect,
    previewStock: previewStock,
    currentCode: function () { return state.code; },
    hoverCode: function () { return hoverCode; },
    quotes: function () { return state.quotes; },
    watchlist: function () { return state.watchlist.slice(); },
    news: function (code) { return state.news[code || state.code] || []; },
    klines: function (code) { return state.klines[code || state.code] || []; },
    colors: colors,
    fmt: fmt,
    redraw: draw,
    renderHead: renderHead
  };
  // 笔记窗口关闭自动保存后刷新 K 线左上角笔记本图标与左侧自选股笔记标记状态
  window.addEventListener('qt:notes-changed', function () { renderHead(); renderWatchlist(); });
})();
