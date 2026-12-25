(function () {
  'use strict';

  var $ = function (id) { return document.getElementById(id); };
  var QT = window.QTApp || {};
  var APP = QT.quotes ? QT.quotes() : (window.QT_SEED || {}).quotes || {};
  var FUND = window.QT_FUND || {};
  var HEAT = { market: 'a', data: [], rects: [], hover: -1, token: 0 };
  // 新浪三市场 JSONP（script 标签加载，绕开浏览器 CORS；东财 push2 在浏览器侧被 CORS 拦截）
  var HEAT_SRC = {
    a: { gb: '_QT_HA', url: 'https://vip.stock.finance.sina.com.cn/quotes_service/api/jsonp.php/var%20_QT_HA=/Market_Center.getHQNodeData?page=1&num=120&sort=mktcap&asc=0&node=hs_a' },
    hk: { gb: '_QT_HK', url: 'https://vip.stock.finance.sina.com.cn/quotes_service/api/jsonp.php/var%20_QT_HK=/Market_Center.getHKStockData?page=1&num=120&sort=amount&asc=0&node=qbgg_hk' },
    us: { gb: '_QT_US', url: 'https://stock.finance.sina.com.cn/usstock/api/jsonp.php/var%20_QT_US=/US_CategoryService.getList?page=1&num=120&sort=mktcap&asc=0&CategoryType=0' }
  };
  var HEAT_LABEL = { a: QTT('中国A股'), hk: QTT('港股'), us: QTT('美股') };
  // 通用 JSONP 加载器：script 标签不受 CORS 限制，全局变量由接口返回语句赋值
  var jsonpSeq = 0;
  function jsonpLoad(url, globalName) {
    return new Promise(function (resolve, reject) {
      var g = globalName + '_' + (++jsonpSeq);
      var s = document.createElement('script');
      var timer = setTimeout(function () { cleanup(); reject(new Error('timeout')); }, 10000);
      function cleanup() { clearTimeout(timer); try { delete window[g]; } catch (e) { window[g] = undefined; } if (s.parentNode) s.parentNode.removeChild(s); }
      window[g] = undefined;
      // 接口把路径中的 var 名原样回显，改写 URL 里的变量名即可让返回值写入独立全局
      var realUrl = url.replace(globalName + '=', g + '=');
      s.onload = function () { var v = window[g]; cleanup(); resolve(v); };
      s.onerror = function () { cleanup(); reject(new Error('network')); };
      s.src = realUrl;
      document.head.appendChild(s);
    });
  }

  function css(name) { return getComputedStyle(document.body).getPropertyValue(name).trim(); }
  function num(v) { var n = Number(v); return isFinite(n) ? n : 0; }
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
    if (a >= 1e12) return (v / 1e12).toFixed(2) + '万亿';
    if (a >= 1e8) return (v / 1e8).toFixed(2) + '亿';
    if (a >= 1e4) return (v / 1e4).toFixed(2) + '万';
    return String(Math.round(v));
  }
  function cls(v) { return v > 0 ? 'up' : v < 0 ? 'down' : 'flat'; }

  /* ---------- 浮动窗口管理器（模拟原生 App 窗口） ---------- */
  var zTop = 30, cascade = 0, WIN_DEFAULTS = {
    heatmap: { w: 880, h: 560 },
    cli: { w: 720, h: 500 },
    fund: { w: 800, h: 620 },
    news: { w: 920, h: 660 },
    help: { w: 700, h: 660 },
    notes: { w: 620, h: 480 }
  };
  var WIN_TITLE = { heatmap: QTT('市场热力图'), cli: 'QuoteTerminal CLI', fund: QTT('个股基本面'), news: QTT('新闻阅读'), help: QTT('操作说明 · 键盘与鼠标'), notes: QTT('个股笔记') };

  /* ---------- 自选股纯文本笔记（localStorage，关闭窗口自动保存） ---------- */
  var LS_NOTES = 'qt.web.notes';
  var NOTES = { target: null };
  function loadNotes() {
    try { return JSON.parse(localStorage.getItem(LS_NOTES) || '{}') || {}; }
    catch (e) { return {}; }
  }
  function saveNotes(map) {
    try { localStorage.setItem(LS_NOTES, JSON.stringify(map)); } catch (e) {}
  }
  function noteText(code) { return loadNotes()[code] || ''; }
  function hasNote(code) { return String(noteText(code) || '').trim().length > 0; }
  function commitNotes() {
    if (!NOTES.target) return;
    var code = NOTES.target.code;
    var val = $('notesText').value || '';
    var map = loadNotes();
    if (val.trim()) map[code] = val;
    else delete map[code];
    saveNotes(map);
    window.dispatchEvent(new CustomEvent('qt:notes-changed', { detail: { code: code } }));
  }
  function openNotes(code, name) {
    if (!code) return;
    NOTES.target = { code: code, name: name || code };
    var text = noteText(code);
    $('notesTitle').textContent = QTT('笔记 · ') + (name || code) + ' (' + code + ')';
    $('notesText').value = text;
    $('notesMeta').textContent = text.trim()
      ? QTT('已有笔记 · 关闭窗口自动保存 · 清空内容后关闭即删除（保存在当前浏览器）')
      : QTT('新建笔记 · 关闭窗口自动保存 · 清空内容后关闭即删除（保存在当前浏览器）');
    openWindow('notes', $('notesTitle').textContent);
    setTimeout(function () { $('notesText').focus(); }, 30);
  }

  function winEl(name) { return $('win' + name.charAt(0).toUpperCase() + name.slice(1)); }
  function openWindow(name, title) {
    var w = winEl(name), d = WIN_DEFAULTS[name];
    if (!w) return;
    if (title) w.querySelector('.os-title').textContent = title;
    var vw = window.innerWidth, vh = window.innerHeight;
    var ww = Math.min(d.w, vw - 32), wh = Math.min(d.h, vh - 80);
    var off = (cascade++ % 6) * 26;
    var x = Math.max(12, Math.min(vw - ww - 12, Math.round((vw - ww) / 2) - 60 + off));
    var y = Math.max(52, Math.min(vh - wh - 12, 76 + off));
    w.style.width = ww + 'px'; w.style.height = wh + 'px';
    w.style.left = x + 'px'; w.style.top = y + 'px';
    w.classList.remove('hidden', 'minimized');
    w.style.zIndex = ++zTop;
    if (name === 'heatmap') { setTimeout(function () { layoutHeat(); drawHeat(); }, 30); if (!HEAT.data.length) loadHeat(); }
    if (name === 'cli') setTimeout(function () { $('cliInput').focus(); }, 30);
  }
  function closeWindow(name) {
    if (name === 'notes') commitNotes();
    var w = winEl(name); if (w) w.classList.add('hidden');
  }
  function focusWindow(w) { w.style.zIndex = ++zTop; }
  function anyOpen() { return !!document.querySelector('.os-window:not(.hidden)'); }
  function closeTopWindow() {
    var wins = Array.prototype.slice.call(document.querySelectorAll('.os-window:not(.hidden)'));
    if (!wins.length) return false;
    wins.sort(function (a, b) { return (+a.style.zIndex || 0) - (+b.style.zIndex || 0); });
    closeWindow(wins[wins.length - 1].dataset.win);
    return true;
  }
  // 标题栏拖动 + 点击置顶
  Array.prototype.forEach.call(document.querySelectorAll('.os-window'), function (w) {
    w.addEventListener('mousedown', function () { focusWindow(w); });
    var bar = w.querySelector('.os-titlebar');
    bar.addEventListener('mousedown', function (e) {
      if (e.target.classList.contains('os-dot')) return;
      if (w.classList.contains('maximized')) return;
      var r = w.getBoundingClientRect(), dx = e.clientX - r.left, dy = e.clientY - r.top;
      function move(ev) {
        w.style.left = Math.max(0, Math.min(window.innerWidth - 60, ev.clientX - dx)) + 'px';
        w.style.top = Math.max(0, Math.min(window.innerHeight - 32, ev.clientY - dy)) + 'px';
      }
      function up() { document.removeEventListener('mousemove', move); document.removeEventListener('mouseup', up); }
      document.addEventListener('mousemove', move); document.addEventListener('mouseup', up);
    });
    w.querySelectorAll('.os-dot').forEach(function (dot) {
      dot.addEventListener('click', function (e) {
        e.stopPropagation();
        var act = dot.dataset.act;
        if (act === 'close') closeWindow(w.dataset.win);
        else if (act === 'min') w.classList.toggle('minimized');
        else if (act === 'max') {
          w.classList.toggle('maximized');
          if (w.classList.contains('maximized')) {
            w._restore = { left: w.style.left, top: w.style.top, width: w.style.width, height: w.style.height };
            w.style.left = '12px'; w.style.top = '52px';
            w.style.width = (window.innerWidth - 24) + 'px'; w.style.height = (window.innerHeight - 64) + 'px';
          } else if (w._restore) {
            w.style.left = w._restore.left; w.style.top = w._restore.top;
            w.style.width = w._restore.width; w.style.height = w._restore.height;
          }
          if (w.dataset.win === 'heatmap') setTimeout(drawHeat, 30);
        }
      });
    });
  });
  $('heatBtn').addEventListener('click', function () { openWindow('heatmap'); });
  $('cliBtn').addEventListener('click', function () { openWindow('cli'); });
  $('helpBtn').addEventListener('click', function () { openWindow('help'); });
  document.addEventListener('keydown', function (e) {
    if (/INPUT|TEXTAREA/.test((e.target.tagName || ''))) {
      if (e.key === 'Escape') { e.target.blur(); closeTopWindow(); }
      return;
    }
    if (e.key === 'Escape') { closeTopWindow(); return; }
    if (e.ctrlKey || e.metaKey || e.altKey) return;
    if (e.key === 't' || e.key === 'T') { openWindow('cli'); }
    if (e.key === 'm' || e.key === 'M') { openWindow('heatmap'); }
    if (e.key === 'n' || e.key === 'N') { openNewsForCurrent(); }
    if (e.key === 's' || e.key === 'S') { openFund(); }
    if (e.key === ' ') { e.preventDefault(); openFund(); }
    if (e.key === 'r' || e.key === 'R') { if ($('refreshBtn')) $('refreshBtn').click(); }
    if (e.key === '=' || e.key === '+') { if ($('addBtn')) $('addBtn').click(); }
    if (e.key === '?' || (e.key === '/' && e.shiftKey)) { openWindow('help'); }
  });
  // N 键：打开当前个股的第一条新闻（等价于点击相关新闻列表首项）
  function openNewsForCurrent() {
    var code = QT.currentCode ? QT.currentCode() : null;
    var list = QT.news ? QT.news(code) : [];
    if (!list.length || !window.QTWindows || !window.QTWindows.openNews) return;
    window.QTWindows.openNews(list[0]);
  }
  function showNewsFallback(n) {
    var fb = $('newsFallback');
    fb.innerHTML = '';
    var t = document.createElement('div'); t.className = 'nf-title'; t.textContent = n.title || '';
    var m = document.createElement('div'); m.className = 'nf-meta'; m.textContent = (n.time || '') + (n.src ? QTT(' · 来源：') + n.src : '');
    var note = document.createElement('div'); note.className = 'nf-note';
    note.textContent = n.note || QTT('原文页面限制在窗口内直接显示。下面按钮可在浏览器中打开完整原文（新标签页）。');
    var btn = document.createElement('a'); btn.className = 'nf-open'; btn.href = n.url || '#';
    btn.target = '_blank'; btn.rel = 'noopener noreferrer'; btn.textContent = n.btnText || QTT('在浏览器中阅读原文 ↗');
    fb.appendChild(t); fb.appendChild(m); fb.appendChild(note); fb.appendChild(btn);
    $('newsFrame').classList.add('hidden');
    fb.classList.remove('hidden');
  }
  // 新闻原文都是同一 SPA 页面、仅 hash 不同（#/index?id=xxx）。
  // 浏览器对只改 hash 的 iframe.src 不会重新加载文档，导致切换新闻后内容停留在第一篇。
  // 注入一个随机 query（放在 hash 之前）强制完整重新导航；原始 url 仍给用户「浏览器打开」。
  function bustUrl(url) {
    if (!url) return 'about:blank';
    try {
      var u = new URL(url, location.href);
      u.searchParams.set('_qt', Date.now().toString(36) + Math.random().toString(36).slice(2, 6));
      return u.href;
    } catch (err) {
      return url + (url.indexOf('?') >= 0 ? '&' : '?') + '_qt=' + Date.now();
    }
  }
  var newsToken = 0;
  window.QTWindows = { open: openWindow, close: closeWindow, openFund: openFund, openNotes: openNotes,
    notes: { read: noteText, has: hasNote, save: function (code, text) { var m = loadNotes(); if (String(text || '').trim()) m[code] = text; else delete m[code]; saveNotes(m); window.dispatchEvent(new CustomEvent('qt:notes-changed', { detail: { code: code } })); } },
    openNews: function (n) {
    var token = ++newsToken;
    openWindow('news', QTT('新闻阅读 · ') + (n.src || ''));
    var head = $('newsReaderHead');
    head.innerHTML = '<div class="nr-title"></div><div class="nr-meta"></div>';
    head.querySelector('.nr-title').textContent = n.title || '';
    head.querySelector('.nr-meta').textContent = (n.time || '') + (n.src ? ' · ' + n.src : '');
    $('newsOpenLink').href = n.url || '#';
    var frame = $('newsFrame');
    $('newsFallback').classList.add('hidden');
    frame.classList.remove('hidden');
    var settled = false;
    frame.onload = function () {
      if (token !== newsToken) return;
      settled = true; $('newsFallback').classList.add('hidden'); frame.classList.remove('hidden');
    };
    frame.onerror = function () { if (token !== newsToken) return; settled = true; showNewsFallback(n); };
    frame.src = bustUrl(n.url);
    setTimeout(function () { if (token === newsToken && !settled) showNewsFallback(n); }, 9000);
  }, openExternal: function (title, src, url, note) {
    // MSN / stockanalysis 均设置 frame-ancestors 拒绝被 iframe 内嵌，
    // 直接走降级卡片（与新闻窗口同一套浮窗与交互），无需白等 iframe 超时。
    openWindow('news', title);
    var head = $('newsReaderHead');
    head.innerHTML = '<div class="nr-title"></div><div class="nr-meta"></div>';
    head.querySelector('.nr-title').textContent = title;
    head.querySelector('.nr-meta').textContent = src || '';
    $('newsOpenLink').href = url || '#';
    showNewsFallback({
      title: title, src: src, url: url,
      note: note || QTT('该站点限制在窗口内直接显示。点击下方按钮即可在系统浏览器中打开完整页面（新标签页）。'),
      btnText: QTT('在浏览器中打开 ↗')
    });
  } };

  /* ---------- 热力图：东财 treemap ---------- */
  function resolveColor(name) {
    var probe = document.createElement('span');
    probe.style.color = 'var(' + name + ')';
    probe.style.display = 'none';
    document.body.appendChild(probe);
    var value = getComputedStyle(probe).color;
    probe.remove();
    return value;
  }
  function heatColor(pct, bgRaw) {
    function rgb(nameOrValue) {
      var s = nameOrValue.charAt(0) === 'v' ? resolveColor(nameOrValue.slice(4, -1)) : nameOrValue;
      var m = s.match(/\d+/g);
      return m && m.length >= 3 ? [+m[0], +m[1], +m[2]] : [200, 90, 90];
    }
    var base = rgb(bgRaw), fg = rgb(pct >= 0 ? 'var(--up)' : 'var(--down)');
    var t = Math.min(1, Math.abs(pct) / 5);
    t = 0.3 + t * 0.7;
    var out = base.map(function (b, i) { return Math.round(b * (1 - t) + fg[i] * t); });
    return 'rgb(' + out.join(',') + ')';
  }
  function treemap(items, x, y, w, h, out) {
    if (!items.length || w <= 0 || h <= 0) return;
    var total = items.reduce(function (s, d) { return s + Math.max(1, d.cap); }, 0);
    var half = 0, acc = 0;
    for (var i = 0; i < items.length; i++) {
      acc += Math.max(1, items[i].cap);
      if (acc >= total / 2) { half = i + 1; break; }
    }
    half = Math.max(1, Math.min(items.length - 1, half));
    var a = items.slice(0, half), b = items.slice(half);
    var wa = total ? a.reduce(function (s, d) { return s + Math.max(1, d.cap); }, 0) / total : 0.5;
    if (w >= h) {
      var w1 = w * wa;
      if (a.length === 1) out.push(Object.assign({}, a[0], { x: x, y: y, w: w1, h: h }));
      else treemap(a, x, y, w1, h, out);
      if (b.length === 1) out.push(Object.assign({}, b[0], { x: x + w1, y: y, w: w - w1, h: h }));
      else treemap(b, x + w1, y, w - w1, h, out);
    } else {
      var h1 = h * wa;
      if (a.length === 1) out.push(Object.assign({}, a[0], { x: x, y: y, w: w, h: h1 }));
      else treemap(a, x, y, w, h1, out);
      if (b.length === 1) out.push(Object.assign({}, b[0], { x: x, y: y + h1, w: w, h: h - h1 }));
      else treemap(b, x, y + h1, w, h - h1, out);
    }
  }
  function drawHeat() {
    var cvs = $('heatCanvas'), r = cvs.getBoundingClientRect();
    if (!r.width || !r.height) return;
    var dpr = window.devicePixelRatio || 1;
    cvs.width = Math.round(r.width * dpr); cvs.height = Math.round(r.height * dpr);
    var g = cvs.getContext('2d');
    g.setTransform(dpr, 0, 0, dpr, 0, 0);
    var bg = resolveColor('--panel');
    g.fillStyle = bg; g.fillRect(0, 0, r.width, r.height);
    if (!HEAT.rects.length) {
      g.fillStyle = css('--muted'); g.font = '12px sans-serif'; g.textAlign = 'center';
      g.fillText(QTT('暂无热力图数据'), r.width / 2, r.height / 2); return;
    }
    var fg = css('--text');
    HEAT.rects.forEach(function (t, i) {
      g.fillStyle = heatColor(t.pct, bg);
      g.fillRect(t.x + 1, t.y + 1, Math.max(0, t.w - 2), Math.max(0, t.h - 2));
      if (i === HEAT.hover) {
        g.strokeStyle = css('--accent'); g.lineWidth = 2;
        g.strokeRect(t.x + 1, t.y + 1, Math.max(0, t.w - 2), Math.max(0, t.h - 2));
      }
      if (t.w < 34 || t.h < 18) return;
      g.fillStyle = fg;
      g.textAlign = 'center'; g.textBaseline = 'middle';
      var fs = Math.max(10, Math.min(14, Math.floor(Math.min(t.w / 7, t.h / 3))));
      g.font = fs + 'px -apple-system, "PingFang SC", sans-serif';
      var cy = t.y + t.h / 2;
      if (t.h > 46) {
        var nm = t.name || t.code;
        g.fillText(nm.length > 7 ? nm.slice(0, 6) + '…' : nm, t.x + t.w / 2, cy - fs * 0.6);
        g.fillText(t.code, t.x + t.w / 2, cy + fs * 0.4);
        g.fillText((t.pct > 0 ? '+' : '') + fmt(t.pct) + '%', t.x + t.w / 2, cy + fs * 1.4);
      } else if (t.h > 26) {
        g.fillText((t.name || t.code).slice(0, 5), t.x + t.w / 2, cy - fs * 0.35);
        g.fillText((t.pct > 0 ? '+' : '') + fmt(t.pct) + '%', t.x + t.w / 2, cy + fs * 0.55);
      } else {
        g.fillText((t.pct > 0 ? '+' : '') + fmt(t.pct) + '%', t.x + t.w / 2, cy);
      }
    });
  }
  function heatFallback(m) {
    var rows = [];
    Object.keys(APP).forEach(function (c) {
      var q = APP[c] || {};
      var pref = c.slice(0, 2);
      var want = m === 'a' ? (pref === 'sh' && !/^sh(000|510|513|515|518)/.test(c) || pref === 'sz' && !/^sz(399|15)/.test(c))
        : m === 'hk' ? pref === 'hk' : pref === 'us';
      if (want && q.market_cap > 0 && q.market_cap < 1e7) {
        rows.push({ code: c, name: q.name || c, pct: num(q.change_percent), cap: Math.sqrt(num(q.market_cap)), sector: '' });
      }
    });
    HEAT.data = rows.slice(0, 120);
    $('heatStatus').textContent = HEAT_LABEL[m] + ' · ' + HEAT.data.length + QTT(' 只 · 本地快照（接口不可用）');
    layoutHeat(); drawHeat();
  }
  function loadHeat(force) {
    var m = HEAT.market;
    var src = HEAT_SRC[m];
    var token = ++HEAT.token;
    $('heatStatus').textContent = QTT('正在加载 ') + HEAT_LABEL[m] + '…';
    jsonpLoad(src.url, src.gb).then(function (data) {
      if (token !== HEAT.token) return;
      var rows = [];
      if (m === 'us') {
        var list = (data && data.data) || [];
        rows = list.map(function (d) {
          return { code: 'us' + d.symbol, name: d.cname || d.name || d.symbol,
            pct: num(d.chg), cap: num(d.mktcap), sector: d.category || '' };
        });
      } else {
        (data || []).forEach(function (d) {
          // A股: symbol 已是 sh/sz 前缀；港股: 5 位纯数字，需补 hk 前缀
          var sym = String(d.symbol || '');
          var code = m === 'hk' ? 'hk' + sym : sym;
          if (m === 'a' && !/^(sh|sz|bj)/.test(code)) return;
          rows.push({ code: code, name: d.name || code, pct: num(d.changepercent),
            cap: num(m === 'hk' ? d.market_value : d.mktcap), sector: '' });
        });
      }
      if (!rows.length) throw new Error('empty');
      // 按市值排序后取前 120 只（新浪返回已排序，这里再保险一次）
      rows.sort(function (a, b) { return b.cap - a.cap; });
      HEAT.data = rows.slice(0, 120);
      $('heatStatus').textContent = HEAT_LABEL[m] + ' · ' + HEAT.data.length + QTT(' 只 · 市值比例 · 实时');
      layoutHeat(); drawHeat();
    }).catch(function () {
      if (token !== HEAT.token) return;
      heatFallback(m);
    });
  }
  function layoutHeat() {
    var cvs = $('heatCanvas'), r = cvs.getBoundingClientRect();
    HEAT.rects = [];
    treemap(HEAT.data.slice(0, 200), 0, 0, Math.max(1, r.width), Math.max(1, r.height), HEAT.rects);
    HEAT.hover = -1;
  }
  $('heatMarkets').addEventListener('click', function (e) {
    if (!e.target.dataset || !e.target.dataset.m) return;
    HEAT.market = e.target.dataset.m;
    Array.prototype.forEach.call($('heatMarkets').children, function (b) { b.classList.toggle('on', b === e.target); });
    HEAT.data = []; loadHeat();
  });
  $('heatRefresh').addEventListener('click', function () { loadHeat(true); });
  // 命中测试抽成函数，鼠标与触摸共用；返回落在的矩形下标
  function heatHit(clientX, clientY) {
    var r = $('heatCanvas').getBoundingClientRect();
    var x = clientX - r.left, y = clientY - r.top;
    for (var i = 0; i < HEAT.rects.length; i++) {
      var t = HEAT.rects[i];
      if (x >= t.x && x <= t.x + t.w && y >= t.y && y <= t.y + t.h) return i;
    }
    return -1;
  }
  function heatHover(clientX, clientY) {
    var r = $('heatCanvas').getBoundingClientRect();
    var idx = heatHit(clientX, clientY);
    if (idx !== HEAT.hover) { HEAT.hover = idx; drawHeat(); }
    var tip = $('heatTip');
    if (idx < 0) { tip.classList.add('hidden'); return; }
    var t = HEAT.rects[idx];
    tip.innerHTML = '<b>' + (t.name || t.code) + '</b> · ' + t.code + QTT('<br>涨跌 <span class="') + cls(t.pct) + '">' +
      (t.pct > 0 ? '+' : '') + fmt(t.pct) + QTT('%</span><br>市值 ') + compact(t.cap) + (t.sector ? QTT('<br>行业 ') + t.sector : '');
    tip.classList.remove('hidden');
    tip.style.left = Math.min(clientX - r.left + 12, r.width - 160) + 'px';
    tip.style.top = Math.min(clientY - r.top + 12, r.height - 76) + 'px';
  }
  function heatSelect() {
    if (HEAT.hover < 0) return;
    var t = HEAT.rects[HEAT.hover];
    var code = t.code;
    // 数据已带市场前缀（sh/sz/hk/us）时直接使用；裸代码时才补全
    if (!/^(sh|sz|bj|hk|us)/.test(code)) {
      if (/^\d{6}$/.test(code)) code = (/^[6]/.test(code) ? 'sh' : /^[048]/.test(code) ? 'bj' : 'sz') + code;
      else if (/^\d{5}$/.test(code)) code = 'hk' + code;
      else code = 'us' + code;
    }
    // 仅切换查看（K线/新闻/行情头跟随），不加入自选列表；previewStock 不可用时退回 select
    if (QT.previewStock) QT.previewStock(code);
    else if (QT.select) QT.select(code);
    closeWindow('heatmap');
  }
  $('heatCanvas').addEventListener('mousemove', function (e) { heatHover(e.clientX, e.clientY); });
  $('heatCanvas').addEventListener('mouseleave', function () { HEAT.hover = -1; $('heatTip').classList.add('hidden'); drawHeat(); });
  $('heatCanvas').addEventListener('click', heatSelect);
  // 触摸：touchstart/touchmove 更新命中高亮与提示；选择交给浏览器在 touchend 后合成的 click，
  // 避免 touchend 里手动选择 + 合成 click 造成重复触发。
  if (window.QTDevice && window.QTDevice.isTouch) {
    var heatTipTimer = null;
    $('heatCanvas').addEventListener('touchstart', function (e) {
      if (!e.touches.length) return;
      heatHover(e.touches[0].clientX, e.touches[0].clientY);
      if (heatTipTimer) clearTimeout(heatTipTimer);
    }, { passive: true });
    $('heatCanvas').addEventListener('touchmove', function (e) {
      if (!e.touches.length) return;
      heatHover(e.touches[0].clientX, e.touches[0].clientY); // 滑动时预览，抬手位置即选中块
    }, { passive: true });
    $('heatCanvas').addEventListener('touchend', function () {
      if (heatTipTimer) clearTimeout(heatTipTimer);
      heatTipTimer = setTimeout(function () { $('heatTip').classList.add('hidden'); }, 1400);
    }, { passive: true });
  }
  if (window.ResizeObserver) new ResizeObserver(function () { if (!winEl('heatmap').classList.contains('hidden')) drawHeat(); }).observe($('heatStage'));

  /* ---------- CLI ---------- */
  var HISTORY = [], HPOS = 0;
  function out(text, klass) {
    var d = document.createElement('div');
    d.className = 'cli-line' + (klass ? ' ' + klass : '');
    d.textContent = text;
    $('cliOutput').appendChild(d);
    $('cliOutput').scrollTop = $('cliOutput').scrollHeight;
  }
  function resolve(sym) {
    if (!sym) return null;
    var s = sym.trim().toLowerCase();
    var keys = Object.keys(APP);
    var hit = keys.filter(function (c) { return c === s || c.slice(2).toLowerCase() === s; })[0];
    if (hit) return hit;
    hit = keys.filter(function (c) { return (APP[c].name || '').toLowerCase() === s; })[0];
    if (hit) return hit;
    hit = keys.filter(function (c) { return (APP[c].name || '').toLowerCase().indexOf(s) === 0; })[0];
    return hit || null;
  }
  // 命令别名表（对齐 Mac 版 CliParser.aliases）
  var CLI_ALIASES = {
    'q':'q','quote':'q', 'val':'val','valuation':'val',
    'fa':'fa','fund':'fa','fundamentals':'fa',
    'ro':'ro','roe':'ro', 'roce':'roce','roic':'roce',
    'mc':'mc','cap':'mc','marketcap':'mc', 'pe':'pe',
    'hold':'hold','holder':'hold','holders':'hold','shareholders':'hold',
    'inst':'inst','institution':'inst','institutions':'inst',
    'news':'news','n':'news', 'kline':'kline','k':'kline',
    'ta':'ta','tech':'ta', 'watch':'watch','w':'watch','list':'watch',
    'help':'help','?':'help','h':'help', 'clear':'clear','cls':'clear',
    'log':'log','logs':'log'
  };
  var FUND_CMDS = { val:1, fa:1, ro:1, roce:1, hold:1, inst:1 }; // 只读基本面缓存，无需网络补数
  // K线周期聚合（day/week/month）
  function cliAggregate(bars, period) {
    if (!period || period === 'day') return bars.slice();
    function key(d) {
      if (period === 'week') {
        var dt = new Date(d + 'T00:00:00'); var day = dt.getDay();
        dt.setDate(dt.getDate() + ((day === 0 ? -6 : 1) - day));
        return dt.toISOString().slice(0, 10);
      }
      if (period === 'month') return d.slice(0, 7);
      return d;
    }
    var res = [], cur = null;
    bars.forEach(function (b) {
      var k = key(b.date);
      if (!cur || cur.key !== k) {
        cur = { key:k, date:b.date, open:b.open, high:b.high, low:b.low, close:b.close, volume:b.volume };
        res.push(cur);
      } else {
        cur.high = Math.max(cur.high, b.high); cur.low = Math.min(cur.low, b.low);
        cur.close = b.close; cur.volume += b.volume;
      }
    });
    return res;
  }
  // 技术指标本地计算：MA / MACD / KDJ / RSI
  function cliMA(bars, n, i) {
    if (i < n - 1) return null;
    var s = 0; for (var j = i - n + 1; j <= i; j++) s += bars[j].close;
    return s / n;
  }
  function cliEMA(vals, n) {
    var out = [], k = 2 / (n + 1);
    vals.forEach(function (v, i) { out.push(i ? (v * k + out[i - 1] * (1 - k)) : v); });
    return out;
  }
  function cliTA(bars) {
    var n = bars.length; if (!n) return null;
    var closes = bars.map(function (b) { return b.close; }), i = n - 1;
    var r = { ma5: cliMA(bars,5,i), ma10: cliMA(bars,10,i), ma20: cliMA(bars,20,i) };
    var e12 = cliEMA(closes,12), e26 = cliEMA(closes,26);
    var dif = closes.map(function (_, k) { return e12[k] - e26[k]; });
    var dea = cliEMA(dif,9);
    r.dif = dif[i]; r.dea = dea[i]; r.macd = 2 * (dif[i] - dea[i]);
    var K = 50, D = 50, start = Math.max(0, i - 40);
    for (var t = start; t <= i; t++) {
      var hh = -Infinity, ll = Infinity;
      for (var u = Math.max(0, t - 8); u <= t; u++) { hh = Math.max(hh, bars[u].high); ll = Math.min(ll, bars[u].low); }
      var rv = hh > ll ? (closes[t] - ll) / (hh - ll) * 100 : 50;
      K = (2 * K + rv) / 3; D = (2 * D + K) / 3;
    }
    r.k = K; r.d = D; r.j = 3 * K - 2 * D;
    var p = 14, gains = 0, losses = 0;
    for (var w = Math.max(1, i - p + 1); w <= i; w++) {
      var ch = closes[w] - closes[w - 1];
      if (ch > 0) gains += ch; else losses -= ch;
    }
    var ag = gains / p, al = losses / p;
    r.rsi = al === 0 ? 100 : 100 - 100 / (1 + ag / al);
    r.close = closes[i];
    return r;
  }
  // FUND 字段取值
  function fundField(code, id) {
    var f = FUND[code]; if (!f) return null;
    var it = (f.fields || []).filter(function (x) { return x.i === id; })[0];
    return it ? it.v : null;
  }
  function fundMiss(code) {
    out(QTT('本地基本面缓存暂无 ') + code + QTT('，可点右上角「基本面」窗口查看可用标的（当前缓存 ') + Object.keys(FUND).length + QTT(' 只）。'), 'muted');
  }
  // 基本面命令通用渲染（数据源可为本地 FUND 缓存或后端实时抓取，结构一致）
  function renderFundOutput(cmd, code, nm, f, topOnly) {
    function lineOf(id) { return (f.fields || []).filter(function (x) { return x.i === id; })[0]; }
    function emit(ids) {
      ids.forEach(function (id) { var it = lineOf(id); if (it) out('  ' + (it.c || id) + ': ' + it.v); });
    }
    var stamp = f.at ? (QTT('  [缓存时间] ') + new Date(f.at * 1000).toLocaleString('zh-CN')) : null;
    if (cmd === 'val') {
      out(nm + QTT(' 估值总览 · 来源 ') + f.src, 'muted');
      emit(['marketcap','enterpriseValue','pe','peForward','ps','pb','pegRatio','evEbitda','evSales']);
    } else if (cmd === 'fa') {
      out(nm + QTT(' 基本面摘要 · 来源 ') + f.src, 'muted');
      emit(['marketcap','pe','pb','roe','roce','fcf','dividendYield']);
    } else if (cmd === 'ro') {
      var ro = lineOf('roe');
      out(nm + QTT(' ROE（净资产收益率）') + (ro ? '：' + ro.v : QTT('：暂无该字段')));
      var roa = lineOf('roa'), roic = lineOf('roic');
      if (roa) out('  ' + (roa.c || 'ROA') + '：' + roa.v);
      if (roic) out('  ' + (roic.c || 'ROIC') + '：' + roic.v);
      if (!ro) out(QTT('  [提示] 数据源无推导值，可稍后用「基本面」窗口更新。'), 'muted');
      stamp = null;
    } else if (cmd === 'roce') {
      var rc = lineOf('roce') || lineOf('roic');
      out(nm + QTT(' ROCE（投入资本回报率）') + (rc ? '：' + rc.v : QTT('：暂无该字段')));
      stamp = null;
    } else if (cmd === 'hold') {
      out(nm + QTT(' 股东结构 · 来源 ') + f.src, 'muted');
      emit(topOnly ? ['sharesInsiders','sharesInstitutions','sharesOutClass']
                   : ['sharesOutClass','sharesout','sharesInsiders','sharesInstitutions','float','sharesgrowthyoy']);
    } else if (cmd === 'inst') {
      out(nm + QTT(' 机构/股东持仓 · 来源 ') + f.src, 'muted');
      emit(['sharesInstitutions','sharesInsiders','sharesout','shortFloat','shortRatio']);
    }
    if (stamp) out(stamp, 'muted');
  }
  // 基本面命令：本地缓存命中直接渲染；未命中走后端代理实时抓取，支持任意池外股票
  function fetchFundRender(cmd, code, nm, topOnly) {
    var f = FUND[code];
    if (f && (f.fields || []).length) return renderFundOutput(cmd, code, nm, f, topOnly);
    out(QTT('  ↳ 正在抓取 ') + code + QTT(' 的基本面数据…'), 'muted');
    QT.api.fundamentals(code, function (err, j) {
      if (err || !j || !j.data || !(j.data.fields || []).length) {
        var msg = String((err && err.message) || '');
        out(QTT('  未能获取 ') + code + QTT(' 的基本面') + (/403|forbidden/i.test(msg) ? QTT('（数据源暂不可达）') : '') + '。', 'muted');
        out(QTT('  提示：可点顶部「基本面」窗口查看，或稍后重试（本地缓存 ') + Object.keys(FUND).length + QTT(' 只可离线查询）。'), 'muted');
        return;
      }
      var d = j.data;
      var label = (d.name && d.name !== code) ? d.name : nm;
      renderFundOutput(cmd, code, label, d, topOnly);
    });
  }
  function cmdHelp() {
    [
      QTT('QuoteTerminal Web CLI · 本地数据 + 浏览器直连行情'),
      '',
      QTT('  q / quote SYM        实时报价（价/涨跌/量/额/PE/市值）'),
      QTT('  val SYM              估值：PE / PB / 市值 / PS / EV'),
      QTT('  fa SYM               基本面摘要（估值/盈利/股息/评级）'),
      QTT('  ro SYM               ROE（净资产收益率）'),
      QTT('  roce SYM             ROCE（投入资本回报率）'),
      QTT('  mc SYM               市值'),
      QTT('  pe SYM [--ttm|--static]   市盈率 / 市净率'),
      QTT('  hold SYM [--top]     股东结构（--top 只看主要股东）'),
      QTT('  inst SYM             机构持仓'),
      QTT('  news SYM             个股新闻'),
      QTT('  kline SYM [--period day|week|month] [--limit N]   K线'),
      QTT('  ta SYM               技术指标 MA / MACD / KDJ / RSI'),
      QTT('  watch                自选股总览'),
      QTT('  log                  数据源诊断'),
      QTT('  help / clear         帮助 / 清屏'),
      '',
      QTT('SYM 可写代码（hk00700 / sh600519 / usAAPL）、裸代码（00700 / 000651 / TSLA）或名称（腾讯 / 格力电器）。'),
      QTT('别名：q=quote val=valuation fa=fund/fundamentals ro=roe roce=roic mc=cap/marketcap hold=shareholders inst=institution ta=tech watch=w/list。'),
      QTT('Tab 键填入最近悬停/当前自选股代码。')
    ].forEach(function (l) { out(l, 'muted'); });
  }
  function runCLI(raw) {
    var line = raw.trim();
    if (!line) return;
    out('QT> ' + line, 'cmd');
    HISTORY.push(line); HPOS = HISTORY.length;
    var parts = line.split(/\s+/);
    var rawCmd = parts.shift().toLowerCase();
    var cmd = CLI_ALIASES[rawCmd] || rawCmd;
    var args = parts.filter(function (a) { return a; });
    // 参数解析：--limit / --period / --ttm / --static / --top
    var limit = 60, period = 'day', peMode = 'auto', topOnly = false, symParts = [];
    for (var ai = 0; ai < args.length; ai++) {
      var a = args[ai];
      if (/^--limit$/i.test(a) && ai + 1 < args.length) { limit = Math.max(1, Math.min(500, parseInt(args[++ai], 10) || 60)); }
      else if (/^--period$/i.test(a) && ai + 1 < args.length) { period = args[++ai].toLowerCase(); }
      else if (/^--ttm$/i.test(a)) { peMode = 'ttm'; }
      else if (/^--static$/i.test(a)) { peMode = 'static'; }
      else if (/^--top$/i.test(a)) { topOnly = true; }
      else if (a.indexOf('--') === 0) { /* 忽略未知开关 */ }
      else symParts.push(a);
    }
    var symArg = symParts.join(' ');

    if (cmd === 'help') return cmdHelp();
    if (cmd === 'clear') { $('cliOutput').innerHTML = ''; return; }
    if (cmd === 'log') return cmdLog();
    if (cmd === 'watch') {
      var wl = QT.watchlist ? QT.watchlist() : [];
      out(QTT('自选股 ') + wl.length + QTT(' 只'), 'muted');
      wl.forEach(function (w) {
        var x = APP[w.code] || {};
        out('  ' + w.code.padEnd(10) + (x.name || w.name || '').padEnd(14) + fmt(x.price).padStart(10) + '  ' + ((x.change_percent > 0 ? '+' : '') + fmt(x.change_percent) + '%').padStart(9), cls(x.change));
      });
      return;
    }
    var SYM_CMDS = ['q','val','fa','ro','roce','mc','pe','hold','inst','news','kline','ta'];
    if (SYM_CMDS.indexOf(cmd) < 0) {
      out(QTT('未知命令：') + rawCmd + QTT('（输入 help 查看可用命令）'), 'muted'); return;
    }
    if (!symArg) { out(QTT('缺少标的：例 ') + rawCmd + ' 00700', 'muted'); return; }

    // 解析标的：本地池 / 裸代码 / 远端词表；再按需补齐行情/K线/新闻，支持非自选、非本地池股票
    function renderForCode(code) {
      if (!code) { out(QTT('未找到标的：') + symArg + QTT('（可写 sh/sz/hk/us 代码、裸代码或名称）'), 'muted'); return; }
      var q = APP[code] || (QT.quotes ? QT.quotes()[code] : null) || {};
      var nm = q.name || code;
      if (cmd === 'q') {
        out(nm + ' (' + code + ')', 'muted');
        out(QTT('  现价 ') + fmt(q.price) + QTT('   涨跌 ') + (q.change > 0 ? '+' : '') + fmt(q.change) + ' / ' + (q.change_percent > 0 ? '+' : '') + fmt(q.change_percent) + '%', cls(q.change));
        out(QTT('  今开 ') + fmt(q.open) + QTT('  最高 ') + fmt(q.high) + QTT('  最低 ') + fmt(q.low) + QTT('  昨收 ') + fmt(q.prev_close), '');
        out(QTT('  成交量 ') + compact(q.volume) + QTT('  成交额 ') + compact(q.amount) + QTT('  时间 ') + (q.time || '—'), 'muted');
        out(QTT('  [来源] 腾讯公开行情接口 · ') + (window.QT_SEED || {}).source, 'muted');
      } else if (cmd === 'kline') {
        var rawBars = (QT.klines && QT.klines(code)) || [];
        var bars = cliAggregate(rawBars, period);
        if (!bars.length) { out(QTT('本地暂无 ') + code + QTT(' 的 K 线数据'), 'muted'); return; }
        var label = period === 'week' ? QTT('周K') : (period === 'month' ? QTT('月K') : QTT('日K'));
        out(nm + QTT(' 最近 ') + Math.min(limit, bars.length) + QTT(' 根') + label + QTT('（前复权）'), 'muted');
        bars.slice(-limit).forEach(function (b) {
          out('  ' + b.date + QTT('  开 ') + fmt(b.open) + QTT('  高 ') + fmt(b.high) + QTT('  低 ') + fmt(b.low) + QTT('  收 ') + fmt(b.close) + QTT('  量 ') + compact(b.volume), cls(b.close - b.open));
        });
        out(QTT('  [来源] 腾讯财经 K 线 · 浏览器拉取缓存'), 'muted');
      } else if (cmd === 'ta') {
        var tb = (QT.klines && QT.klines(code)) || [];
        if (tb.length < 20) { out(QTT('K 线数据不足（需 ≥20 根），暂无法计算技术指标'), 'muted'); return; }
        var t = cliTA(tb);
        out(nm + QTT(' 技术指标 · 基于 ') + tb.length + QTT(' 根日K'), 'muted');
        out('  MA5 ' + fmt(t.ma5) + '   MA10 ' + fmt(t.ma10) + '   MA20 ' + fmt(t.ma20));
        out('  MACD  DIF ' + fmt(t.dif) + '   DEA ' + fmt(t.dea) + QTT('   柱 ') + fmt(t.macd), cls(t.macd));
        out('  KDJ   K ' + fmt(t.k) + '   D ' + fmt(t.d) + '   J ' + fmt(t.j));
        out('  RSI(14) ' + fmt(t.rsi) + QTT('   最新收盘 ') + fmt(t.close));
        out(QTT('  [来源] 浏览器 K 线本地计算（对齐本地 app 指标口径）'), 'muted');
      } else if (cmd === 'news') {
        var ns = (QT.news && QT.news(code)) || [];
        out(nm + QTT(' 相关新闻 ') + ns.length + QTT(' 条'), 'muted');
        ns.slice(0, 8).forEach(function (n) { out('  ' + n.time + '  ' + n.title, ''); });
        if (!ns.length) out(QTT('  暂无新闻'), 'muted');
      } else if (cmd === 'mc') {
        var mcField = fundField(code, 'marketcap');
        out(nm + QTT(' 市值 ') + (mcField || (q.market_cap ? compact(num(q.market_cap) * 1e8) : '—')) + (mcField ? '' : QTT('（行情快照口径）')));
      } else if (cmd === 'pe') {
        var peField = fundField(code, 'pe'), pbField = fundField(code, 'pb');
        var peVal = peField || (peMode === 'static' ? q.pe_static : q.pe_ratio);
        out(nm + QTT(' 市盈率') + (peMode === 'ttm' ? '(TTM)' : (peMode === 'static' ? QTT('(静态)') : '')) + ' ' + fmt(peVal || q.pe_ratio) + QTT('   市净率 ') + fmt(pbField || q.pb_ratio));
      } else if (cmd === 'val' || cmd === 'fa' || cmd === 'ro' || cmd === 'roce' || cmd === 'hold' || cmd === 'inst') {
        return fetchFundRender(cmd, code, nm, topOnly);
      }
    } // end renderForCode

    // 基本面类命令走本地缓存，无需网络补数；其余命令解析后按需补齐行情/K线/新闻
    if (QT.resolveCode) {
      QT.resolveCode(symArg, function (code) {
        if (!code) return renderForCode(null);
        if (FUND_CMDS[cmd]) return renderForCode(code);
        if (QT.ensureRemote) QT.ensureRemote(code, function () { renderForCode(code); });
        else renderForCode(code);
      });
    } else {
      renderForCode(resolve(symArg));
    }
  }
  function cmdLog() {
    out(QTT('QuoteTerminal Web CLI · 数据源诊断'), 'muted');
    out(QTT('  行情 / K线 / 新闻：腾讯公开接口（同源代理 + 浏览器直连回退）'), 'muted');
    out(QTT('  基本面缓存：') + Object.keys(FUND).length + QTT(' 只（顶部「基本面」窗口可查询更多）'), 'muted');
    out(QTT('  本地股票池：') + Object.keys(APP).length + QTT(' 只 · 自选：') + (QT.watchlist ? QT.watchlist().length : 0) + QTT(' 只'), 'muted');
    out(QTT('  说明：网页版无本地 refresher 日志，数据异常时可用刷新按钮或检查网络。'), 'muted');
  }
  // CLI Tab 代码补全：用「悬停代码暂存区 / 当前代码」填入符号位，对齐本地 CliCompletion。
  var NO_SYMBOL_CMDS = { help: 1, '?': 1, h: 1, clear: 1, cls: 1, log: 1, logs: 1, watch: 1, w: 1, list: 1 };
  var KNOWN_CMDS = {
    q: 1, quote: 1, val: 1, valuation: 1, fa: 1, fund: 1, fundamentals: 1,
    ro: 1, roe: 1, roce: 1, roic: 1, mc: 1, cap: 1, marketcap: 1, pe: 1,
    hold: 1, holder: 1, holders: 1, shareholders: 1, inst: 1, institution: 1, institutions: 1,
    news: 1, n: 1, kline: 1, k: 1, ta: 1, tech: 1
  };
  function cliTabComplete() {
    var raw = (QT.hoverCode && QT.hoverCode()) || (QT.currentCode && QT.currentCode());
    if (!raw) return;
    var code = String(raw).trim().toLowerCase();
    if (!/^[a-z0-9]+$/.test(code)) return;
    var input = $('cliInput');
    var trimmed = input.value.trim();
    if (!trimmed) { input.value = 'q ' + code + ' '; return; }
    var parts = trimmed.split(/\s+/);
    var cmd = parts[0].toLowerCase();
    if (NO_SYMBOL_CMDS[cmd]) return;
    if (!KNOWN_CMDS[cmd]) { input.value = code + ' '; return; }
    if (parts.length === 1) { input.value = cmd + ' ' + code + ' '; return; }
    var idx = -1;
    for (var i = 1; i < parts.length; i++) { if (parts[i].charAt(0) !== '-') { idx = i; break; } }
    if (idx >= 0) parts[idx] = code; else parts.splice(1, 0, code);
    input.value = parts.join(' ') + ' ';
  }
  $('cliInput').addEventListener('keydown', function (e) {
    if (e.key === 'Enter') { runCLI($('cliInput').value); $('cliInput').value = ''; }
    else if (e.key === 'ArrowUp') { e.preventDefault(); HPOS = Math.max(0, HPOS - 1); if (HISTORY[HPOS]) $('cliInput').value = HISTORY[HPOS]; }
    else if (e.key === 'ArrowDown') { e.preventDefault(); HPOS = Math.min(HISTORY.length, HPOS + 1); $('cliInput').value = HISTORY[HPOS] || ''; }
    else if (e.key === 'Tab') { e.preventDefault(); cliTabComplete(); }
  });
  $('cliOutput').addEventListener('click', function () { $('cliInput').focus(); });
  out(QTT('QuoteTerminal Web CLI 已就绪。输入 help 查看命令。'), 'muted');

  /* ---------- 基本面窗口 ---------- */
  var SECTIONS = [
    [QTT('估值总览'), ['marketcap', 'enterpriseValue', 'pe', 'peForward', 'ps', 'pb', 'ptbvRatio', 'pfcf', 'pocf', 'pegRatio', 'evEarnings', 'evSales', 'evEbitda', 'evFcf']],
    [QTT('盈利能力'), ['roe', 'roce', 'roic', 'roa', 'wacc', 'grossMargin', 'operatingMargin', 'pretaxMargin', 'profitMargin', 'ebitdaMargin', 'fcfMargin']],
    [QTT('财务健康'), ['currentRatio', 'quickRatio', 'debtEquity', 'debtEbitda', 'interestCoverage', 'altmanZ', 'piotroskiF']],
    [QTT('分析师预期'), ['priceTarget', 'analystRatings', 'analystCount', 'revenue3y', 'eps3y']],
    [QTT('利润表'), ['revenue', 'gp', 'opinc', 'pretax', 'netinc', 'ebitda', 'eps']],
    [QTT('资产负债表'), ['totalcash', 'debt', 'netcash', 'equity', 'bvps']],
    [QTT('现金流量'), ['ncfo', 'capex', 'fcf', 'fcfps']],
    [QTT('股息与回报'), ['dps', 'dividendYield', 'dividendGrowth', 'payoutRatio', 'buybackYield', 'fcfYield']],
    [QTT('股价统计'), ['beta', 'ch1y', 'sma50', 'sma200', 'rsi']],
    [QTT('股本结构'), ['sharesOutClass', 'sharesout', 'sharesInsiders', 'sharesInstitutions', 'float']],
    [QTT('重要日期'), ['earningsdate', 'exdivdate', 'lastSplitDate']]
  ];
  function updateFundCount(shown, total) {
    var el = $('fundCount');
    if (el) el.textContent = shown === total ? (total + QTT(' 项')) : (shown + ' / ' + total + QTT(' 项'));
  }
  // 共用：把 f.fields 按 SECTIONS 分组渲染进 box；query 按中文名/id/值过滤（同本地 app）。
  function renderFundFields(box, f, query) {
    var q = String(query || '').trim().toLowerCase();
    var byId = {};
    f.fields.forEach(function (x) { byId[x.i] = x; });
    var used = {}, total = 0, shown = 0;
    function match(x) {
      if (!q) return true;
      return [x.c, x.i, x.v, x.p].some(function (s) {
        return String(s || '').toLowerCase().indexOf(q) >= 0;
      });
    }
    function drawSec(title, items) {
      if (!items.length) return;
      var s = document.createElement('div'); s.className = 'fund-sec';
      var h = document.createElement('h4'); h.textContent = title; s.appendChild(h);
      var grid = document.createElement('div'); grid.className = 'fund-grid';
      items.forEach(function (x) {
        var it = document.createElement('div'); it.className = 'fund-item';
        var a = document.createElement('span'); a.textContent = x.c || x.i; a.title = x.c || x.i;
        var b = document.createElement('span'); b.textContent = x.v || '—'; b.title = x.p || x.v || '';
        it.appendChild(a); it.appendChild(b); grid.appendChild(it);
      });
      s.appendChild(grid); box.appendChild(s);
    }
    SECTIONS.forEach(function (sec) {
      var all = sec[1].map(function (id) { return byId[id]; }).filter(Boolean);
      all.forEach(function (x) { used[x.i] = 1; });
      total += all.length;
      var items = all.filter(match);
      shown += items.length;
      drawSec(sec[0], items);
    });
    var restAll = f.fields.filter(function (x) { return !used[x.i]; });
    total += restAll.length;
    var rest = restAll.filter(match);
    shown += rest.length;
    drawSec(QTT('其它'), rest);
    if (!shown && q) {
      var empty = document.createElement('div');
      empty.className = 'fund-empty';
      empty.textContent = QTT('没有匹配「') + query + QTT('」的字段');
      box.appendChild(empty);
    }
    updateFundCount(shown, total);
  }
  // 无缓存且后端不可用时的实时快照兜底
  function renderFundSnapshot(box, q, code) {
    var meta = document.createElement('div');
    meta.className = 'fund-meta';
    meta.textContent = QTT('实时快照 · 关键指标（后端代理暂不可用）');
    box.appendChild(meta);
    var s = document.createElement('div'); s.className = 'fund-sec';
    var h = document.createElement('h4'); h.textContent = QTT('行情与估值'); s.appendChild(h);
    var grid = document.createElement('div'); grid.className = 'fund-grid';
    var snap = [
      [QTT('最新价'), q.price ? fmt(q.price) : '—'],
      [QTT('涨跌幅'), q.change_percent ? (q.change_percent > 0 ? '+' : '') + fmt(q.change_percent) + '%' : '—'],
      [QTT('市盈率 TTM'), q.pe_ratio > 0 ? fmt(q.pe_ratio) : '—'],
      [QTT('市净率 PB'), q.pb_ratio > 0 ? fmt(q.pb_ratio) : '—'],
      [QTT('总市值'), q.market_cap > 0 ? compact(q.market_cap * 1e8) : '—'],
      [QTT('换手率'), q.turnover_rate > 0 ? fmt(q.turnover_rate) + '%' : '—'],
      [QTT('更新时间'), q.time || '—']
    ];
    snap.forEach(function (kv) {
      var it = document.createElement('div'); it.className = 'fund-item';
      var a = document.createElement('span'); a.textContent = kv[0]; a.title = kv[0];
      var b = document.createElement('span'); b.textContent = kv[1]; b.title = kv[1];
      it.appendChild(a); it.appendChild(b); grid.appendChild(it);
    });
    s.appendChild(grid); box.appendChild(s);
    updateFundCount(snap.length, snap.length);
    var d = document.createElement('div');
    d.className = 'fund-empty';
    d.innerHTML = QTT('后端代理暂不可用，无法抓取完整基本面。<br>可右上角「在浏览器中打开 ↗」或用右键菜单查看完整数据。');
    box.appendChild(d);
  }
  var fundToken = 0;
  var fundData = null;      // 当前完整字段数据，搜索时复用
  var fundMetaText = '';    // 当前来源说明
  var fundQuery = '';
  function addFundMeta(box) {
    if (!fundMetaText) return;
    var meta = document.createElement('div');
    meta.className = 'fund-meta';
    meta.textContent = fundMetaText;
    box.appendChild(meta);
  }
  function rerenderFund() {
    if (!fundData) return;
    var box = $('fundBody');
    box.innerHTML = '';
    addFundMeta(box);
    renderFundFields(box, fundData, fundQuery);
  }
  $('fundSearch').addEventListener('input', function (e) {
    fundQuery = e.target.value || '';
    rerenderFund();
  });
  function openFund() {
    var code = QT.currentCode ? QT.currentCode() : null;
    if (!code) return;
    var q = APP[code] || {};
    var f = FUND[code];
    var token = ++fundToken;
    var title = QTT('基本面 · ') + (q.name || f && f.name || code) + ' (' + code + ')';
    $('fundTitle').textContent = title;
    var box = $('fundBody');
    box.innerHTML = '';
    openWindow('fund', title);
    fundData = null; fundMetaText = ''; fundQuery = '';
    var search = $('fundSearch');
    search.value = ''; search.disabled = false;
    search.placeholder = QTT('筛选字段，如 PE、ROE、市值、营收…');
    if (f) {
      // 命中本地缓存：直接渲染
      fundData = f;
      fundMetaText = QTT('来源 ') + f.src + QTT(' · 缓存 ') + new Date(f.at * 1000).toLocaleString('zh-CN') + ' · ' + f.fields.length + QTT(' 项');
      addFundMeta(box);
      renderFundFields(box, f, '');
      return;
    }
    // 无缓存：调后端代理抓取
    var loading = document.createElement('div');
    loading.className = 'fund-empty';
    loading.textContent = QTT('正在通过后端代理抓取 ') + code + QTT(' 的完整基本面…');
    box.appendChild(loading);
    // 统一走 QT.api（自动附带 sharecode，代理不可达时由契约层统一降级）
    QT.api.fundamentals(code, function (err, j) {
      if (token !== fundToken) return;  // 已切到别的标的
      if (err || !j || !j.data || !j.data.fields || !j.data.fields.length) {
        fundData = null;
        search.disabled = true;
        search.value = '';
        search.placeholder = QTT('快照模式不支持字段筛选');
        box.innerHTML = '';
        renderFundSnapshot(box, q, code);
        return;
      }
      fundData = j.data;
      fundMetaText = QTT('来源 ') + j.data.src + ' · ' + (j.cached ? QTT('缓存') : QTT('实时抓取')) + ' · ' +
        new Date(j.data.at * 1000).toLocaleString('zh-CN') + ' · ' + j.data.fields.length + QTT(' 项');
      rerenderFund();
    });
  }
  $('fundBtn').addEventListener('click', openFund);
  // app.js 先于本文件执行，首次行情头渲染时 QTWindows 尚未就绪；此处补刷笔记图标状态。
  if (QT.renderHead) QT.renderHead();
})();
