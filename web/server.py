#!/usr/bin/env python3
"""QuoteTerminal Web 后端：静态托管 + 基本面代理抓取。

零第三方依赖（Python 标准库），监听 PORT，绑定 0.0.0.0。
/api/fundamentals?code=xxx  ->  抓取 stockanalysis statistics 页，解析字段并缓存。
其余路径走静态文件服务。
"""
import os
import re
import json
import time
import urllib.request
import urllib.error
import urllib.parse
from http.server import ThreadingHTTPServer, SimpleHTTPRequestHandler
from pathlib import Path

ROOT = Path(__file__).resolve().parent
CACHE_DIR = ROOT / '.fund_cache'
CACHE_TTL = 12 * 3600  # 12 小时
UA = ('Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) '
      'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0 Safari/537.36')

# 中文字段词汇表
try:
    ZH = json.loads((ROOT / 'zh_vocab.json').read_text(encoding='utf-8'))
except Exception:
    ZH = {}

# 字段解析正则（与原生意同款）
FIELD_RE = re.compile(
    r'\{id:"([^"]+)",title:"([^"]+)",value:(null|"[^"]*"),hover:(null|"[^"]*")\}')

# ETF 代码（美股 ETF 走 /etf/ 路径）
ETF = set('MAGS SPY QQQ GLD SLV IWM DIA VTI VOO ARKK SOXL SOXS TLT HYG LQD USO '
          'XLK XLF XLE EEM EFA SCHD VGT IBIT'.split())


def sa_path(code):
    """把自选代码映射到 stockanalysis 的 statistics 路径。"""
    s = str(code or '').strip().lower()
    if not s:
        return None
    if s.startswith('us'):
        raw = s[2:]
        if not re.fullmatch(r'[a-z0-9.\-]+', raw):
            return None
        t = raw.upper()
        seg = 'etf' if t in ETF else 'stocks'
        return '/%s/%s/statistics/' % (seg, raw)
    if s.startswith('hk'):
        raw = s[2:]
        if not raw.isdigit():
            return None
        num = raw.lstrip('0') or '0'
        num = num.zfill(4)
        return '/quote/hkg/%s/statistics/' % num
    if s.startswith('sh'):
        raw = s[2:]
        if raw.isdigit():
            return '/quote/sha/%s/statistics/' % raw
        return None
    if s.startswith('sz'):
        raw = s[2:]
        if raw.isdigit():
            return '/quote/she/%s/statistics/' % raw
        return None
    return None


def parse_fields(html):
    seen = set()
    out = []
    for m in FIELD_RE.finditer(html):
        fid = m.group(1)
        if fid in seen:
            continue
        seen.add(fid)
        raw = m.group(3)
        if raw == 'null':
            continue
        value = raw[1:-1] if raw.startswith('"') and raw.endswith('"') else raw
        if not value:
            continue
        hover = m.group(4)
        precise = '' if hover == 'null' else (hover[1:-1] if hover.startswith('"') else hover)
        out.append({
            'i': fid,
            'c': ZH.get(fid, m.group(2)),
            'v': value,
            'p': precise,
        })
    return out


def fetch_html(url):
    req = urllib.request.Request(url, headers={
        'User-Agent': UA,
        'Accept': 'text/html,application/xhtml+xml,*/*;q=0.8',
        'Accept-Language': 'en-US,en;q=0.9',
    })
    with urllib.request.urlopen(req, timeout=12) as resp:
        return resp.read().decode('utf-8', errors='replace')


def cache_path(code):
    return CACHE_DIR / (re.sub(r'[^a-zA-Z0-9]', '_', str(code).lower()) + '.json')


def _sa_fetch(path):
    """抓 stockanalysis statistics 页，返回 (name, fields)；不可用返回 (None, [])。"""
    try:
        html = fetch_html('https://stockanalysis.com' + path)
    except Exception:
        return None, []
    fields = parse_fields(html)
    if not fields:
        return None, []
    name_m = re.search(r'<title>([^<]+)</title>', html)
    name = (name_m.group(1).split(' | ')[0].split(' Statistics')[0].strip()
            if name_m else '')
    return name, fields


def _quote_name(code):
    """从腾讯行情取中文名称（复用行情缓存）。"""
    try:
        text = cached_text('https://qt.gtimg.cn/q=' + quote_symbol(code), TTL_QUOTE, 'gbk')
        m = re.search(r'v_[^=]+="([^"]*)"', text)
        if m:
            parts = m.group(1).split('~')
            if len(parts) > 1 and parts[1]:
                return parts[1].strip()
    except Exception:
        pass
    return ''


def ah_mirror_candidates(code):
    """stockanalysis 未收录某上市地时，按「同名 A/H 对应」找另一上市地代码。

    AH 两地上市公司（如东鹏饮料 hk09980 / sh605499）在 stockanalysis 常只收录 A 股，
    H 股 statistics 页返回 404。腾讯行情可取 H 股中文名，smartbox 词表反查同名 A 股。
    """
    s = str(code or '').strip().lower()
    name = _quote_name(s)
    if not name:
        return []
    try:
        text = cached_text('https://smartbox.gtimg.cn/s3/?t=all&q=' + urllib.parse.quote(name),
                           TTL_SEARCH, 'gbk')
    except Exception:
        return []
    m = re.search(r'v_hint="([^"]*)"', text)
    if not m:
        return []
    norm = lambda x: re.sub(r'\s+', '', x or '')
    plain = norm(name).replace('股份', '')
    out = []
    for seg in m.group(1).split('^'):
        f = seg.split('~')
        if len(f) < 5 or not f[4].startswith('GP'):
            continue
        mk, cd = f[0].lower(), f[1].lower()
        if mk not in ('sh', 'sz', 'hk'):
            continue
        full = mk + cd
        if full == s:
            continue
        try:
            nm = json.loads('"' + f[2] + '"')
        except Exception:
            nm = f[2]
        nn = norm(nm)
        # 精确同名，或去掉「股份」后同名（如 比亚迪股份 / 比亚迪）
        if nn != norm(name) and (not plain or nn.replace('股份', '') != plain):
            continue
        if full not in out:
            out.append(full)
    return out


def get_fundamentals(code):
    """返回 (payload, from_cache)。无对应页/抓取失败抛异常。"""
    path = sa_path(code)
    if not path:
        raise ValueError('该标的无对应基本面页')
    cp = cache_path(code)
    if cp.exists():
        try:
            obj = json.loads(cp.read_text(encoding='utf-8'))
            if time.time() - obj.get('_ts', 0) < CACHE_TTL:
                obj.pop('_ts', None)
                return obj, True
        except Exception:
            pass
    name, fields = _sa_fetch(path)
    mirror = None
    if not fields:
        # AH 两地上市特例：stockanalysis 常只收录主上市地（多为 A 股），
        # 例如 hk09980 东鹏饮料 404、sh605499 有 108 个字段。按同名反查镜像。
        for alt in ah_mirror_candidates(code):
            alt_path = sa_path(alt)
            if not alt_path:
                continue
            alt_name, alt_fields = _sa_fetch(alt_path)
            if alt_fields:
                mirror = alt
                name, fields = alt_name, alt_fields
                break
    if not fields:
        raise ValueError('页面无可用字段')
    cn_name = _quote_name(code) if mirror else ''
    obj = {
        'code': code,
        'name': cn_name or name or str(code),
        'src': 'stockanalysis.com/statistics' + (' · AH 对应 ' + mirror if mirror else ''),
        'at': int(time.time()),
        'fields': fields,
    }
    if mirror:
        obj['primary'] = mirror
        obj['ahMirror'] = True
    try:
        CACHE_DIR.mkdir(parents=True, exist_ok=True)
        cp.write_text(json.dumps(dict(obj, _ts=time.time()),
                                 ensure_ascii=False, separators=(',', ':')),
                      encoding='utf-8')
    except Exception:
        pass
    return obj, False


def quote_symbol(code):
    """把前端代码映射为腾讯行情接口的 symbol。"""
    s = str(code or '').strip().lower()
    if s.startswith('us'):
        return 'us' + s[2:].upper()
    return s


def fallback_from_quote(code):
    """当 stockanalysis 不可达（云端 403）时，用腾讯行情快照构造基础基本面。

    腾讯 qt.gtimg.cn 在云端可达（报价/K线/新闻同源）。A股 qt 标准索引：
      1 名称, 3 现价, 39 PE(TTM), 44 流通市值(亿), 45 总市值(亿), 46 PB,
      72 流通股本(股), 73 总股本(股)。
    仅使用已验证可靠的字段；股本/市值字段只对 A 股启用（港股/美股索引不同，
    强行套用会显示错误数值）。返回结构与 get_fundamentals 一致，覆盖
    val/fa/mc/pe/hold 的核心项，保证任意标的线上也能拿到基本数据。
    """
    sym = quote_symbol(code)
    if not sym:
        raise ValueError('无效代码')
    url = 'https://qt.gtimg.cn/q=' + sym
    text = cached_text(url, TTL_QUOTE, 'gbk')
    m = re.search(r'v_([a-zA-Z0-9]+)="([^"]*)"', text)
    if not m:
        raise ValueError('行情源无该标的')
    a = m.group(2).split('~')
    if len(a) < 47 or not a[3]:
        raise ValueError('行情源字段不足')

    def num(i, scale=1):
        try:
            return float(a[i]) * scale
        except (ValueError, IndexError):
            return None

    def fmt_big(v):
        """按 B=billion(1e9)/M=million(1e6)/T=trillion(1e12) 显示，对齐 stockanalysis 口径。"""
        if v is None:
            return None
        if v >= 1e12:
            return '%.2fT' % (v / 1e12)
        if v >= 1e9:
            return '%.2fB' % (v / 1e9)
        if v >= 1e6:
            return '%.2fM' % (v / 1e6)
        if v >= 1e3:
            return '%.2fK' % (v / 1e3)
        return '%.2f' % v

    is_a = bool(re.match(r'^(sh|sz|bj)\d{6}$', str(code).lower()))
    name = a[1] or code
    price = num(3)
    pe_ttm = num(39)
    pb = num(46)

    fields = []

    def add(fid, label, val, precise=None):
        if val is None or val == 0:
            return
        if isinstance(val, float):
            disp = ('%.4f' % val).rstrip('0').rstrip('.') if abs(val) < 1 else ('%.2f' % val)
        else:
            disp = str(val)
        fields.append({'i': fid, 'c': ZH.get(fid, label), 'v': disp,
                       'p': precise if precise is not None else disp})

    if price is not None:
        add('price', '现价', price)
    if pe_ttm is not None:
        add('pe', '市盈率 (TTM)', pe_ttm)
    if pb is not None:
        add('pb', '市净率', pb)
    # 股本/市值仅 A 股：字段索引与港股/美股不同，避免错误数值
    if is_a:
        float_cap_yi = num(44)   # 亿元
        total_cap_yi = num(45)   # 亿元
        shares_float = num(72)   # 股
        shares_total = num(73)   # 股
        if total_cap_yi is not None:
            yuan = total_cap_yi * 1e8
            add('marketcap', '市值', fmt_big(yuan), '%.0f' % yuan)
        if float_cap_yi is not None:
            add('floatMarketCap', '流通市值', fmt_big(float_cap_yi * 1e8))
        if shares_total is not None:
            add('sharesout', '流通在外股数', fmt_big(shares_total), '%.0f' % shares_total)
            add('sharesOutClass', '当前股本类别', fmt_big(shares_total))
        if shares_float is not None:
            add('float', '自由流通股', fmt_big(shares_float))

    if not fields:
        raise ValueError('行情源无可用基本面字段')
    return {
        'code': code,
        'name': name,
        'src': '腾讯公开行情接口（云端降级）',
        'at': int(time.time()),
        'fields': fields,
    }


# ---------- 行情代理（报价 / K线 / 分时）----------
# 浏览器直连腾讯接口在部分网络下失败后会静默回退到旧快照，改由服务端抓取，
# 返回实时数据；短 TTL 缓存避免多客户端高频打接口。
QUOTE_CACHE = {}          # url -> (fetched_ts, text)
TTL_QUOTE = 5             # 实时报价 5 秒
TTL_KLINE = 60            # 日K 60 秒
TTL_MINUTE = 30           # 分时 30 秒
TTL_NEWS = 300            # 个股新闻 5 分钟（非高频，避免密集请求被限流）
TTL_SEARCH = 600          # 股票名称搜索 10 分钟（词表稳定）


def cached_text(url, ttl, encoding='utf-8'):
    now = time.time()
    hit = QUOTE_CACHE.get(url)
    if hit and now - hit[0] < ttl:
        return hit[1]
    req = urllib.request.Request(url, headers={
        'User-Agent': UA,
        'Referer': 'https://gu.qq.com/',
    })
    with urllib.request.urlopen(req, timeout=10) as resp:
        raw = resp.read()
    text = raw.decode(encoding, errors='replace')
    if len(QUOTE_CACHE) > 500:
        QUOTE_CACHE.clear()
    QUOTE_CACHE[url] = (now, text)
    return text


# ---------- 港股实时行情（新浪 rt_hk 通道）----------
# 腾讯 qt.gtimg.cn 的港股是 15 分钟延时（盘中实测 09:58 系统时间 / 09:43 行情时间），
# 新浪普通 hk 接口同样延时，但 rt_hk 前缀是实时专用通道（实测时间戳跟随实时钟，延迟 1-2 秒），
# 免费、无需 key、无需登录。这里抓 rt_hk 实时数据，覆盖到腾讯快照文本的港股字段上，
# 前端 applySnapshotText 无需改动即可拿到实时价。A 股/美股仍走腾讯（本就实时）。
# 新浪失败时静默回退腾讯延时源，保证兜底不中断。
SINA_RT = 'https://hq.sinajs.cn/list={codes}'


def sina_rt_quotes(hk_codes):
    """抓新浪 rt_hk 实时行情，返回 {code: {字段}}。失败返回 {}（触发回退）。"""
    if not hk_codes:
        return {}
    codes_param = ','.join('rt_' + c for c in hk_codes)
    url = SINA_RT.format(codes=codes_param)
    try:
        req = urllib.request.Request(url, headers={
            'User-Agent': UA,
            'Referer': 'https://finance.sina.com.cn',
        })
        with urllib.request.urlopen(req, timeout=8) as resp:
            raw = resp.read()
        text = raw.decode('gbk', errors='replace')
    except Exception:
        return {}
    out = {}
    # var hq_str_rt_hk00700="TENCENT,腾讯控股,341.000,341.000,348.800,341.000,347.800,6.800,1.994,...,2026/12/21,10:02:07,...";
    for m in re.finditer(r'hq_str_rt_(hk[A-Za-z0-9]+)="([^"]*)"', text):
        code, val = m.group(1), m.group(2)
        f = val.split(',')
        if len(f) < 19 or not f[6]:
            continue
        try:
            price = float(f[6])
            if price <= 0:
                continue
            out[code] = {
                'name': f[1],
                'prev': f[3], 'open': f[2], 'high': f[4], 'low': f[5],
                'price': price, 'change': f[7], 'pct': f[8],
                'amount': f[11], 'volume': f[12], 'pe': f[13],
                'date': f[17], 'time': f[18],
            }
        except (ValueError, IndexError):
            continue
    return out


def merge_rt_into_tencent_text(tencent_text, rt_map):
    """把新浪 rt_hk 实时字段覆盖到腾讯快照文本，返回同格式文本。
    腾讯港股字段索引：1名称 3现价 4昨收 5开盘 6成交量 30时间 31涨跌 32涨跌% 33最高 34最低 36成交量 37成交额 39PE。
    只覆盖已验证可靠的字段，其余保留腾讯原值（如市值/PE 等港股索引不一的字段不硬套）。
    """
    def repl(m):
        code, body = m.group(1), m.group(2)
        rt = rt_map.get(code)
        if not rt:
            return m.group(0)
        a = body.split('~')
        if len(a) < 35:
            return m.group(0)
        a[3] = str(rt['price'])            # 现价
        a[4] = str(rt['prev'])             # 昨收
        a[5] = str(rt['open'])             # 今开
        a[31] = str(rt['change'])          # 涨跌额
        a[32] = str(rt['pct'])             # 涨跌幅
        a[33] = str(rt['high'])            # 最高
        a[34] = str(rt['low'])             # 最低
        a[30] = (rt['date'] + ' ' + rt['time']).strip()  # 行情时间
        try:
            a[36] = str(rt['volume'])      # 成交量
        except Exception:
            pass
        try:
            a[37] = str(rt['amount'])      # 成交额
        except Exception:
            pass
        return 'v_' + code + '="' + '~'.join(a) + '"'
    return re.sub(r'v_(hk[A-Za-z0-9]+)="([^"]*)"', repl, tencent_text)


def parse_news_text(text, limit=10):
    """解析腾讯个股新闻接口（可能带 JSONP 前缀），返回规范 5 字段列表。"""
    m = re.match(r"^\w+\s*=\s*(\{.*\})\s*;?\s*$", text, re.S)
    obj = json.loads(m.group(1) if m else text)
    node = obj.get('data') if isinstance(obj, dict) else None
    rows = (node or {}).get('data') or []
    items = []
    for r in rows[:limit]:
        title = (r.get('title') or '').strip()
        url = (r.get('url') or '').strip()
        if not title or not url:
            continue
        items.append({
            'id': (r.get('id') or '').strip(),
            'title': title,
            'time': (r.get('time') or '').strip(),
            'src': (r.get('src') or '').strip(),
            'url': url,
        })
    return items


def parse_search_text(text, limit=12):
    """解析腾讯 smartbox v_hint（GBK 文本，中文为 \\uXXXX 转义）。

    格式: v_hint="sh~600519~贵州茅台~gzmt~GP-A^sz~000651~格力电器~gldq~GP-A^..."
    每段 5 字段: 市场~代码~名称(~拼音)~类型。仅保留股票(GP*)，过滤指数(ZS)、基金(KJ/HB)。
    返回 [{'code':'sz000651','name':'格力电器'}, ...]
    """
    m = re.match(r'^\s*\w+\s*=\s*"([^"]*)"\s*;?\s*$', text, re.S)
    body = m.group(1) if m else text
    out, seen = [], set()
    for seg in body.split('^'):
        f = seg.split('~')
        if len(f) < 5:
            continue
        market, code, name, _pinyin, kind = f[0], f[1], f[2], f[3], f[4]
        # 仅股票：类型以 GP 开头（GP-A/GP/...）；排除 ZS 指数、KJ/HB 基金、QP 等
        if not kind.startswith('GP'):
            continue
        if market not in ('sh', 'sz', 'bj', 'hk', 'us'):
            continue
        # 名称是 \uXXXX 转义，用 json 解码成中文
        try:
            name = json.loads('"' + name + '"')
        except Exception:
            pass
        # 美股归一化：行情接口 qt.gtimg.cn 只认无后缀代码（usTSLA），
        # 带交易所后缀（usTSLA.OQ）会返回 pv_none_match；K线候选会在前端自动补 .OQ/.N。
        if market == 'us':
            code = re.sub(r'\.(oq|n|am|ps|ny|otc)$', '', code, flags=re.I)
        full = (market + code).lower()
        if not full or full in seen:
            continue
        seen.add(full)
        out.append({'code': full, 'name': name})
        if len(out) >= limit:
            break
    return out


class Handler(SimpleHTTPRequestHandler):
    def __init__(self, *a, **kw):
        super().__init__(*a, directory=str(ROOT), **kw)

    def log_message(self, fmt, *args):
        # 精简日志
        if '/api/' in (self.path or ''):
            super().log_message(fmt, *args)

    def do_GET(self):
        parsed = urllib.parse.urlparse(self.path)
        if parsed.path == '/api/fundamentals':
            qs = urllib.parse.parse_qs(parsed.query)
            code = (qs.get('code') or [''])[0]
            try:
                obj, cached = get_fundamentals(code)
                body = json.dumps({'ok': True, 'cached': cached, 'data': obj},
                                  ensure_ascii=False).encode('utf-8')
                self._send(200, body, 'application/json; charset=utf-8')
            except Exception as e:
                # stockanalysis 在云端常返回 403/超时；降级到腾讯行情快照，
                # 保证任意标的在线上也能拿到核心估值/股本字段。
                try:
                    obj = fallback_from_quote(code)
                    body = json.dumps({'ok': True, 'cached': False, 'fallback': True,
                                       'data': obj}, ensure_ascii=False).encode('utf-8')
                    self._send(200, body, 'application/json; charset=utf-8')
                except Exception as e2:
                    detail = type(e).__name__ + ': ' + str(e)[:80]
                    detail2 = type(e2).__name__ + ': ' + str(e2)[:80]
                    self._send(502, json.dumps({'ok': False,
                                                'error': detail + ' | 降级失败 ' + detail2},
                                               ensure_ascii=False).encode('utf-8'),
                               'application/json; charset=utf-8')
            return
        if parsed.path == '/api/search':
            qs = urllib.parse.parse_qs(parsed.query)
            q = (qs.get('q') or [''])[0].strip()
            if not q or len(q) > 40:
                self._send(200, json.dumps({'ok': True, 'items': []}).encode('utf-8'),
                           'application/json; charset=utf-8')
                return
            try:
                url = ('https://smartbox.gtimg.cn/s3/?t=all&q='
                       + urllib.parse.quote(q.encode('utf-8')))
                text = cached_text(url, TTL_SEARCH, 'gbk')
                items = parse_search_text(text)
                self._send(200, json.dumps({'ok': True, 'items': items},
                                           ensure_ascii=False).encode('utf-8'),
                           'application/json; charset=utf-8')
            except Exception as e:
                self._send(200, json.dumps({'ok': True, 'items': []},
                                           ensure_ascii=False).encode('utf-8'),
                           'application/json; charset=utf-8')
            return
        if parsed.path == '/api/quotes':
            qs = urllib.parse.parse_qs(parsed.query)
            codes = (qs.get('codes') or [''])[0]
            # 校验：仅允许字母数字、逗号、点（美股 .OQ/.N 后缀）
            if not codes or not re.fullmatch(r'[A-Za-z0-9,\.]+', codes):
                self._send(400, b'{"ok":false,"error":"bad codes"}',
                           'application/json; charset=utf-8')
                return
            try:
                text = cached_text('https://qt.gtimg.cn/q=' + codes, TTL_QUOTE, 'gbk')
                # 港股：叠加新浪 rt_hk 实时价（腾讯源为 15 分钟延时），失败自动回退腾讯
                hk_codes = [c for c in codes.split(',') if c.lower().startswith('hk') and c[2:].isdigit()]
                if hk_codes:
                    rt_map = sina_rt_quotes(hk_codes)
                    if rt_map:
                        text = merge_rt_into_tencent_text(text, rt_map)
                self._send(200, json.dumps({'ok': True, 'text': text},
                                           ensure_ascii=False).encode('utf-8'),
                           'application/json; charset=utf-8')
            except Exception as e:
                self._send(502, json.dumps({'ok': False,
                                            'error': type(e).__name__ + ': ' + str(e)[:120]},
                                           ensure_ascii=False).encode('utf-8'),
                           'application/json; charset=utf-8')
            return
        if parsed.path == '/api/kline':
            qs = urllib.parse.parse_qs(parsed.query)
            param = (qs.get('param') or [''])[0]
            if not param or not re.fullmatch(r'[A-Za-z0-9,\.]+', param):
                self._send(400, b'{"ok":false,"error":"bad param"}',
                           'application/json; charset=utf-8')
                return
            try:
                url = ('https://web.ifzq.gtimg.cn/appstock/app/fqkline/get?param='
                       + urllib.parse.quote(param, safe=',.'))
                text = cached_text(url, TTL_KLINE)
                self._send(200, text.encode('utf-8'), 'application/json; charset=utf-8')
            except Exception as e:
                self._send(502, json.dumps({'ok': False,
                                            'error': type(e).__name__ + ': ' + str(e)[:120]},
                                           ensure_ascii=False).encode('utf-8'),
                           'application/json; charset=utf-8')
            return
        if parsed.path == '/api/minute':
            qs = urllib.parse.parse_qs(parsed.query)
            code = (qs.get('code') or [''])[0]
            if not code or not re.fullmatch(r'[A-Za-z0-9\.]+', code):
                self._send(400, b'{"ok":false,"error":"bad code"}',
                           'application/json; charset=utf-8')
                return
            try:
                url = ('https://web.ifzq.gtimg.cn/appstock/app/minute/query?code='
                       + urllib.parse.quote(code, safe='.'))
                text = cached_text(url, TTL_MINUTE)
                self._send(200, text.encode('utf-8'), 'application/json; charset=utf-8')
            except Exception as e:
                self._send(502, json.dumps({'ok': False,
                                            'error': type(e).__name__ + ': ' + str(e)[:120]},
                                           ensure_ascii=False).encode('utf-8'),
                           'application/json; charset=utf-8')
            return
        if parsed.path == '/api/news':
            qs = urllib.parse.parse_qs(parsed.query)
            code = (qs.get('code') or [''])[0]
            if not code or not re.fullmatch(r'[A-Za-z0-9\.]+', code):
                self._send(400, b'{"ok":false,"error":"bad code"}',
                           'application/json; charset=utf-8')
                return
            try:
                # type=2 为即时资讯；科创板等标的该类型没有数据，回退 type=1（研报/个股分析）。
                # 两者字段结构一致，parse_news_text 可直接解析。两种类型都异常时才交给前端直连兜底。
                items = []
                errors = []
                for ntype in (2, 1):
                    url = ('https://proxy.finance.qq.com/ifzqgtimg/appstock/news/info/search'
                           '?_appver=1.0&page=1&symbol=' + urllib.parse.quote(code)
                           + '&n=10&type=' + str(ntype))
                    try:
                        items = parse_news_text(cached_text(url, TTL_NEWS))
                    except Exception as ex:
                        errors.append(ex)
                        items = []
                    if items:
                        break
                if not items and len(errors) == 2:
                    raise errors[-1]
                self._send(200, json.dumps({'ok': True, 'items': items},
                                           ensure_ascii=False).encode('utf-8'),
                           'application/json; charset=utf-8')
            except Exception as e:
                self._send(502, json.dumps({'ok': False,
                                            'error': type(e).__name__ + ': ' + str(e)[:120]},
                                           ensure_ascii=False).encode('utf-8'),
                           'application/json; charset=utf-8')
            return
        if parsed.path == '/api/health':
            # 统一后端契约：前端 connect() 探测此接口，确认可用能力后选择代理或直连。
            # 保持 ok:true 向后兼容（历史监控/健康检查只认该字段）。
            payload = {
                'ok': True,
                'service': 'QuoteTerminal',
                'version': 1,
                'capabilities': ['quotes', 'kline', 'minute', 'news', 'fundamentals', 'search'],
                'sources': ['qt.gtimg.cn', 'hq.sinajs.cn', 'web.ifzq.gtimg.cn',
                            'proxy.finance.qq.com', 'smartbox.gtimg.cn'],
                'serverTime': int(time.time()),
            }
            self._send(200, json.dumps(payload).encode('utf-8'), 'application/json; charset=utf-8')
            return
        super().do_GET()

    def _send(self, status, body, ctype):
        self.send_response(status)
        self.send_header('Content-Type', ctype)
        self.send_header('Content-Length', str(len(body)))
        self.send_header('Cache-Control', 'no-store')
        self.send_header('Access-Control-Allow-Origin', '*')
        self.end_headers()
        self.wfile.write(body)


if __name__ == '__main__':
    port = int(os.environ.get('PORT', '3000'))
    print('QuoteTerminal backend on 0.0.0.0:%d, root=%s' % (port, ROOT), flush=True)
    ThreadingHTTPServer(('0.0.0.0', port), Handler).serve_forever()
