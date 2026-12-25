"""v3.18 数据稳定性回归测试：针对 2026-11-27 三起数据事故的审查结论。

覆盖：非法代码入口、全体同时陈旧缺口、失败退避、raw/DB 双源合并、
短历史不缩短、备源缓存 key 隔离、网络重试。
"""
import json
import sqlite3
import sys
import tempfile
import time
import types
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import fetch_live as F  # noqa: E402
import sqlite_store as S  # noqa: E402

P = FA = 0


def check(name, cond, detail=""):
    global P, FA
    if cond:
        P += 1
        print(f"[PASS] {name}")
    else:
        FA += 1
        print(f"[FAIL] {name} {detail}")


print("=== 1. 非法代码入口防线 ===")
if hasattr(F, "sanitize_codes"):
    ok, bad = F.sanitize_codes(["hk00700", "小鹏", "赛力斯", "", "HK00700 "])
    check("sanitize_codes 过滤中文/空串", ok == ["hk00700"] and len(bad) == 3, str((ok, bad)))
else:
    check("sanitize_codes 存在", False, "未实现")

check("canonical_code 不把中文当美股 ticker",
      not str(F.canonical_code("小鹏")).startswith("us小"),
      F.canonical_code("小鹏"))

# fetch_quotes 入口防线：mock http_get 与 fetch_bulk_quotes，断言 URL 无中文
_orig_http, _orig_bulk = F.http_get, F.fetch_bulk_quotes
_urls = []
try:
    F.http_get = lambda url, **kw: (_urls.append(url), "")[1]
    F.fetch_bulk_quotes = lambda codes: {}
    F.fetch_quotes(["hk00700", "小鹏"])
    check("fetch_quotes 拦截非法代码", _urls and all(u.isascii() for u in _urls), str(_urls))
except Exception as e:
    check("fetch_quotes 拦截非法代码", False, f"抛异常 {e}")
finally:
    F.http_get, F.fetch_bulk_quotes = _orig_http, _orig_bulk


# v3.48：国企指数报价自 11-27 起停更——sanitize_codes 把 hkHSCEI 小写化，
# 腾讯指数码大小写敏感（hkhscei → v_pv_none_match），且结果 key 也变成小写，
# 双重失配导致 App 永远读到 11-27 的旧价。以下断言覆盖「请求码」与「结果 key」两端。
print("=== v3.48 港股字母指数大小写 ===")
check("canonical_code 小写指数还原 hkHSCEI",
      F.canonical_code("hkhscei") == "hkHSCEI", F.canonical_code("hkhscei"))
check("canonical_code 标准指数保持 hkHSCEI",
      F.canonical_code("hkHSCEI") == "hkHSCEI", F.canonical_code("hkHSCEI"))
check("canonical_code 纯数字港股不受影响",
      F.canonical_code("hk00700") == "hk00700", F.canonical_code("hk00700"))

_v = ["100", "国企指数", "HSCEI", "7593.660", "7533.420"] + ["0"] * 45
_v[5], _v[33], _v[34] = "7590.0", "7600.0", "7500.0"  # 避开 v3.46 竞价假价过滤
_fake_line = 'v_hkHSCEI="' + "~".join(_v) + '";'
_urls2 = []
try:
    F.http_get = lambda url, **kw: (_urls2.append(url), _fake_line)[1]
    F.fetch_bulk_quotes = lambda codes: {}
    _q = F.fetch_quotes(["hkHSCEI"])
    check("fetch_quotes 请求标准大写指数码",
          bool(_urls2) and "q=hkHSCEI" in _urls2[0], str(_urls2[:1]))
    check("fetch_quotes 结果 key 保留应用大小写",
          "hkHSCEI" in _q and "hkhscei" not in _q, str(list(_q.keys())))
    check("fetch_quotes 指数价格解析正确",
          abs(_q.get("hkHSCEI", {}).get("price", 0) - 7593.66) < 0.01,
          str(_q.get("hkHSCEI")))
except Exception as e:
    check("fetch_quotes 港股指数大小写链路", False, f"抛异常 {e}")
finally:
    F.http_get, F.fetch_bulk_quotes = _orig_http, _orig_bulk


print("=== 2. 全体同时陈旧的缺口检测（事故真实形态）===")
_d = F.datetime.now(F.timezone(F.timedelta(hours=8))).date()
_all_stale = []
for i in range(10):
    _d2 = _d - F.timedelta(days=i + 6)
    if _d2.weekday() < 5:
        _all_stale.append(_d2.isoformat())
_all_stale.reverse()
_stale_data = {c: _all_stale for c in ("hk00700", "hk01810", "hk03690")}


class _C:
    def close(self):
        pass


class _StaleDB:
    def connect(self):
        return _C()

    def read_kline(self, con, code):
        return [{"date": x} for x in _stale_data.get(code, [])]


_orig_sqlite = F._sqlite
try:
    F._sqlite = _StaleDB()
    hit = F._gap_stale_codes(list(_stale_data), {}, force=True)
    check("全体同时跳空时仍能识别缺口", len(hit) >= 1, str(hit))
finally:
    F._sqlite = _orig_sqlite


print("=== 3. 失败不应写入 24h 退避 ===")
# 用最小 mock 跑一遍 fill_missing：gap 标的抓取抛异常，检查 marks 未写 gap_at
_orig = {k: getattr(F, k) for k in
         ("_bridge_meta", "_load_upgrade_marks", "_gap_stale_codes", "_market_open",
          "_minute_freshness", "fetch_kline", "write_raw", "atomic_write_json")}
_written = {}
try:
    F._bridge_meta = lambda: ({}, {})
    F._load_upgrade_marks = lambda: {}
    F._gap_stale_codes = lambda codes, marks, force=False: {"hk00700"}
    F._market_open = lambda: False
    F._minute_freshness = lambda *a, **k: (False, "")
    F.fetch_kline = lambda c, **k: (_ for _ in ()).throw(RuntimeError("net down"))
    F.write_raw = lambda c, f: None
    F.atomic_write_json = lambda p, obj, **k: _written.update(obj)
    F.fill_missing(["hk00700"])
    mark = _written.get("hk00700", {})
    check("抓取失败不写 24h 退避标记", "gap_at" not in mark, str(mark))
finally:
    for k, v in _orig.items():
        setattr(F, k, v)


print("=== 4. SQLite 不可用时从 raw 恢复长历史 ===")
_tmp = Path(tempfile.mkdtemp())
_raw_dir = F.RAW_DIR
_raw_file = _tmp / "cmgold.json"
_raw_file.write_text(json.dumps({"kline": {"nodes": [
    {"date": f"2026-11-{d:02d}", "open": 1, "last": 2, "high": 3, "low": 0.5, "volume": 1}
    for d in range(1, 21)]}}), encoding="utf-8")
try:
    F.RAW_DIR = _tmp
    F._sqlite = None
    short = [{"date": "2026-11-20", "open": 9, "last": 9, "high": 9, "low": 9, "volume": 9}]
    merged = F._merge_with_existing_kline("cmgold", short)
    check("SQLite 不可用时从 mcp_raw 恢复历史", len(merged) >= 20, str(len(merged)))
finally:
    F.RAW_DIR = _raw_dir
    F._sqlite = _orig_sqlite


print("=== 5. SQLite 存储层永不缩短 ===")
con = S.connect(":memory:")
_long = [{"date": f"2026-11-{d:02d}", "open": 1, "close": 2, "high": 3, "low": .5, "volume": 1}
         for d in range(1, 21)]
S.write_klines(con, {"hk00700": _long}, "t0")
S.write_klines(con, {"hk00700": _long[-2:]}, "t1")
after = S.read_kline(con, "hk00700")
check("write_klines 短数据不覆盖长历史", len(after) >= 20, str(len(after)))
con.close()


print("=== 6. 备源缓存按 limit 隔离 ===")
import backup_kline as B  # noqa: E402
_orig_cache_path, _orig_fetch = B.CACHE_PATH, B._fetch_provider
B.CACHE_PATH = _tmp / "backup_cache.json"
B._fetch_provider = lambda p, c, limit: [
    {"date": f"2026-11-{d:02d}", "open": 1, "last": 2, "high": 3, "low": .5, "volume": 1}
    for d in range(1, min(limit, 20) + 1)]
try:
    b12, _ = B.fetch_daily("cmgold", limit=12, force=True)
    b2000, _ = B.fetch_daily("cmgold", limit=2000)
    check("短缓存不污染完整拉取", len(b2000) > len(b12), f"12={len(b12)} 2000={len(b2000)}")
finally:
    B.CACHE_PATH, B._fetch_provider = _orig_cache_path, _orig_fetch


print("=== 7. 网络请求重试 ===")
_orig_urlopen = F.urllib.request.urlopen
_calls = []


class _Resp:
    def read(self):
        return b"ok"


def _flaky(req, timeout=None):
    _calls.append(1)
    if len(_calls) == 1:
        raise OSError("temporary EOF")
    return _Resp()


try:
    F.urllib.request.urlopen = _flaky
    result = F.http_get("https://example.com", decode="utf-8")
    check("http_get 临时失败后重试成功", result == "ok" and len(_calls) >= 2, str(len(_calls)))
finally:
    F.urllib.request.urlopen = _orig_urlopen


print("=== 8. 观测告警：全部轮次失败时仍可见 ===")
import alert  # noqa: E402
_now = F.datetime.now(F.timezone.utc)
_err_events = [{"ts": (_now - F.timedelta(minutes=i)).isoformat(),
                "event": "snapshot.error", "level": "error", "consecutive": i + 1}
               for i in range(5, 0, -1)]
_fired = alert.evaluate(_err_events, _now)
check("无 snapshot.round 时连续失败仍告警",
      any(x["rule"] == "round_failures" for x in _fired), str([x["rule"] for x in _fired]))


print("=== 9. effective_codes 缓存（避免每 15s 解码 11MB bridge）===")
_orig_bp_stat = F.HERE / "bridge.json"
# 用真实函数连调两次，第二次应命中缓存（通过替换 json.loads 计数验证）
_calls = []
_orig_jsonloads = F.json.loads


def _counting_loads(s, *a, **k):
    _calls.append(len(s))
    return _orig_jsonloads(s, *a, **k)


try:
    F.json.loads = _counting_loads
    c1 = F.effective_codes()
    n1 = len(_calls)
    c2 = F.effective_codes()
    check("effective_codes 二次调用命中缓存",
          c1 == c2 and len(_calls) == n1, f"loads={len(_calls)} first={n1}")
finally:
    F.json.loads = _orig_jsonloads


print("=== 10. 缺口失败后不永久卡死（退避只记成功）===")
check("缺口退避仅在成功时写入",
      "gap_at" in F.fill_missing.__code__.co_names
      and "gap_at" in F.fill_missing.__code__.co_consts.__str__()) if False else None
# 用源码级断言防止未来回归：gap_at 赋值必须位于 if nodes: 分支内
_src = Path(F.__file__).read_text(encoding="utf-8")
_seg = _src.split("def fill_missing(")[1].split("def ", 1)[0]
check("gap_at 写入被成功分支保护",
      _seg.index("if nodes:") < _seg.index('mark["gap_at"]')
      and 'mark["gap_at"]' in _seg)


print("=== 11. v3.41 分时主源切换 + 退避封顶 ===")
# 东财提为主源：fetch_minute 应先走东财，拿到足量点即返回，不打腾讯。
_src = Path(F.__file__).read_text(encoding="utf-8")
_fn = _src.split("def fetch_minute(")[1].split("def ", 1)[0]
check("东财主源先于腾讯备源",
      _fn.index("for host in EM_MINUTE_HOSTS") < _fn.index("MINUTE_URL.format"),
      "eastmoney must precede tencent")
check("东财足量点即用不再回退腾讯",
      "len(em_lines) >= MINUTE_MIN_POINTS" in _fn)
check("退避封顶已降到 5 分钟",
      F.MINUTE_BACKOFF_MAX == 300, f"MAX={F.MINUTE_BACKOFF_MAX}")
# 源码级：腾讯请求必须被 "点数不足" 条件守卫，不能无条件先发。
check("腾讯仅在东财不足时兜底",
      "if len(lines) < MINUTE_MIN_POINTS:" in _fn
      and _fn.index("if len(lines) < MINUTE_MIN_POINTS:")
      < _fn.index("MINUTE_URL.format"))

print("=== 12. v3.42 美股K线东财前复权主源 ===")
check("东财K线 fqt 参数化(v3.43)", "fqt={fqt}" in F.EM_KLINE_PATH)
check("东财K线按limit拉取(轻量避免风控)", "lmt={limit}" in F.EM_KLINE_PATH)
check("东财K线请求带 Referer 头", "Referer" in (F.EM_UA or {}))
# 美股主源必须先于腾讯 candidates 构造，且冷门标的能回退。
_src = Path(F.__file__).read_text(encoding="utf-8")
_fn = _src.split("def _fetch_kline_impl(")[1].split("\ndef ", 1)[0]
check("美股路径东财主源先于腾讯",
      "em_kline(" in _fn
      and _fn.index("em_kline(") < _fn.index('base + ".OQ"'))
check("东财失败回退腾讯(空则继续)",
      "if em_nodes:" in _fn)
# v3.43 起东财 K线统一覆盖 A/H/US 三档（fqt 参数化），旧的「非美股跳过东财」
# 断言已过时；且它依赖真实网络，限流/通断会让它变成 flaky。改为离线语义断言。
check("三档fqt映射与A股secid(v3.43)",
      F.MODE_TO_FQT == {"qfq": 1, "hfq": 2, "raw": 0}
      and F._kline_secids("sh601318") == ["1.601318"]
      and "fqt={fqt}" in F.EM_KLINE_PATH)
check("裸ticker补us前缀后走东财",
      F.canonical_code("NVDA") == "usNVDA" and F.canonical_code("aapl") == "usAAPL")
# 东财字段序: 日期,开,收,高,低,量 —— 用 mock 响应验证 last 取第3列(收)而非第2列。
import unittest.mock as _umock  # noqa: E402
_mock_body = json.dumps({"data": {"klines": [
    "2024-06-07,118.940,120.058,120.862,117.192,41238580",
    "2024-06-10,119.540,120.960,122.259,116.180,314162656",
    "2024-06-11,120.950,120.090,122.050,117.920,222551158",
    "2024-06-12,122.240,124.380,126.060,121.750,299595008",
    "2024-06-13,124.500,123.100,125.000,122.000,200000000",
]}})
class _Resp:
    def read(self): return _mock_body.encode("utf-8")
    def __enter__(self): return self
    def __exit__(self, *a): return False
with _umock.patch.object(F.urllib.request, "urlopen", return_value=_Resp()):
    _nodes = F.em_us_kline("usNVDA", limit=10)
# A 股也按目标档 secid/fqt 请求（统一三档语义），全程 mock、不联网。
with _umock.patch.object(F.urllib.request, "urlopen", return_value=_Resp()) as _u:
    _a_nodes = F.em_kline("sh601318", mode="raw", limit=10)
    _req = _u.call_args[0][0] if _u.call_args else None
    _req_url = getattr(_req, "full_url", "") or ""
check("A股按目标档secid/fqt请求(离线)",
      len(_a_nodes) >= 5 and "secid=1.601318" in _req_url and "fqt=0" in _req_url,
      _req_url[:140])
check("东财K线字段序正确(收盘=第3列)",
      len(_nodes) >= 5 and abs(_nodes[0]["last"] - 120.058) < 1e-6
      and abs(_nodes[1]["last"] - 120.960) < 1e-6,
      str(_nodes[:2]))
check("拆股日K线连续(无10倍假跌崖)",
      len(_nodes) >= 2 and 0.9 < _nodes[1]["last"] / _nodes[0]["last"] < 1.1,
      f"ratio={_nodes[1]['last'] / _nodes[0]['last']:.3f}" if len(_nodes) >= 2 else "short")

print("=== 13. v3.42 已知拆股本地前复权兜底 ===")
_bad=[{"date":"2024-06-06","open":1240.48,"close":1209.98,"last":1209.98,"volume":66469619},
      {"date":"2024-06-07","open":1197.7,"close":1208.88,"last":1208.88,"volume":41238580},
      {"date":"2024-06-10","open":120.37,"close":121.79,"last":121.79,"volume":314162656}]
_adj, _did = F.apply_split_adjustment(_bad,"usnvda")
check("腾讯不复权坏数据被前复权",
      _did and abs(_adj[1]["close"]-120.888)<1e-6 and _adj[1]["volume"]==412385800)
_good=[{"date":"2024-06-07","open":118.94,"close":120.058,"last":120.058,"volume":41238580},
       {"date":"2024-06-10","open":119.54,"close":120.960,"last":120.960,"volume":314162656}]
_adj2,_did2 = F.apply_split_adjustment(_good,"usnvda")
check("东财已复权数据不重复调整",
      not _did2 and abs(_adj2[0]["close"]-120.058)<1e-6)
check("非拆股标的跳过", not F.apply_split_adjustment(_bad,"us_aapl")[1])
check("拆股表仅含已确认事件", "usnvda" in F.KNOWN_SPLITS and F.KNOWN_SPLITS["usnvda"][0][1]==10)

print("=== 14. v3.43 三档复权（前复权/后复权/除权）===")
check("三档常量与fqt映射", F.KLINE_MODES == ("qfq","hfq","raw")
      and F.MODE_TO_FQT == {"qfq":1,"hfq":2,"raw":0})
# 档位状态读写（用临时文件隔离，不污染真实 .kline_mode）
import tempfile as _tf
with _tf.TemporaryDirectory() as _td:
    _old_mode_file = F.KLINE_MODE_FILE
    F.KLINE_MODE_FILE = Path(_td) / ".kline_mode"
    try:
        check("档位默认前复权", F.get_kline_mode() == "qfq")
        check("档位写入后复权", F.set_kline_mode("hfq") == "hfq" and F.get_kline_mode() == "hfq")
        check("非法档位回退qfq", F.set_kline_mode("bogus") == "qfq")
    finally:
        F.KLINE_MODE_FILE = _old_mode_file
# AAPL 1拆4 三档本地换算
_aapl_raw=[{"date":"2020-08-28","open":497.5,"close":499.23,"last":499.23,"volume":46907479},
           {"date":"2020-08-31","open":128.46,"close":129.04,"last":129.04,"volume":225702688}]
_q,_qd=F.apply_split_adjustment(_aapl_raw,"usaapl",mode="qfq")
check("AAPL前复权:历史价÷4量×4", _qd and abs(_q[0]["close"]-124.8075)<1e-3
      and _q[0]["volume"]==46907479*4)
_h,_hd=F.apply_split_adjustment(_aapl_raw,"usaapl",mode="hfq")
check("AAPL后复权:生效后价×4量÷4", _hd and abs(_h[1]["close"]-516.16)<1e-3
      and _h[1]["volume"]==225702688//4)
_r,_rd=F.apply_split_adjustment(_aapl_raw,"usaapl",mode="raw")
check("AAPL除权:原样保留断崖", not _rd and abs(_r[1]["close"]-129.04)<1e-6)
check("拆股表含AAPL", "usaapl" in F.KNOWN_SPLITS and ("2020-08-31",4) in F.KNOWN_SPLITS["usaapl"])
# 通用 secid 覆盖 A/H/US
check("三档secid覆盖A/H/US", F._kline_secids("sh601318")==["1.601318"]
      and F._kline_secids("hk00700")==["116.00700"]
      and F._kline_secids("usNVDA")[0]=="105.NVDA")
# 缓存读写（临时目录隔离）
with _tf.TemporaryDirectory() as _td:
    _old_cache = F.KLINE_CACHE_DIR
    F.KLINE_CACHE_DIR = Path(_td)
    try:
        check("缓存未命中返回None", F.load_kline_cache("hfq","usaapl") is None)
        _five=_aapl_raw + [{"date":"2020-09-0"+str(i),"open":130.0,"close":131.0+i,
                            "last":131.0+i,"high":132.0,"low":129.0,"volume":1e8} for i in range(1,4)]
        F.save_kline_cache("hfq","usaapl",_five,source="test")
        _hit=F.load_kline_cache("hfq","usaapl")
        check("缓存命中返回原数据", _hit is not None and len(_hit)==5)
    finally:
        F.KLINE_CACHE_DIR = _old_cache

# 档位互转（经 raw 中转，本地零网络兜底）
_qraw,_qc=F.convert_kline_mode(_aapl_raw,"usaapl","raw","qfq")
check("本地raw→qfq换算", _qc and abs(_qraw[0]["close"]-124.8075)<1e-3)
_hraw,_hc=F.convert_kline_mode(_aapl_raw,"usaapl","raw","hfq")
# 后复权以最早为基准，全部历史拆股累乘（AAPL 2020×4 + 2014×7 = ×28），
# 绝对值基准无意义，关键是跨拆股日曲线连续（比值≈1，而非 raw 的 0.258 断崖）。
check("本地raw→hfq换算(曲线连续)", _hc
      and 0.9 < _hraw[1]["close"]/_hraw[0]["close"] < 1.1)
# qfq→hfq 只差全局常数（≈16倍：4×4，AAPL两次拆股中数据范围只含2020一次→4倍）
_q2h,_ch=F.convert_kline_mode(_qraw,"usaapl","qfq","hfq")
check("本地qfq→hfq互转", _ch and abs(_q2h[1]["close"]/_q2h[0]["close"] - 129.04/124.8075) < 0.02)
check("无拆股标的互转不变", not F.convert_kline_mode(_aapl_raw,"usfake","raw","hfq")[1])

# v3.45 档位自愈：并发 full 轮用旧 payload 覆盖切档结果时，rebuild 入口按
# .kline_mode + 三档缓存把 mcp_raw 纠正回来；且已对齐时零写入。
with _tf.TemporaryDirectory() as _td2:
    _root = Path(_td2)
    _old = (F.RAW_DIR, F.KLINE_CACHE_DIR, F.KLINE_MODE_FILE, F._bridge_meta)
    F.RAW_DIR = _root / "mcp_raw"; F.RAW_DIR.mkdir()
    F.KLINE_CACHE_DIR = _root / "kline_cache"
    F.KLINE_MODE_FILE = _root / ".kline_mode"
    F._bridge_meta = lambda: ({"usnvda": []}, {})
    try:
        import json as _json
        F.KLINE_MODE_FILE.write_text("hfq")
        _stale = [{"date": "2024-06-0" + str(i), "open": 120.0, "close": 120.0 + i,
                   "last": 120.0 + i, "high": 121.0, "low": 119.0, "volume": 1e8}
                  for i in range(5, 10)]
        _target = [dict(x, close=x["close"] * 480.0, last=x["last"] * 480.0) for x in _stale]
        (F.RAW_DIR / "usnvda.json").write_text(_json.dumps(
            {"code": "usnvda", "kline_mode": "qfq", "kline": {"nodes": _stale}}))
        F.save_kline_cache("hfq", "usnvda", _target, source="test")
        _n = F.align_kline_mode_to_raw()
        _rec = _json.loads((F.RAW_DIR / "usnvda.json").read_text())
        check("档位自愈:按.kline_mode把mcp_raw纠正到目标档",
              _n == 1 and _rec.get("kline_mode") == "hfq"
              and abs(_rec["kline"]["nodes"][0]["close"] - _target[0]["close"]) < 1e-6)
        check("档位自愈幂等:已对齐时零写入", F.align_kline_mode_to_raw() == 0)
    finally:
        F.RAW_DIR, F.KLINE_CACHE_DIR, F.KLINE_MODE_FILE, F._bridge_meta = _old

# v3.46：集合竞价虚拟撮合价过滤（网易 173.7 假价复现）
_auction = [""] * 50
_auction[1], _auction[3], _auction[4] = "网易", "173.7", "165.5"
_auction[5], _auction[33], _auction[34] = "0", "0", "0"   # 开高低全 0
_auction[30], _auction[31], _auction[32] = "2026-12-09 09:15:26", "8.2", "4.95"
_auction[36], _auction[37] = "259700", "42980350"
_snap = F.parse_snapshot("hk09999", _auction)
check("竞价假价:开高低全0且price≠prev时回退昨收",
      _snap["price"] == 165.5 and _snap["change"] == 0.0
      and _snap["change_percent"] == 0.0 and _snap["volume"] == 0,
      str(_snap))
_normal = list(_auction)
_normal[5], _normal[33], _normal[34] = "165.5", "166.0", "165.0"
_snap2 = F.parse_snapshot("hk09999", _normal)
check("正常报价:开高低有效时不改动", _snap2["price"] == 173.7 and _snap2["volume"] == 259700)
_us = list(_auction)   # 美股盘前开盘价可能为0但保留美股语义
_snap3 = F.parse_snapshot("usntes", _us)
check("美股不走竞价过滤", _snap3["price"] == 173.7)
_susp = list(_auction)  # 停牌：price==prev 不受影响
_susp[3] = "165.5"
check("停牌股price==prev不受影响", F.parse_snapshot("hk09999", _susp)["price"] == 165.5)

print(f"\n结果: {P} PASS / {FA} FAIL")
sys.exit(0 if FA == 0 else 1)
