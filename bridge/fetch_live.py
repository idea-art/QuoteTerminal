#!/usr/bin/env python3
"""fetch_live.py — 用腾讯公开行情网页接口取代 MCP，抓取自选股快照/K线/分时。

数据源（公开、免鉴权的行情网页接口，与腾讯自选股同源）：
  - 实时快照: https://qt.gtimg.cn/q=<code,...>            （GBK，~ 分隔）
  - 日K线:     https://web.ifzq.gtimg.cn/appstock/app/fqkline/get
  - 分时:      https://web.ifzq.gtimg.cn/appstock/app/minute/query

写出的 raw 文件与既有 MCP raw 格式完全一致，直接复用 ingest.py + build_bridge.py，
SwiftUI App 通过文件监视自动热更新。整个链路不依赖任何会话凭证。

用法：
  python3 bridge/fetch_live.py --mode snapshot        # 只刷快照（轻量，适合高频）
  python3 bridge/fetch_live.py --mode full            # 快照 + 补齐所有缺失的 K线/分时
  python3 bridge/fetch_live.py --mode full --loop 15  # 启动后全量补齐，此后每 15 秒刷快照
  python3 bridge/fetch_live.py --codes hk00700,sh600519 --mode snapshot
"""
import argparse
import json
import os
import re
import signal
import subprocess
import sys
import time
from collections import Counter
from datetime import datetime, timedelta, timezone
from pathlib import Path
import urllib.request

# ---- 统一日志时间戳（v2.66）----
# 所有 stdout/stderr 输出在写入时自动补 [YYYY-MM-DDTHH:MM:SS+08:00] 前缀，
# 包括本文件、被 import 的模块（tv_kline / backup_kline / obs ...）以及 traceback。
# 用流包装而不是逐条改 print：覆盖面完整，后续新增日志天然带时间戳。
_LOG_DATE_RE = re.compile(r"^\[(\d{4})-(\d{2})-(\d{2})")


def _log_stamp():
    return datetime.now().astimezone().isoformat(timespec="seconds")


class _TimestampedStream:
    """文本流包装器：每行首部插入本地时间戳；已有完整日期时间戳的行不重复添加。

    print() 通常分多次 write（内容 + '\n'），因此必须跨调用记住是否处于行首。
    空行不加前缀，避免日志被无意义的时间戳刷屏；多行 traceback 则逐行打点。
    """

    def __init__(self, stream):
        self._stream = stream
        self._at_line_start = True

    def write(self, text):
        if not text:
            return 0
        out = []
        for chunk in text.splitlines(keepends=True):
            if self._at_line_start and chunk and chunk not in ("\n", "\r\n"):
                if not _LOG_DATE_RE.match(chunk):
                    out.append("[" + _log_stamp() + "] ")
                self._at_line_start = False
            out.append(chunk)
            if chunk.endswith("\n"):
                self._at_line_start = True
        self._stream.write("".join(out))
        return len(text)

    def writelines(self, lines):
        for line in lines:
            self.write(line)

    def flush(self):
        return self._stream.flush()

    def __getattr__(self, name):
        # fileno / reconfigure / encoding / isatty / name 等全部透传给底层流，
        # App 传入的 FileHandle fd 与 line_buffering 行为保持不变。
        return getattr(self._stream, name)


sys.stdout = _TimestampedStream(sys.stdout)
sys.stderr = _TimestampedStream(sys.stderr)

from atomic_io import atomic_write_json
from market_status import compute as compute_market_status

# v2.50：SQLite 数据层双写（清单+K线真相源）。导入失败时 sqlite_store=None，
# 主链路继续写 JSON，功能零损失——SQLite 是增强，不是依赖。
try:
    import sqlite_store as _sqlite
except Exception as _se:
    _sqlite = None
    print(f"  ! sqlite 数据层不可用，降级为纯 JSON: {_se}", file=sys.stderr)

# v2.52：结构化日志 + 数据质量闸门（旁路增强，导入失败时主链路零损失）。
try:
    from obs import log as _obs_log
except Exception:
    def _obs_log(*args, **kwargs):
        pass
try:
    from data_quality import guard_bars as _guard_bars
except Exception:
    _guard_bars = None

HERE = Path(__file__).resolve().parent
BRIDGE_DIR = HERE.parent
RAW_DIR = HERE / "mcp_raw"
UA = {"User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36"}

SNAPSHOT_URL = "https://qt.gtimg.cn/q={codes}"
KLINE_URL = "https://web.ifzq.gtimg.cn/appstock/app/fqkline/get?param={code},day,,,{limit},qfq"
MINUTE_URL = "https://web.ifzq.gtimg.cn/appstock/app/minute/query?code={code}"
# v3.42：腾讯 fqkline 的 qfq 参数只对 A 股真正生效；美股/港股返回的是不复权 day，
# 导致 NVDA 2024-06 拆股处出现 10 倍假跌崖。东财 push2his fqt=1（前复权）实测连续，
# 且 beg=0&lmt=100000 可一次拉全历史（NVDA 1999-2026 共 7012 根）。
# 注意：精简 UA（无 Referer）会被东财 RemoteDisconnected，必须带完整 UA + Referer。
EM_KLINE_HOSTS = ("push2his.eastmoney.com", "33.push2his.eastmoney.com",
                  "63.push2his.eastmoney.com")
# v3.43：fqt 参数化（0=不复权/除权, 1=前复权, 2=后复权），由档位状态驱动。
EM_KLINE_PATH = ("/api/qt/stock/kline/get?secid={secid}&klt=101&fqt={fqt}"
                 "&end=20500101&lmt={limit}"
                 "&fields1=f1,f2,f3,f4,f5,f6&fields2=f51,f52,f53,f54,f55,f56"
                 "&ut=f057cbcbce2a86e2866ab8877db1d059")
# v3.43：K 线复权档位（全局）。qfq=前复权(默认) / hfq=后复权 / raw=除权不复权。
# 档位状态存独立文件（不放 bridge.json），因为 full 轮重建会覆盖 bridge，但不会碰它。
KLINE_MODES = ("qfq", "hfq", "raw")
DEFAULT_KLINE_MODE = "qfq"
MODE_TO_FQT = {"qfq": 1, "hfq": 2, "raw": 0}
KLINE_MODE_FILE = HERE / ".kline_mode"        # 单行文本：qfq / hfq / raw
KLINE_CACHE_DIR = HERE / "kline_cache"         # kline_cache/{mode}/{code}.json
EM_UA = {"User-Agent": ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
                        "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36"),
         "Referer": "https://quote.eastmoney.com"}
# v3.40：腾讯 ifzq 分时端点 2026-12 起被自家 WAF 拦截（HTTP 501，跳转 waf.tencent.com），
# 分时长期停在开盘最初几分钟。东财 trends2 当日分时实测可用（A股/港股/美股均通），
# 作为备源：腾讯失败或点数不足时自动接管。字段 f51..f58 = 时间,价,开,高,低,分钟量,分钟额,均价。
EM_MINUTE_HOSTS = ("33.push2.eastmoney.com", "push2his.eastmoney.com",
                   "push2delay.eastmoney.com")
EM_MINUTE_PATH = ("/api/qt/stock/trends2/get?secid={secid}"
                  "&fields1=f1,f2,f3&fields2=f51,f52,f53,f54,f55,f56,f57,f58"
                  "&ndays=1&iscr=0")
# 个股相关新闻（腾讯证券 gu.qq.com 同源接口）：返回 title/time/src/url。
NEWS_URL = ("https://proxy.finance.qq.com/ifzqgtimg/appstock/news/info/search"
            "?_appver=1.0&page=1&symbol={code}&n={n}&type=2")
NEWS_LIMIT = 10                 # 每只标的默认展示的最新新闻条数
NEWS_TTL = 300                  # 新闻缓存 5 分钟；非高频数据，避免 15s 刷新密集请求被限流
NEWS_CACHE = HERE / "_news_cache.json"

# ---- 大宗 / 外汇 / 利率 / 指数（v2.47）----
# 目录与 Swift BulkCatalog 共享同一份 JSON（唯一真相源，避免两份硬编码漂移）。
# 每个标的分散在不同公开源：腾讯 hf_ 期货、新浪 fx_/gds_/hf_、东财 UDI、
# 腾讯标准 ~ 格式（逆回购/指数/美股ETF）。按 source 分组批量拉取，减少请求数。
BULK_CATALOG_PATH = HERE / "bulk_catalog.json"
SINA_QUOTE_URL = "https://hq.sinajs.cn/list={codes}"          # GB18030
EM_QUOTE_URL = ("https://push2.eastmoney.com/api/qt/stock/get"
                "?secid={secid}&fields=f43,f44,f45,f46,f57,f58,f169,f170,f60")

# ---- refresher.log 保留策略：只保留最近 N 天，避免常驻进程日积月累撑爆磁盘 ----
# 日志由 App 以 FileHandle 交给本进程做 stdout/stderr（独占写），因此只能**原地**裁剪、
# 保持 inode 不变——若用 os.replace 换 inode，App 的 fd 仍指向旧文件，后续日志会写丢。
LOG_KEEP_DAYS = 3


def _line_date(line):
    """从日志行首的 [YYYY-MM-DDTHH:MM:SS+08:00] 解析日期；无/坏时间戳返回 None。"""
    m = _LOG_DATE_RE.match(line)
    if not m:
        return None
    try:
        return datetime(int(m.group(1)), int(m.group(2)), int(m.group(3))).date()
    except ValueError:
        return None


def compute_prune_start(lines, cutoff_date):
    """纯函数：给定按时间正序的行列表和保留起始日期，返回应保留的第一行索引。

    v2.66 起每行日志都自带完整时间戳，因此逐行**按自身时间戳**判定归属日期，
    不再依赖「最近锚点」推测。仅时间 `[14:27:49]` / 无时间戳的历史行仍用
    上方最近一个完整日期作为回退（兼容升级前的旧日志），避免误判为最新而留下。
    遇到第一个归属日期 >= cutoff_date 的行即为保留起点；全都不满足返回 len(lines)。
    """
    anchor = None
    for i, line in enumerate(lines):
        d = _line_date(line)
        if d is not None:
            anchor = d          # 自身时间戳优先，同时更新老行的回退锚点
        elif anchor is not None:
            d = anchor          # 老日志：跟随上方最近的日期行
        if d is not None and d >= cutoff_date:
            return i
    return len(lines)


def prune_refresher_log(log_path, keep_days=LOG_KEEP_DAYS):
    """原地裁剪 refresher.log 中超过 keep_days 的行，保留 inode。失败静默。

    log_path 由 App 通过 --log-path 显式传入（sys.stdout.name 在重定向后是 '<stdout>'，
    拿不到真实路径）。在 main() 启动、任何 print 之前调用：此时 stdout/stderr 已被 App
    指向同一文件，原地 ftruncate+重写，offset 由本进程掌控，不会写丢。
    返回 (删除行数, 保留行数)；无有效路径时返回 (0,0) 跳过。
    """
    try:
        path = str(log_path) if log_path else ""
        if not path or not os.path.isfile(path):
            return (0, 0)  # 终端直跑无 --log-path，跳过
        raw = open(path, "r", encoding="utf-8", errors="replace").read()
        lines = raw.splitlines(keepends=True)
        if len(lines) < 5000:
            return (0, len(lines))  # 小日志无需裁剪，省去 IO
        cutoff = (datetime.now().astimezone() - timedelta(days=keep_days)).date()
        start = compute_prune_start(lines, cutoff)
        if start <= 0 or start >= len(lines):
            return (0, len(lines))  # 无需裁剪（0=都该留但被 5000 行门槛挡住 / 全该删则保守不动）
        kept = "".join(lines[start:])
        with open(path, "r+b") as f:
            f.seek(0)
            f.write(kept.encode("utf-8", errors="replace"))
            f.truncate()
        # ftruncate 只缩短文件，不会回退其它 fd 的写 offset。App 的 FileHandle
        # 在启动时已 seekToEnd，若不复位，下一次 print 会从旧 offset 落盘并留下
        # NUL 空洞。裁剪成功后把 stdout/stderr 的 fd 对齐到新文件末尾。
        for stream in (sys.stdout, sys.stderr):
            try:
                stream.flush()
                os.lseek(stream.fileno(), 0, os.SEEK_END)
            except Exception:
                pass
        return (start, len(lines) - start)
    except Exception:
        return (0, 0)


def _run_script(script_path):
    """运行 bridge 配套脚本，逐行转发其输出到本进程 stdout（自动带时间戳）。

    子进程若直接继承 App 交给刷新器的 fd，输出会绕过本进程的流包装器，
    在 refresher.log 里留下无时间戳的裸行。这里捕获后经 print 统一转发；
    stderr 合并进 stdout，失败仍抛 CalledProcessError 保持原语义。
    """
    proc = subprocess.run(
        [sys.executable, str(script_path)], cwd=BRIDGE_DIR,
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        text=True, encoding="utf-8", errors="replace")
    for line in (proc.stdout or "").splitlines():
        print(line)
    if proc.returncode != 0:
        raise subprocess.CalledProcessError(proc.returncode, proc.args)


def load_bulk_catalog():
    """读共享目录 → {内部码: {source, symbol, name, category}}；无文件返回空。"""
    if not BULK_CATALOG_PATH.exists():
        return {}
    try:
        obj = json.loads(BULK_CATALOG_PATH.read_text(encoding="utf-8"))
    except Exception:
        return {}
    out = {}
    for inst in obj.get("instruments", []):
        c = str(inst.get("code", "")).lower()
        if c:
            out[c] = {
                "source": inst.get("source", ""),
                "symbol": inst.get("symbol", ""),
                "name": inst.get("name", ""),
                "category": inst.get("category", ""),
                # v2.48：TradingView 日K候选符号（仅补历史K线，实时快照仍走 source）。
                "tv": [str(s) for s in (inst.get("tv") or []) if s],
                # TradingView K线单位 → App 显示单位系数（缺省 1，直接沿用原生报价）。
                "tv_scale": float(inst.get("tvScale", 1) or 1),
                # 单位换算：日元/人民币源为 1 日元(0.04)，按截图显示为 100 日元(4.20)；
                # 纽约铜 hf_HG 源为美分/磅(554)，按截图显示为美元/磅(5.54)。
                # 注意 scale 只作用于源站快照，TradingView K线按其原生报价使用。
                "scale": float(inst.get("scale", 1) or 1),
            }
    return out


BULK_CATALOG = load_bulk_catalog()


def is_bulk(code):
    low = str(code).lower()
    return low.startswith("cm") and low in BULK_CATALOG

# 日K历史长度：接口上限约 2000 根（≈8年）。拉长后可聚合出足量周/月K，
# 使各周期默认都显示约 60 根，视觉间距密度一致。
KLINE_LIMIT = 2000
# 短历史升级标记：记录已尝试重拉过的标的，避免接口本身历史很短时每轮无效请求。
KLINE_UPGRADE_MARK = HERE / "_kline_upgraded.json"
# 低于此根数且未升级过的标的，视为可能残留旧数据源的短历史，重拉一次完整历史。
KLINE_SHORT_THRESHOLD = 300

# 分时新鲜度：分时是日内数据，必须在交易日跟随快照更新，否则会残留上一交易日
# 的整日曲线（末点时间落在 11:30/13:00），与当日实时快照错配（交叉校验偏离>2%）。
# 策略：跨日（raw.date != 今日）强制重拉；盘中按 TTL 定期刷新（让曲线随交易推进）；
# 美股无有效分时跳过。盘中 60s、非交易时段 300s，避免休市期无谓请求。
MINUTE_TTL_OPEN = 60
MINUTE_TTL_CLOSED = 300
# 分时空转退避：部分标的（如恒生国企指数 hkHSCEI）腾讯接口本身不返回有效分时，
# raw 长期只有 1 个点，若每轮按"缺失"重拉会每 15s 发一次无效请求。
# 参照 KLINE_UPGRADE_MARK：连续拉不足即指数退避，跨日自动重置，拉足即清除。
MINUTE_MIN_POINTS = 5           # 低于此点数视为无有效分时
MINUTE_NO_DATA_MARK = HERE / "_minute_no_data.json"
MINUTE_BACKOFF_BASE = 300       # 首次退避 5 分钟
# v3.41：封顶从 30 分钟降到 5 分钟。原值会让"偶发抓不到的热门股"（如 hk00700
# 连吃几次东财断连）长时间停在旧分时；5 分钟既能抑制空转，又保证接口恢复后
# 快速自愈（实测东财断连是分钟级抖动，不是持续不可用）。
MINUTE_BACKOFF_MAX = 300        # 封顶 5 分钟

# v2.64 标的级无数据退避（K线 / 报价）：
# 部分大宗标的（cmautd / cmau9999）在所有数据源都查不到 K线，cmdxy 报价接口恒失败。
# 旧逻辑只在成功时写升级标记，失败不记账 → 每轮快照重跑完整 5 层降级链，
# 实测 3 小时累计 5000+ 次 K线 + 1200+ 次报价无效请求，启动全量补齐被拖慢数分钟。
# 边界：连续 NO_DATA_FAIL_LIMIT 次"全链耗尽仍无数据"后进入退避窗口，窗口内零请求跳过；
# 退避时长按 NO_DATA_BACKOFFS 指数递增并封顶；成功即清零，跨日重置给新交易日一次机会。
# 与 backup_kline.py 的源级熔断（kline.breaker）不同：这是标的级，两者互不冲突。
KLINE_NO_DATA_MARK = HERE / "_kline_no_data.json"
QUOTE_NO_DATA_MARK = HERE / "_quote_no_data.json"
NO_DATA_FAIL_LIMIT = 3                       # 连续失败 3 次后进入退避
NO_DATA_BACKOFFS = [300, 900, 3600, 21600]   # 5min → 15min → 60min → 6h 封顶

# ---- 双通道：高频轻量补丁 vs 低频全量 ----
# 每 15s 的快照轮只有 quotes(约 6KB) 在变，而 bridge.json 里 klines 占 2.77MB(95%)
# 且几乎不变。把高频数据拆到 live.json（约 130KB），App 增量 patch 不清 K线缓存；
# bridge.json 只在增删自选 / K线上新时重建，避免每轮全量写 + 全量 decode。
LIVE_PATCH = HERE / "live.json"   # 与 bridge.json 同目录（HERE = bridge/）
CODES_STATE = HERE / "_codes_state.json"   # 持久化的自选集合，跨进程检测增删自选
# 即时刷新标记：Swift 增删自选后写一个含新 code 的标记文件，常驻进程在每秒检查点
# 立即检测到 → 立刻跑一轮 full 补齐新股 K 线/分时，无需等待 15s 轮询。
REFRESH_SIGNAL = HERE / "_refresh_signal.json"


def _load_live():
    """读现有轻量补丁作为基线；缺失/损坏时返回空字典，由全量重建补齐。"""
    if LIVE_PATCH.exists():
        try:
            return json.loads(LIVE_PATCH.read_text(encoding="utf-8")) or {}
        except Exception:
            pass
    return {}


def minute_to_points(mentry):
    """把 raw 的分时字符串行 "HHMM p cv ca" 转成 bridge 结构化点。
    与 build_bridge.py 的转换规则保持一致。"""
    rows = (mentry.get("data") or {}).get("data") or []
    pts = []
    for line in rows:
        parts = line.split()
        if len(parts) < 4:
            continue
        pts.append({"t": parts[0], "p": fnum(parts[1]),
                    "cv": fnum(parts[2]), "ca": fnum(parts[3])})
    return pts


def minute_points_from_raw(code):
    """从单个 raw 文件读取并转换某标的的分时（只在分时刷新时调用，成本极低）。"""
    p = RAW_DIR / f"{code}.json"
    if not p.exists():
        return None
    try:
        rec = json.loads(p.read_text(encoding="utf-8"))
    except Exception:
        return None
    mentry = ((rec.get("minute") or {}).get(code) or {})
    return minute_to_points(mentry)


def write_live_patch(quotes, captured_at, minute_updates=None, news=None,
                     kline_revision=None, kline_codes=None):
    """原子写轻量补丁：完整覆盖 quotes/captured_at，按需更新 minutes/news。
    minutes/news 未提供时沿用基线（避免每轮读大文件），并过滤已删除的标的。
    kline_revision 仅在盘中 K线尾根实际变化时写入，App 据此清对应标的的 K线缓存。"""
    live = _load_live()
    live["captured_at"] = captured_at
    live["source"] = "腾讯公开行情接口"
    live["market_status"] = compute_market_status()
    live["quotes"] = quotes
    minutes = dict(live.get("minutes") or {})
    if minute_updates:
        minutes.update(minute_updates)
    # v3.18：不能用「本轮抓到的 quotes」过滤分时——单标的报价抓取失败就会让它的
    # 分时从 live.json 消失，Swift applyLivePatch 全量替换后 UI 分时曲线直接空白。
    # 删除自选的分时清理由 run_watch_change 的 delete 分支显式 pop，这里只做累加。
    live["minutes"] = minutes
    if news is not None:
        live["news"] = news
    if kline_revision is not None:
        live["kline_revision"] = int(kline_revision)
        live["kline_codes"] = [str(c) for c in (kline_codes or [])]
    atomic_write_json(LIVE_PATCH, live, compact=True)


def http_get(url, decode="utf-8", retries=2):
    """v3.18：临时网络抖动（SSL EOF / 超时）重试，避免一次失败整轮零写盘。
    最后一次仍失败则抛出，由主循环统一计数与告警。"""
    last = None
    for attempt in range(retries + 1):
        try:
            req = urllib.request.Request(url, headers=UA)
            return urllib.request.urlopen(req, timeout=15).read().decode(decode, "ignore")
        except Exception as e:
            last = e
            if attempt < retries:
                time.sleep(0.3 * (attempt + 1))
    raise last


def fnum(x, default=0.0):
    try:
        return float(x)
    except (TypeError, ValueError):
        return default


# v3.48：港股字母指数在腾讯接口是大小写敏感的——hkHSCEI 正常返回、hkhscei 返回
# v_pv_none_match。sanitize_codes() 统一小写化后必须在这里把指数码规范回标准大小写。
HK_INDEX_SYMBOLS = ("HSI", "HSCEI", "HSTECH", "HSCCI", "HSAHP")


def canonical_code(code):
    """接口要求美股 ticker 大写（usAAPL）；应用里存的是小写 usaapl。
    裸 ticker（如 ANT / aapl）补 us 前缀，避免直接输入代码时请求无市场前缀而返回空。
    注意：带市场前缀的代码（如 hkHSCEI 国企指数、hk00700）不得误补 us——
    否则 hkHSCEI→usHKHSCEI 返回空，导致该标的报价永久停留旧值。
    v3.48：港股字母指数还需还原标准大写，否则 sanitize_codes 的小写化会让腾讯返回空，
    国企指数报价自 11-27 起永久停更（实测 hkhscei → v_pv_none_match）。"""
    low = code.lower()
    # 大宗内部码（cm…）由 fetch_bulk_quotes 按目录 source 分派，不走此处。
    if is_bulk(code):
        return BULK_CATALOG.get(low, {}).get("symbol", code)
    if low.startswith("us") and len(code) > 2:
        return "us" + code[2:].upper()
    # 已有明确市场前缀（沪深港/北交所/指数）的代码原样返回，不当作裸 ticker。
    # 港股字母指数例外：还原标准大写；纯数字代码（hk00700）不受影响。
    if low.startswith(("hk", "sh", "sz", "bj")):
        if low.startswith("hk"):
            suffix = code[2:].upper()
            if suffix in HK_INDEX_SYMBOLS:
                return "hk" + suffix
        return code
    # v3.18：仅 ASCII 字母才算裸美股 ticker。中文 `isalpha()` 也为 True，
    # 曾把「小鹏」变成「us小鹏」写进 URL → ASCII 编码异常整轮停更。
    if code.isascii() and code.isalpha():
        return "us" + code.upper()
    return code


def norm_time(t):
    t = (t or "").strip()
    m = re.match(r"(\d{4})-?(\d{2})-?(\d{2})[\s]+(\d{2}):(\d{2}):(\d{2})", t)
    if m:
        return f"{m.group(1)}-{m.group(2)}-{m.group(3)} {m.group(4)}:{m.group(5)}:{m.group(6)}"
    m = re.match(r"(\d{4})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})", t)
    if m:
        return f"{m.group(1)}-{m.group(2)}-{m.group(3)} {m.group(4)}:{m.group(5)}:{m.group(6)}"
    return t


# v3.49：港股实时行情（新浪 rt_hk 通道）。
# 腾讯 qt.gtimg.cn 港图为 15 分钟延时（盘中实测 09:58 系统 / 09:43 行情），
# 新浪普通 hk 接口同样延时，但 rt_hk 前缀为实时专用（实测时间戳跟随实时钟，延迟 1-2 秒），
# 免费、无需 key。抓 rt_hk 实时数据覆盖腾讯快照的港股字段，parse_snapshot 无需改动。
# 新浪失败静默回退腾讯延时源，保证兜底不中断。A 股/美股仍走腾讯（本就实时）。
SINA_RT = "https://hq.sinajs.cn/list={codes}"


def sina_rt_quotes(hk_codes):
    """抓新浪 rt_hk 实时行情，返回 {code: {字段}}。失败返回 {}（触发回退）。"""
    if not hk_codes:
        return {}
    codes_param = ",".join("rt_" + c for c in hk_codes)
    req = urllib.request.Request(SINA_RT.format(codes=codes_param), headers={
        "User-Agent": UA.get("User-Agent", "Mozilla/5.0"),
        "Referer": "https://finance.sina.com.cn",
    })
    try:
        text = urllib.request.urlopen(req, timeout=8).read().decode("gbk", "ignore")
    except Exception:
        return {}
    out = {}
    for m in re.finditer(r'hq_str_rt_(hk[A-Za-z0-9]+)="([^"]*)"', text):
        code, val = m.group(1), m.group(2)
        f = val.split(",")
        if len(f) < 19 or not f[6]:
            continue
        try:
            price = float(f[6])
            if price <= 0:
                continue
            out[code] = {
                "prev": f[3], "open": f[2], "high": f[4], "low": f[5],
                "price": price, "change": f[7], "pct": f[8],
                "amount": f[11], "volume": f[12], "date": f[17], "time": f[18],
            }
        except (ValueError, IndexError):
            continue
    return out


def merge_rt_into_tencent_text(tencent_text, rt_map):
    """把新浪 rt_hk 实时字段覆盖到腾讯快照文本，返回同格式文本供 parse_snapshot 直接解析。
    腾讯字段：3现价 4昨收 5开盘 30时间 31涨跌 32涨跌% 33最高 34最低 36成交量 37成交额。
    只覆盖已验证可靠字段；市值/PE/PB 等港股索引不一的字段保留腾讯原值，不硬套。"""
    def repl(m):
        code, body = m.group(1), m.group(2)
        rt = rt_map.get(code)
        if not rt:
            return m.group(0)
        a = body.split("~")
        if len(a) < 35:
            return m.group(0)
        a[3] = str(rt["price"])
        a[4] = str(rt["prev"])
        a[5] = str(rt["open"])
        a[31] = str(rt["change"])
        a[32] = str(rt["pct"])
        a[33] = str(rt["high"])
        a[34] = str(rt["low"])
        a[30] = (rt["date"] + " " + rt["time"]).strip()
        try:
            a[36] = str(rt["volume"])
            a[37] = str(rt["amount"])
        except Exception:
            pass
        return 'v_' + code + '="' + "~".join(a) + '"'
    return re.sub(r'v_(hk[A-Za-z0-9]+)="([^"]*)"', repl, tencent_text)


def parse_snapshot(code, v):
    """把 qt.gtimg.cn 的 ~ 分隔字段归一化为现有 payload 的 quote 结构。"""
    def at(i):
        return v[i] if i < len(v) else ""

    price = fnum(at(3))
    prev = fnum(at(4))
    # PB：沪深在 [46]（数字），港美股 [46] 是英文名，PB 在 [47]。
    pb = fnum(at(46), -1)
    if pb <= 0:
        pb = fnum(at(47), 0)
    # 成交额：沪深 [37] 单位为万元，港美股已是元，统一到元。
    amount = fnum(at(37))
    if code[:2] in ("sh", "sz") and 0 < amount < 1e7:
        amount *= 10000
    snap = {
        "code": code,
        "name": at(1),
        "price": price,
        "prev_close": prev,
        "open": fnum(at(5)),
        "high": fnum(at(33)),
        "low": fnum(at(34)),
        "volume": int(fnum(at(36))),
        "amount": amount,
        "change": fnum(at(31)),
        "change_percent": fnum(at(32)),
        "turnover_rate": fnum(at(38)),
        "pe_ratio": fnum(at(39)),
        "pb_ratio": pb,
        "market_cap": fnum(at(45)),
        "time": norm_time(at(30)),
    }
    # v3.46：集合竞价期间腾讯对沪深港返回「虚拟撮合价」——price 偏离 prev_close，
    # 但 open/high/low 全为 0（尚未正式开盘）。该价不是成交价，且 full 轮会把它
    # 写进 payload/bridge.json 基线，污染数据源（实测网易 173.7 vs 真实开盘 165.5）。
    # 判据：仅沪深港 + 开高低全 0 + price≠prev 时回退到昨收；停牌股 price==prev 不受影响；
    # 美股盘前返回的是上一交易日完整 snapshot（open>0），同样不受影响。
    if (code[:2] in ("hk", "sh", "sz", "bj")
            and snap["open"] == 0 and snap["high"] == 0 and snap["low"] == 0
            and prev > 0 and abs(price - prev) > 1e-9):
        snap["price"] = prev
        snap["change"] = 0.0
        snap["change_percent"] = 0.0
        snap["volume"] = 0
        snap["amount"] = 0.0
    return snap


def _bulk_quote(code, name, price, prev, change, pct, high=0.0, low=0.0,
                open_=0.0, volume=0, amount=0.0, t=""):
    """统一大宗 quote 结构，字段与 build_bridge.py 期望完全对齐。"""
    return {
        "code": code, "name": name, "price": fnum(price), "prev_close": fnum(prev),
        "open": fnum(open_), "high": fnum(high), "low": fnum(low),
        "volume": int(fnum(volume)), "amount": fnum(amount),
        "change": fnum(change), "change_percent": fnum(pct),
        "turnover_rate": 0.0, "pe_ratio": 0.0, "pb_ratio": 0.0,
        "market_cap": 0.0, "time": norm_time(t),
    }


def _pct_from(price, prev):
    prev = fnum(prev)
    return (fnum(price) - prev) / prev * 100 if prev else 0.0


def parse_tencent_hf(code, body):
    """腾讯 hf_ 期货逗号格式：
    hf_OIL="92.59,0.66,92.54,92.64,93.07,90.06,07:00:00,91.98,92.38,0,1,1,日期,名称"
    位置：0现价 1涨幅% 2买价 3卖价 4最高 5最低 6时间 7昨收 8开盘 13名称
    注意接口的涨幅%字段(1)与现价对昨收计算可能有微小差异，优先用接口值。"""
    f = body.split(",")
    if len(f) < 9:
        return None
    price, prev = fnum(f[0]), fnum(f[7])
    pct = fnum(f[1]) if abs(fnum(f[1])) > 0 else _pct_from(price, prev)
    return _bulk_quote(code, f[13] if len(f) > 13 else code, price, prev,
                       price - prev, pct, f[4], f[5], f[8], t=f[6])


def parse_sina_fx(code, body):
    """新浪 fx_s 外汇 GB18030 逗号格式：
    fx_susdcny="03:00:00,6.6714,6.6723,6.6714,136,6.677,6.681,6.6674,6.6714,在岸人民币,涨幅,涨跌,.."
    位置：0时间 1现价 2买价 3卖价 5昨收 6最高 7最低 9名称 10涨幅% 11涨跌额
    在岸人民币(usdcny)的涨幅字段可能为 0，此时用 现价vs昨收 计算。"""
    f = body.split(",")
    if len(f) < 10:
        return None
    price, prev = fnum(f[1]), fnum(f[5])
    chg = fnum(f[11]) if len(f) > 11 else 0.0
    pct = fnum(f[10]) if abs(fnum(f[10])) > 0 else _pct_from(price, prev)
    return _bulk_quote(code, f[9], price, prev, chg, pct, f[6], f[7], f[1], t=f[0])


def parse_sina_gds(code, body):
    """新浪 gds_ 上金所贵金属：
    gds_AU9999="755.01,0,755.01,765.98,773.50,755.01,02:30:00,764.55,770.50,8998,16,2,日期,沪金99"
    位置：0现价 4最高 5最低 6时间 7昨收 8开盘 13名称"""
    f = body.split(",")
    if len(f) < 9:
        return None
    price, prev = fnum(f[0]), fnum(f[7])
    return _bulk_quote(code, f[13] if len(f) > 13 else code, price, prev,
                       price - prev, _pct_from(price, prev), f[4], f[5], f[8], t=f[6])


def fetch_em_quote(code, symbol):
    """东财美元指数 UDI：f43/f60 为放大 100 倍的价格，f170 为放大 100 倍的涨幅%。"""
    secid = symbol
    txt = http_get(EM_QUOTE_URL.format(secid=secid))
    obj = json.loads(txt)
    d = obj.get("data") or {}
    if not d:
        return None
    price, prev = fnum(d.get("f43")) / 100, fnum(d.get("f60")) / 100
    pct = fnum(d.get("f170")) / 100
    return _bulk_quote(code, d.get("f58") or code, price, prev,
                       fnum(d.get("f169")) / 100, pct,
                       fnum(d.get("f44")) / 100, fnum(d.get("f45")) / 100,
                       fnum(d.get("f46")) / 100)


def fetch_bulk_quotes(codes):
    """按 source 分组批量拉取大宗标的，返回 {内部码: quote}。单个源失败不影响其它源。
    v2.64：标的级无数据退避——连续 N 次无报价后进入退避，窗口内零请求跳过。"""
    # ---- 标的级退避闸门：退避中的标的从本轮请求中剔除 ----
    marks = _load_no_data_marks(QUOTE_NO_DATA_MARK)
    now_ts = time.time()
    today = datetime.now(timezone(timedelta(hours=8))).strftime("%Y%m%d")
    active = []
    for c in codes:
        if _no_data_backoff_ok(c, marks, now_ts, today):
            active.append(c)
        else:
            fails = int((marks.get(c) or {}).get("fails", 0))
            _obs_log("quote.no_data_breaker", level="warn", code=c,
                     skipped=True, fails=fails)
    codes = active

    quotes = {}
    groups = {}
    for c in codes:
        meta = BULK_CATALOG.get(c)
        if meta:
            groups.setdefault(meta["source"], []).append((c, meta["symbol"]))

    # 腾讯标准 ~ 格式：复用现有 fetch_quotes 的解析（以源符号请求，再映射回内部码）
    std = groups.get("tencent_std", [])
    if std:
        try:
            alias = {sym.lower(): c for c, sym in std}
            txt = http_get(SNAPSHOT_URL.format(codes=",".join(s for _, s in std)), decode="gbk")
            for line in txt.strip().split("\n"):
                m = re.match(r'v_([^=]+)="([^"]*)"', line.strip())
                if not m:
                    continue
                sym, body = m.group(1), m.group(2)
                v = body.split("~")
                if len(v) < 35:
                    continue
                c = alias.get(sym.lower())
                if not c:
                    continue
                snap = parse_snapshot(sym, v)
                snap["code"] = c
                quotes[c] = snap
        except Exception as e:
            print(f"  ! bulk tencent_std: {e}", file=sys.stderr)

    # 腾讯 hf_ 期货逗号格式（一次批量）
    hf = groups.get("tencent_hf", [])
    if hf:
        try:
            alias = {sym.lower(): c for c, sym in hf}
            txt = http_get(SNAPSHOT_URL.format(codes=",".join(s for _, s in hf)), decode="gbk")
            for line in txt.strip().split("\n"):
                m = re.match(r'v_([^=]+)="([^"]*)"', line.strip())
                if not m:
                    continue
                c = alias.get(m.group(1).lower())
                if not c:
                    continue
                snap = parse_tencent_hf(c, m.group(2))
                if snap:
                    quotes[c] = snap
        except Exception as e:
            print(f"  ! bulk tencent_hf: {e}", file=sys.stderr)

    # 新浪 fx_ / gds_ / hf_：GB18030，一次批量（按前缀分派解析器）
    sina = (groups.get("sina_fx", []) + groups.get("sina_gds", [])
            + groups.get("sina_hf", []))
    if sina:
        try:
            alias = {sym.lower(): (c, meta["source"]) for c, sym in sina
                     for meta in [BULK_CATALOG[c]]}
            req = ",".join(s for _, s in sina)
            req_headers = dict(UA)
            req_headers["Referer"] = "https://finance.sina.com.cn"
            data = urllib.request.urlopen(
                urllib.request.Request(SINA_QUOTE_URL.format(codes=req), headers=req_headers),
                timeout=15).read().decode("gb18030", "ignore")
            for line in data.strip().split("\n"):
                m = re.match(r'var hq_str_([^=]+)="([^"]*)"', line.strip())
                if not m:
                    continue
                hit = alias.get(m.group(1).lower())
                if not hit or not m.group(2):
                    continue
                c, src = hit
                if src == "sina_fx":
                    snap = parse_sina_fx(c, m.group(2))
                elif src == "sina_gds":
                    snap = parse_sina_gds(c, m.group(2))
                else:  # sina_hf 与腾讯 hf_ 格式一致
                    snap = parse_tencent_hf(c, m.group(2))
                if snap:
                    # 数字商品按美元计价：比特币覆盖数据源返回的"比特币期货"，
                    # 统一显示为目录名"比特币(USD)"，避免被误读为境内人民币期货。
                    if c == "cmbtc":
                        snap["name"] = BULK_CATALOG[c]["name"]
                    quotes[c] = snap
        except Exception as e:
            print(f"  ! bulk sina: {e}", file=sys.stderr)

    # 东财美元指数（逐个，通常仅 1 个）
    for c, sym in groups.get("eastmoney", []):
        try:
            snap = fetch_em_quote(c, sym)
            if snap:
                quotes[c] = snap
        except Exception as e:
            print(f"  ! bulk eastmoney {c}: {e}", file=sys.stderr)

    # 应用目录中的单位换算（现价/昨收/开高低/涨跌额同步缩放；涨跌幅%不变）。
    for c, snap in quotes.items():
        sc = BULK_CATALOG.get(c, {}).get("scale", 1.0)
        if sc != 1.0:
            for k in ("price", "prev_close", "open", "high", "low", "change"):
                snap[k] = fnum(snap.get(k)) * sc
    # v2.64：更新标的级退避标记——本轮参与抓取且拿到报价→清零；没拿到→fails+1。
    # 退避跳过的标的不在 active 里，不动标记（保留原始 at，退避计时自然推进）。
    marks_changed = False
    for c in active:
        marks, ch = _update_no_data_mark(c, marks, c in quotes, now_ts, today)
        marks_changed = marks_changed or ch
    if marks_changed:
        atomic_write_json(QUOTE_NO_DATA_MARK, marks)
    return quotes


def fetch_quotes(codes):
    # v3.48：保留原始大小写。sanitize_codes 会把 hkHSCEI 规范化为 hkhscei，
    # 但腾讯指数码大小写敏感、App 查询又用原始大小写，两头都得对齐。
    raw_codes = [str(c).strip() for c in (codes or [])]
    codes, rejected = sanitize_codes(raw_codes)  # v3.18：最后一道 ASCII 闸门（含 --codes 路径）
    if rejected:
        print(f"  ! 拒绝非法代码 {rejected[:6]}（非 ASCII 会破坏行情 URL）", file=sys.stderr)
    original_by_lower = {}
    for rc in raw_codes:
        original_by_lower.setdefault(rc.lower(), rc)
    # 大宗标的按 source 分组走各自接口，其余走腾讯标准快照。
    bulk_codes = [c for c in codes if is_bulk(c)]
    bulk_q = fetch_bulk_quotes(bulk_codes) if bulk_codes else {}
    codes = [c for c in codes if c not in bulk_codes]
    if not codes:
        return bulk_q
    api_codes = [canonical_code(c) for c in codes]
    txt = http_get(SNAPSHOT_URL.format(codes=",".join(api_codes)), decode="gbk")
    # v3.49：港股叠加新浪 rt_hk 实时价（腾讯源 15 分钟延时），失败自动回退腾讯
    hk_rt_codes = [c for c in api_codes if c.lower().startswith("hk") and c[2:].isdigit()]
    if hk_rt_codes:
        try:
            rt_map = sina_rt_quotes(hk_rt_codes)
            if rt_map:
                txt = merge_rt_into_tencent_text(txt, rt_map)
        except Exception:
            pass  # 新浪异常不影响腾讯兜底
    # 接口返回的代码大小写可能与应用存储不一致（如请求 usaapl、返回 usAAPL；
    # 请求 hkhscei、返回 hkHSCEI）。用「规范化后的接口码小写 → 原始应用码」映射，
    # 把结果 key 还原为 watchlist 中的写法，保证 App 能查到（v3.48 修复国企指数停更）。
    alias = {}
    for sanitized, api in zip(codes, api_codes):
        alias[api.lower()] = original_by_lower.get(sanitized, sanitized)
    quotes = {}
    for line in txt.strip().split("\n"):
        m = re.match(r'v_([^=]+)="([^"]*)"', line.strip())
        if not m:
            continue
        code, body = m.group(1), m.group(2)
        v = body.split("~")
        if len(v) < 35:
            continue
        app_code = alias.get(code.lower(), code)
        snap = parse_snapshot(code, v)
        snap["code"] = app_code
        quotes[app_code] = snap
    quotes.update(bulk_q)
    return quotes


def _kline_quality(nodes, code, source):
    """v2.52：K线质量闸门 + 事件化告警；返回 (clean_nodes, action)。"""
    if _guard_bars is None or not nodes:
        return nodes, "ok"
    clean, rep, action = _guard_bars(nodes, code=code, source=source)
    if action == "repaired":
        _obs_log("contract.violation", level="error", code=code, source=source,
                 action="repaired", reasons=rep.get("reasons"), kept=len(clean))
    elif action == "rejected":
        _obs_log("contract.violation", level="error", code=code, source=source,
                 action="rejected", reasons=rep.get("reasons"))
    jumps = rep.get("price_jumps") or []
    if jumps:
        _obs_log("quality.price_jump", level="warn", code=code, source=source,
                 count=len(jumps), sample=jumps[:5])
    return clean, action


# v3.43：K 线复权档位状态 + 每档缓存。
def get_kline_mode():
    """读取当前全局复权档位；非法/缺失一律回退 qfq（前复权，业界默认）。"""
    try:
        s = KLINE_MODE_FILE.read_text(encoding="utf-8").strip().lower()
        return s if s in KLINE_MODES else DEFAULT_KLINE_MODE
    except Exception:
        return DEFAULT_KLINE_MODE


def set_kline_mode(mode):
    """写入全局复权档位。返回实际生效的档位（非法输入回退 qfq）。"""
    mode = str(mode).strip().lower()
    if mode not in KLINE_MODES:
        mode = DEFAULT_KLINE_MODE
    tmp = KLINE_MODE_FILE.with_suffix(".tmp")
    tmp.write_text(mode, encoding="utf-8")
    tmp.replace(KLINE_MODE_FILE)
    return mode


def _kline_cache_file(mode, code):
    return KLINE_CACHE_DIR / mode / (str(code).lower() + ".json")


def load_kline_cache(mode, code):
    """命中缓存返回 nodes 列表（至少 5 根），否则 None。"""
    p = _kline_cache_file(mode, code)
    try:
        obj = json.loads(p.read_text(encoding="utf-8"))
        nodes = obj.get("nodes") or []
        return nodes if len(nodes) >= 5 else None
    except Exception:
        return None


def save_kline_cache(mode, code, nodes, source=""):
    """把一档 K 线写入缓存（原子写），带抓取时间和来源便于诊断。"""
    p = _kline_cache_file(mode, code)
    p.parent.mkdir(parents=True, exist_ok=True)
    obj = {"mode": mode, "code": code, "source": source,
           "saved_at": datetime.now(timezone(timedelta(hours=8))).isoformat(),
           "nodes": nodes}
    atomic_write_json(p, obj)


# v3.42：已知美股拆股事件表（生效日 → 前复权比例）。腾讯/qfq 对美股返回不复权
# day，NVDA 2024-06 拆股处出现 10 倍假跌崖。此表用于零误判地本地前复权兜底，
# 东财 fqt=1 主源成功时数据已连续，函数会自动跳过（检测不到断崖）。
# v3.43：补全 AAPL（2020-08-31 1拆4）与常见美股，供 hfq/raw 档本地换算与兜底。
KNOWN_SPLITS = {
    "usnvda": [("2024-06-10", 10)],   # 1拆10，2024-06-07 收盘后生效
    "usaapl": [("2020-08-31", 4), ("2014-06-09", 7)],  # 1拆4 / 1拆7
    "ustsla": [("2022-08-25", 3), ("2020-08-31", 5)],
    "usamzn": [("2022-06-06", 20)],
    "usgoogl": [("2022-07-18", 20)],
}


def apply_split_adjustment(nodes, code, mode="qfq"):
    """把不复权(raw)序列按已知拆股事件换算到目标档位（东财不可用时的本地兜底）。
      - qfq 前复权：生效日前的 OHLC÷N、volume×N（以最新价为基准）
      - hfq 后复权：生效日及之后的 OHLC×N、volume÷N（以最早价为基准）
      - raw 除权：原样返回，不做调整
    只在检测到断崖（前一日收盘 / 当日开盘 ≈ N，容差 25%）时换算；
    东财已复权数据无此断崖，自动跳过，避免重复调整。返回 (nodes, adjusted)。
    """
    if mode not in KLINE_MODES or mode == "raw" or not nodes:
        return nodes, False
    events = KNOWN_SPLITS.get(str(code).lower())
    if not events:
        return nodes, False
    out = [dict(n) for n in nodes]
    adjusted = False
    for eff_date, ratio in events:
        idx = next((i for i, n in enumerate(out) if n.get("date", "") >= eff_date), None)
        if idx is None or idx == 0:
            continue
        prev, cur = out[idx - 1], out[idx]
        prev_close, cur_open = fnum(prev.get("close") or prev.get("last")), fnum(cur.get("open"))
        if cur_open <= 0 or not (ratio * 0.75 <= prev_close / cur_open <= ratio * 1.25):
            continue  # 无断崖：输入已是复权数据，跳过
        target = out[:idx] if mode == "qfq" else out[idx:]
        for n in target:
            for k in ("open", "close", "last", "high", "low"):
                if k in n and isinstance(n[k], (int, float)):
                    n[k] = round(n[k] / ratio, 4) if mode == "qfq" else round(n[k] * ratio, 4)
            if "volume" in n and isinstance(n["volume"], (int, float)):
                n["volume"] = int(n["volume"] * ratio) if mode == "qfq" else int(n["volume"] / ratio)
        adjusted = True
    if adjusted:
        _obs_log("kline.split_adjusted", code=code, events=len(events), mode=mode)
    return out, adjusted


def convert_kline_mode(nodes, code, from_mode, to_mode):
    """档位互转（经 raw 中转，纯本地、零网络）。东财不可用时的切档兜底。

    仅在有已知拆股事件的标的上生效：按事件表把 from_mode 反算成 raw，
    再正算到 to_mode。无拆股事件的标的三档本就相同，原样返回。
    数学复权不含现金分红，与东财精确 fqt 可能有 <1% 偏差，但断崖口径一致。
    """
    if from_mode == to_mode or not nodes:
        return nodes, False
    events = KNOWN_SPLITS.get(str(code).lower())
    if not events or from_mode not in KLINE_MODES or to_mode not in KLINE_MODES:
        return nodes, False

    def factor(mode, date):
        """某日期的价格在某档相对 raw 的倍率（volume 为其倒数）。"""
        if mode == "raw":
            return 1.0
        f = 1.0
        for eff_date, n in events:
            before = bool(date) and date < eff_date
            if mode == "qfq" and before:
                f /= n          # 前复权：事件前的历史价 ÷N
            elif mode == "hfq" and not before:
                f *= n          # 后复权：事件及之后的价 ×N
        return f

    out = []
    for n in nodes:
        x = dict(n)
        date = str(x.get("date", ""))
        f_from, f_to = factor(from_mode, date), factor(to_mode, date)
        ratio = f_to / f_from if f_from else 1.0
        if abs(ratio - 1.0) >= 1e-9:
            for k in ("open", "close", "last", "high", "low"):
                if k in x and isinstance(x[k], (int, float)):
                    x[k] = round(x[k] * ratio, 4)
            if "volume" in x and isinstance(x["volume"], (int, float)) and ratio > 0:
                x["volume"] = int(x["volume"] / ratio)
        out.append(x)
    _obs_log("kline.mode_converted", code=code, from_mode=from_mode, to_mode=to_mode)
    return out, True


def fetch_kline(code, limit=KLINE_LIMIT, force=False, mode=None):
    """标的级无数据退避闸门（v2.64）+ v3.43 三档复权。

    档位来源：显式 mode 参数 > 全局 .kline_mode 文件（默认 qfq）。
    流程：命中该档缓存 → 零网络直接返回；否则按档位抓东财（腾讯兜底+本地换算），
    成功后写该档缓存。切档脚本与 full 轮都走这里，因此不会互相覆盖。
    force=True 仅供用户主动切档/增删自选时绕过退避试一次。
    """
    mode = (mode or get_kline_mode())
    if mode not in KLINE_MODES:
        mode = DEFAULT_KLINE_MODE
    # 缓存优先：切档后每档数据常驻本地，常规刷新与切档都不再打网络。
    cached = load_kline_cache(mode, code)
    if cached is not None:
        return cached[-limit:] if limit and len(cached) > limit else cached
    marks = _load_no_data_marks(KLINE_NO_DATA_MARK)
    now_ts = time.time()
    today = datetime.now(timezone(timedelta(hours=8))).strftime("%Y%m%d")
    if not force and not _no_data_backoff_ok(code, marks, now_ts, today):
        fails = int((marks.get(code) or {}).get("fails", 0))
        _obs_log("kline.no_data_breaker", level="warn", code=code,
                 skipped=True, fails=fails)
        return []
    # v3.43：常规抓取按档位走东财（通过 _fetch_kline_impl 的 mode 参数）。
    nodes = _fetch_kline_impl(code, limit, mode=mode)
    # 腾讯兜底返回的美股不复权数据在此本地换算到目标档；东财已复权则不触发。
    if nodes:
        nodes, _ = apply_split_adjustment(nodes, code, mode=mode)
        save_kline_cache(mode, code, nodes, source="fetch")
    marks, changed = _update_no_data_mark(code, marks, bool(nodes), now_ts, today)
    if changed:
        atomic_write_json(KLINE_NO_DATA_MARK, marks)
    return nodes


def _fetch_kline_impl(code, limit=KLINE_LIMIT, mode="qfq"):
    t0 = time.time()
    # 大宗标的 K线故障转移链（v2.51）：
    #  1) TradingView 公开 WebSocket（主源，symbol 覆盖最全）；
    #  2) 备用源（新浪财经 / 东方财富，国内可直连，TV 不可达时自动跳转）；
    #  3) 腾讯标准格式（逆回购/指数/美股ETF）→ 复用现有 ifzq 接口；
    #  4) 都没有 → 返回空，优雅降级（K线区提示无数据）。
    # 每一级独立 try/except + 熔断，任何一级异常都不阻断后续级别。
    if is_bulk(code):
        meta = BULK_CATALOG[code]
        scale = meta.get("tv_scale", 1.0)   # 单位对齐系数（JPYCNY×100 等）

        def _apply_scale(ns):
            if scale != 1.0:
                for n in ns:
                    for k in ("open", "last", "high", "low"):
                        n[k] = fnum(n.get(k)) * scale
            return ns

        def _lat():
            return int((time.time() - t0) * 1000)

        # ---- 主源：TradingView ----
        tv_symbols = meta.get("tv") or []
        if tv_symbols:
            try:
                from tv_kline import fetch_daily
                nodes, used = fetch_daily(code, tv_symbols, limit=limit)
                action = "ok"
                if nodes:
                    nodes, action = _kline_quality(nodes, code, "tradingview")
                if nodes:
                    _obs_log("kline.source", code=code, source="tradingview", ok=True,
                             symbol=used, bars=len(nodes), latency_ms=_lat(),
                             quality_action=action)
                    print(f"  · bulk kline {code} ← TradingView {used} ({len(nodes)}根)")
                    return _apply_scale(nodes)
                _obs_log("kline.source", level="warn", code=code, source="tradingview",
                         ok=False, reason="no_data_or_rejected", quality_action=action,
                         latency_ms=_lat())
            except Exception as e:
                _obs_log("kline.source", level="warn", code=code, source="tradingview",
                         ok=False, reason="exception", error=str(e)[:200], latency_ms=_lat())
                print(f"  ! tv kline {code}: {e}", file=sys.stderr)

        # ---- 备源：新浪 / 东财（自动跳转）----
        _obs_log("kline.fallback", code=code, from_source="tradingview",
                 to_source="backup", reason="primary_unavailable")
        try:
            from backup_kline import fetch_daily as backup_fetch
            nodes, provider = backup_fetch(code, limit=limit)
            if nodes:
                label = "新浪财经" if provider == "sina" else "东方财富"
                _obs_log("kline.fallback", code=code, from_source="tradingview",
                         to_source=provider, ok=True, bars=len(nodes), latency_ms=_lat())
                print(f"  · bulk kline {code} ← {label}(备源) ({len(nodes)}根)")
                return _apply_scale(nodes)
            _obs_log("kline.fallback", level="warn", code=code, from_source="tradingview",
                     to_source="backup", ok=False, reason="exhausted", latency_ms=_lat())
        except Exception as e:
            _obs_log("kline.fallback", level="warn", code=code, from_source="tradingview",
                     to_source="backup", ok=False, reason="exception", error=str(e)[:200])
            print(f"  ! backup kline {code}: {e}", file=sys.stderr)

        if meta["source"] != "tencent_std":
            _obs_log("kline.source", level="error", code=code, source="all", ok=False,
                     reason="exhausted", latency_ms=_lat())
            return []
        code = meta["symbol"]
    # 美股 K线需带交易所后缀（.OQ 纳斯达克 / .N 纽交所），否则只返回零星数据。
    candidates = [canonical_code(code)]
    if candidates[0].lower().startswith("us"):
        # v3.42/43：东财 fqt 三档为主源（腾讯 qfq 对美股无效，拆股处假跌崖）。
        # 失败/冷门标的（INTC/LVMUY 等）自动回退腾讯，保证覆盖不退化。
        em_nodes = em_kline(code, mode=mode, limit=limit)
        if em_nodes:
            _obs_log("kline.source", code=code, source="eastmoney:" + str(MODE_TO_FQT[mode]),
                     ok=True, bars=len(em_nodes), latency_ms=int((time.time() - t0) * 1000),
                     quality_action="primary")
            return em_nodes
        base = candidates[0]
        candidates = [base + ".OQ", base + ".N", base]
    rows = []
    api_code = candidates[0]
    for cand in candidates:
        obj = json.loads(http_get(KLINE_URL.format(code=cand, limit=limit)))
        d = (obj.get("data") or {}).get(cand) or {}
        rows = d.get("qfqday") or d.get("day") or []
        if len(rows) >= 5:
            break
    nodes = []
    for r in rows:
        if len(r) < 6:
            continue
        nodes.append({
            "date": r[0], "open": fnum(r[1]), "last": fnum(r[2]),
            "high": fnum(r[3]), "low": fnum(r[4]), "volume": fnum(r[5]),
        })
    action = "ok"
    if nodes:
        nodes, action = _kline_quality(nodes, code, "tencent")
    _obs_log("kline.source", code=code, source="tencent", ok=bool(nodes),
             bars=len(nodes), latency_ms=int((time.time() - t0) * 1000),
             quality_action=action)
    return nodes


def _kline_secids(code):
    """内部代码 → 东财 K线 secid 候选列表（A/H/US 全覆盖，失败可轮换）。"""
    canon = canonical_code(code)
    low = canon.lower()
    if low.startswith("us") and canon[2:].isascii() and canon[2:].isalnum():
        return ["105." + canon[2:].upper(), "106." + canon[2:].upper()]
    secid = minute_secid(canon)   # sh→1 / sz→0 / hk→116
    return [secid] if secid else []


def em_kline(code, mode="qfq", limit=KLINE_LIMIT):
    """东财 push2his 通用复权 K 线源：mode → fqt（qfq=1/hfq=2/raw=0）。

    腾讯 fqkline 的 qfq 参数只对 A 股生效；美股/港股返回不复权 day，拆股处
    出现假跌崖（NVDA 10倍 / AAPL 4倍）。东财 fqt 三档实测均连续正确。
    A 股腾讯已有真 qfq，但为统一三档语义，切档时 A/H/US 都走东财。
    返回与 _fetch_kline_impl 相同结构的 nodes；失败或点数不足返回 []，由调用方兜底。
    """
    if mode not in KLINE_MODES:
        mode = DEFAULT_KLINE_MODE
    fqt = MODE_TO_FQT[mode]
    tag = "eastmoney:fqt" + str(fqt)
    for secid in _kline_secids(code):
        for host in EM_KLINE_HOSTS:
            try:
                req = urllib.request.Request(
                    "https://" + host + EM_KLINE_PATH.format(secid=secid, fqt=fqt, limit=limit),
                    headers=EM_UA)
                body = urllib.request.urlopen(req, timeout=18).read().decode("utf-8", "ignore")
                klines = ((json.loads(body).get("data") or {}).get("klines") or [])
                nodes = []
                for line in klines:
                    p = str(line).split(",")
                    if len(p) < 6 or not re.match(r"^\d{4}-\d{2}-\d{2}$", p[0]):
                        continue
                    # 东财字段序: 日期,开,收,高,低,量
                    nodes.append({"date": p[0], "open": fnum(p[1]), "last": fnum(p[2]),
                                  "high": fnum(p[3]), "low": fnum(p[4]), "volume": fnum(p[5])})
                if len(nodes) >= 5:
                    nodes, action = _kline_quality(nodes, code, tag)
                    if nodes:
                        _obs_log("kline.source", code=code, source=tag, ok=True,
                                 secid=secid, mode=mode, bars=len(nodes), quality_action=action)
                        return nodes[-limit:] if limit and len(nodes) > limit else nodes
            except Exception as e:
                _obs_log("kline.source", level="warn", code=code, source=tag,
                         ok=False, secid=secid, host=host, reason=str(e)[:120])
                # 东财对短时间连续请求会做 IP 级限流（实测连发 6 次后需 ~60s 恢复），
                # 域名间加轻微延迟，避免单标的一次调用就把 IP 打进冷却。
                time.sleep(0.4)
    return []


def em_us_kline(code, limit=KLINE_LIMIT):
    """兼容封装：v3.42 旧调用（西方复权 qfq）。新代码请用 em_kline(code, mode)。"""
    return em_kline(code, mode="qfq", limit=limit)


def minute_secid(code):
    """内部代码 → 东财 secid（实测 sh→1 / sz→0 / hk→116 / us→105）。
    大宗/指数等无对应分时接口的返回 None。"""
    low = code.lower()
    if low.startswith("sh") and code[2:].isdigit():
        return "1." + code[2:]
    if low.startswith(("sz", "bj")) and code[2:].isdigit():
        return "0." + code[2:]
    if low.startswith("hk") and code[2:].isdigit():
        return "116." + code[2:].zfill(5)
    if low.startswith("us") and code[2:].isalpha():
        return "105." + code[2:].upper()
    return None


def em_trends_to_lines(rows):
    """东财 trends2 的「分钟量/额」累加成腾讯格式的「累计量/额」字符串行。
    腾讯分时行格式："HHMM price cumVol(手) cumAmt(元)"；下游 minute_to_points
    与 Swift 均价计算都依赖这个口径，不能在备源侧另起格式。"""
    out, cum_v, cum_a = [], 0.0, 0.0
    for row in rows or []:
        parts = str(row).split(",")
        if len(parts) < 7:
            continue
        m = re.search(r"(\d{4})-(\d{2})-(\d{2})\s+(\d{2}):(\d{2})", parts[0])
        if not m:
            continue
        price = fnum(parts[1])
        if price <= 0:
            continue
        cum_v += fnum(parts[5])
        cum_a += fnum(parts[6])
        out.append(f"{m.group(4)}{m.group(5)} {price:g} {cum_v:g} {cum_a:.2f}")
    return out


def fetch_minute(code):
    # 大宗标的（逆回购/外汇/期货/指数）无对应分时接口，直接跳过。
    if is_bulk(code):
        return {}
    lines, date, source = [], "", ""

    # v3.41：东财 trends2 提升为主源。腾讯 ifzq 自 2026-12 起恒 501（WAF），
    # 旧实现每只标的都先打 3 次必然失败的腾讯请求（http_get retries=2），
    # 30+ 只分时全走这条路 → 一轮被拖到 ~80s，且挤占东财连接导致间歇断连。
    # 现在先走东财拿到足够点即返回；腾讯仅在东财全失败时兜底（此时 501 才付出成本）。
    secid = minute_secid(code)
    if secid:
        for host in EM_MINUTE_HOSTS:
            try:
                url = "https://" + host + EM_MINUTE_PATH.format(secid=secid)
                obj = json.loads(http_get(url))
                node = obj.get("data") or {}
                em_lines = em_trends_to_lines(node.get("trends") or [])
                if len(em_lines) >= MINUTE_MIN_POINTS:
                    lines, source = em_lines, "eastmoney:" + host.split(".")[0]
                    # 东财每行自带日期，取首行；raw date 供跨日新鲜度判断。
                    first = str((node.get("trends") or [""])[0])
                    m = re.search(r"(\d{4})-(\d{2})-(\d{2})", first)
                    date = (m.group(1) + m.group(2) + m.group(3)) if m else ""
                    break
            except Exception as e:
                _obs_log("minute.source", level="warn", code=code,
                         source="eastmoney:" + host.split(".")[0], ok=False,
                         reason=str(e)[:120])

    # 备源：腾讯 ifzq。仅在东财未拿到有效序列时才尝试，避免恒 501 拖慢主链路。
    if len(lines) < MINUTE_MIN_POINTS:
        api_code = canonical_code(code)
        try:
            obj = json.loads(http_get(MINUTE_URL.format(code=api_code)))
            d = (obj.get("data") or {}).get(api_code) or {}
            payload = d.get("data") or {}
            tl = payload.get("data") or []
            if len(tl) > len(lines):
                lines, source = tl, "tencent"
                date = payload.get("date", "") or date
        except Exception as e:
            _obs_log("minute.source", level="warn", code=code, source="tencent",
                     ok=False, reason=str(e)[:120])

    if lines:
        _obs_log("minute.source", code=code, source=source, ok=True, points=len(lines))
    return {code: {"data": {"data": lines, "date": date}}}


def fetch_news(code, n=NEWS_LIMIT):
    """按标的代码抓最新相关新闻。返回 [{id,title,time,src,url}, ...]。
    接口返回 JSONP（finance_news={...}），需剥离回调前缀。"""
    # v2.54：大宗标的新闻走东财关键词搜索（腾讯 symbol 接口认不出 cm 码/hf_ 符号）。
    # 返回的 5 字段结构与个股完全一致，下游缓存/bridge/Swift 全链路无需改动。
    if is_bulk(code):
        try:
            from bulk_news import fetch_news as bulk_news_fetch
            return bulk_news_fetch(code, n=n)
        except Exception as e:
            print(f"  ! bulk news {code}: {e}", file=sys.stderr)
            return []
    api_code = canonical_code(code)
    raw = http_get(NEWS_URL.format(code=api_code, n=n))
    # 剥离 JSONP 前缀：形如 finance_news={...} 或 {...}
    m = re.search(r"^\w+\s*=\s*(\{.*\})\s*;?\s*$", raw, re.S)
    obj = json.loads(m.group(1) if m else raw)
    node = (obj.get("data") or {}) if isinstance(obj, dict) else {}
    rows = node.get("data") or []
    items = []
    for r in rows[:n]:
        title = (r.get("title") or "").strip()
        url = (r.get("url") or "").strip()
        if not title or not url:
            continue
        items.append({
            "id": r.get("id", ""),
            "title": title,
            "time": norm_time(r.get("time", "")),
            "src": (r.get("src") or "").strip(),
            "url": url,
        })
    return items


def refresh_news(codes, force=False):
    """带 TTL 缓存地抓取全部标的的新闻。返回 {code: [news...]}。
    缓存未过期且标的齐全时直接复用，避免每 15 秒密集请求。"""
    cached = {"ts": 0, "news": {}}
    if NEWS_CACHE.exists():
        try:
            cached = json.loads(NEWS_CACHE.read_text(encoding="utf-8"))
        except Exception:
            pass
    now = time.time()
    news = dict(cached.get("news") or {})
    stale = force or (now - float(cached.get("ts", 0))) > NEWS_TTL
    missing = [c for c in codes if not news.get(c)]
    todo = codes if stale else missing

    if todo:
        for c in todo:
            try:
                items = fetch_news(c)
                if items:
                    news[c] = items
            except Exception as e:
                print(f"  ! news {c}: {e}", file=sys.stderr)
        atomic_write_json(NEWS_CACHE, {"ts": now, "news": news})
    # 剔除已不在自选清单的旧代码，保持缓存精简
    return {c: news[c] for c in codes if news.get(c)}


def valid_code(code):
    """v3.15 防线：仅接受 ASCII 小写字母/数字的内部代码。

    中文名等非 ASCII 串若混入 codes，构造行情 URL 时 urllib 以 ascii 编码失败，
    整轮刷新中断（2026-11-27 行情停更根因）。信号通道与基线清单都要过这道闸。
    """
    if not isinstance(code, str) or not code:
        return False
    return all(("a" <= ch <= "z") or ("0" <= ch <= "9") for ch in code.lower())


def sanitize_codes(codes):
    """v3.18：统一代码清单入口防线。返回 (合法码列表, 被拒绝列表)。
    CLI --codes、信号通道、批量报价入口都走这里，避免任一路径绕过 ASCII 闸门。"""
    ok, bad = [], []
    for c in codes or []:
        s = str(c).strip().lower()  # 内部码统一小写（CLI 手输大写也能命中）
        (ok if valid_code(s) else bad).append(s)
    return list(dict.fromkeys(ok)), bad


_codes_cache = {"sig": None, "codes": None}


def effective_codes():
    """与 App 完全一致的合并规则：bridge 基线 - 删除 + 新增。

    v3.18：以 bridge.json 的 (mtime_ns,size) + plist 指纹为缓存键。此前每 15s
    全量解码 11MB bridge.json（只为拿 watchlist），与同文件已有的 _bridge_meta
    缓存目标矛盾；plist 未变、bridge 未变时直接复用上次结果。
    """
    sys.path.insert(0, str(HERE))
    from sync_watchlist import effective_watchlist, PLIST_CANDIDATES
    bp = HERE / "bridge.json"
    st = bp.stat()
    plist_sig = []
    for p in PLIST_CANDIDATES:
        try:
            pst = p.stat()
            plist_sig.append((str(p), pst.st_mtime_ns, pst.st_size))
        except Exception:
            pass
    sig = (st.st_mtime_ns, st.st_size, tuple(plist_sig))
    if _codes_cache["sig"] == sig and _codes_cache["codes"] is not None:
        return list(_codes_cache["codes"])
    bridge = json.loads(bp.read_text(encoding="utf-8"))
    codes = [w["code"] for w in effective_watchlist(bridge) if valid_code(w.get("code"))]
    _codes_cache.update(sig=sig, codes=codes)
    return list(codes)


def write_raw(code, fields):
    p = RAW_DIR / f"{code}.json"
    rec = json.loads(p.read_text(encoding="utf-8")) if p.exists() else {"code": code}
    rec.setdefault("code", code)
    rec.update(fields)
    atomic_write_json(p, rec)


def align_kline_mode_to_raw(verbose=False):
    """v3.45：重建前把 mcp_raw 的 K线口径对齐到 .kline_mode（零网络）。

    切档工具与常驻刷新进程都会各自 rebuild_bridge()：若刷新进程的 ingest 在切档
    之前读入了旧 payload.json，之后写回就会把新档位整体覆盖——表现就是「切换后
    看不到变化、拆股断崖依旧」。这里在每次重建入口用三档缓存纠正 mcp_raw，
    使任何一次重建都自动自愈，且档位一致时几乎零开销（只读一个小 JSON）。
    """
    mode = get_kline_mode()
    try:
        codes = sorted(_bridge_meta()[0].keys())
    except Exception:
        return 0
    changed = 0
    for code in codes:
        p = RAW_DIR / (code + ".json")
        if not p.exists():
            continue
        try:
            rec = json.loads(p.read_text(encoding="utf-8"))
        except Exception:
            continue
        if rec.get("kline_mode") == mode:
            continue                       # 已对齐：跳过
        nodes = load_kline_cache(mode, code)
        if nodes and len(nodes) >= 5:
            write_raw(code, {"kline": {"nodes": nodes}, "kline_mode": mode})
            changed += 1
        # 无目标档缓存时不猜测、不打标：等缓存到位后下一轮自然对齐。
    if verbose and changed:
        print(f"  · kline mode aligned → {mode} ({changed} codes)")
    return changed


def rebuild_bridge():
    # v3.45：先按全局档位纠正 mcp_raw，避免并发 full 轮用旧快照覆盖切档结果。
    align_kline_mode_to_raw(verbose=True)
    # ingest 写基础 klines → supplementary 补成交额/港股通持仓(带6h TTL) → build 生成 bridge。
    # 补充脚本内置缓存，未过期时秒级复用，不会在每次结构变化时打接口。
    for script in ("ingest.py", "fetch_supplementary.py", "build_bridge.py"):
        try:
            _run_script(HERE / script)
        except subprocess.CalledProcessError as e:
            # 补充数据失败不应阻断主链路：ingest/build 仍须执行，只是副图数据暂缺。
            if script == "fetch_supplementary.py":
                print(f"  ! 补充数据跳过: {e}", file=sys.stderr)
            else:
                raise


def _sqlite_sync_full():
    """full 轮：把重建后的 bridge.json 全量写入 SQLite。异常不影响主链路。"""
    if _sqlite is None:
        return
    try:
        bridge = json.loads((HERE / "bridge.json").read_text(encoding="utf-8"))
        # 清单用 effective（bridge 基线 + plist 增删），SQLite 才真正是清单真相源。
        bridge["watchlist"] = _sqlite.effective_watchlist(bridge)
        con = _sqlite.connect()
        try:
            _sqlite.write_bridge(con, bridge)
        finally:
            con.close()
    except Exception as e:
        print(f"  ! sqlite full 写入失败（JSON 仍然有效）: {e}", file=sys.stderr)


def _sqlite_sync_live():
    """live 轮：把轻量补丁写入 SQLite（只更新 quotes/minutes/news，不碰 K线/清单）。"""
    if _sqlite is None:
        return
    try:
        live = json.loads(LIVE_PATCH.read_text(encoding="utf-8"))
        con = _sqlite.connect()
        try:
            _sqlite.write_live(con, live)
        finally:
            con.close()
    except Exception as e:
        print(f"  ! sqlite live 写入失败（JSON 仍然有效）: {e}", file=sys.stderr)


# ---- v2.65：盘中日K尾根同步（零额外网络请求）----
# 每 15s 的报价快照已带回当日 开/高/低/现价/成交量，实测与腾讯日K节点同口径
# （hk00700 2026-11-23：quote open 335.0/high 341.4/low 333.0/volume 13528946
#  ↔ 日K 335.000/341.400/333.000/15057204，同源同单位）。过去只在新增自选/全量
# 重建时补 K线，导致交易日盘中所有标的停在上一交易日。这里在 live 轮把报价
# 合成当日 bar 增量写 SQLite，并通过 live.json 的 kline_revision 通知 App 清缓存；
# 不重建 bridge.json、不发额外请求、不触发 App 全量 decode。
INTRADAY_KLINE_INTERVAL = 60   # 秒
COMMODITY_KLINE_INTERVAL = 300  # 大宗/FX 走真实 K线源，低频即可
_last_intraday_ts = 0.0
_last_commodity_kline_ts = 0.0
_last_intraday_status = ""


def quote_bar_date(q):
    """报价时间戳 → 日K日期（YYYY-MM-DD）。美股休市时保留其上一交易日期，由日期比较自然过滤。"""
    # 港股快照为 2026/11/23，A股为 2026-11-23，两种分隔符都要认。
    m = re.match(r"^(\d{4})[-/](\d{2})[-/](\d{2})", str(q.get("time") or ""))
    return f"{m.group(1)}-{m.group(2)}-{m.group(3)}" if m else ""


def quote_to_bar(q, date):
    """报价 → 日K bar（字段与 ingest.kline_nodes_to_bars 一致，volume 取整）。"""
    return {
        "date": date,
        "open": float(q.get("open") or 0),
        "close": float(q.get("price") or 0),
        "high": float(q.get("high") or 0),
        "low": float(q.get("low") or 0),
        "volume": int(round(float(q.get("volume") or 0))),
    }


def merge_intraday_bar(existing, bar):
    """把当日 bar 合并进已有升序序列；无实质变化返回 None（避免无谓写盘）。"""
    if not existing:
        return None
    last = existing[-1]
    d = str(bar.get("date") or "")
    if not d or d < str(last.get("date") or ""):
        return None
    if d == str(last.get("date") or ""):
        if all(abs(float(bar[k]) - float(last.get(k) or 0)) < 1e-9
               for k in ("open", "close", "high", "low", "volume")):
            return None
        return existing[:-1] + [bar]
    return existing + [bar]


def sync_intraday_kline(quotes, captured_at, force=False):
    """盘中尾根增量写 SQLite；返回本次更新的 code 列表。失败只告警，不影响报价轮。"""
    global _last_intraday_ts, _last_intraday_status
    if _sqlite is None or not quotes:
        return []
    status = compute_market_status()
    trading = "交易中" in status
    # 收盘瞬间再写一次：否则当日尾根停在最后一拍，拿不到收盘价。
    just_closed = (not trading) and "交易中" in _last_intraday_status
    _last_intraday_status = status
    if not trading and not just_closed:
        return []
    now_ts = time.time()
    if not force and not just_closed and now_ts - _last_intraday_ts < INTRADAY_KLINE_INTERVAL:
        return []
    _last_intraday_ts = now_ts
    updates = {}
    con = _sqlite.connect()
    try:
        for code, q in quotes.items():
            date = quote_bar_date(q)
            if not date:
                continue
            bar = quote_to_bar(q, date)
            if bar["close"] <= 0 or bar["open"] <= 0 or bar["high"] <= 0:
                continue
            existing = _sqlite.read_kline(con, code)
            merged = merge_intraday_bar(existing, bar) if existing else None
            if merged:
                updates[code] = merged
        if updates:
            _sqlite.write_klines(con, updates, captured_at)
            con.commit()
    except Exception as e:
        print(f"  ! 盘中K线增量写入失败: {e}", file=sys.stderr)
    finally:
        con.close()
    return list(updates.keys())


def commodity_sync_targets(codes, quotes):
    """外盘大宗/FX 的报价只有 HH:MM:SS 没有日期，无法按报价合成；
    这类标的改从自身 K线源拉最近几根。美股休市期间不在此列。"""
    targets = []
    for c in codes or []:
        if not str(c).startswith("cm"):
            continue
        q = quotes.get(c) or {}
        if not q.get("price") or quote_bar_date(q):
            continue
        targets.append(str(c))
    return targets


def sync_commodity_kline(codes, quotes, captured_at, force=False):
    """大宗/FX 走真实 K线源补尾根（5 分钟一次）；受标的级无数据退避保护。"""
    global _last_commodity_kline_ts
    if _sqlite is None:
        return []
    now_ts = time.time()
    if not force and now_ts - _last_commodity_kline_ts < COMMODITY_KLINE_INTERVAL:
        return []
    targets = commodity_sync_targets(codes, quotes)
    if not targets:
        return []
    _last_commodity_kline_ts = now_ts
    updates = {}
    con = _sqlite.connect()
    try:
        for c in targets:
            try:
                nodes = fetch_kline(c, limit=12)
                if not nodes:
                    continue
                existing = _sqlite.read_kline(con, c) or []
                merged = existing
                for b in _nodes_to_bars(nodes):
                    merged = merge_intraday_bar(merged, b) or merged
                if merged != existing:
                    updates[c] = merged
            except Exception as e:
                print(f"  ! 大宗K线 {c}: {e}", file=sys.stderr)
        if updates:
            _sqlite.write_klines(con, updates, captured_at)
            con.commit()
    except Exception as e:
        print(f"  ! 大宗K线增量写入失败: {e}", file=sys.stderr)
    finally:
        con.close()
    return list(updates.keys())


def write_snapshot(codes):
    quotes = fetch_quotes(codes)
    now = datetime.now(timezone(timedelta(hours=8))).isoformat(timespec="seconds")
    batch = {"_type": "quotes", "captured_at": now, "source": "腾讯公开行情接口", "quote": quotes}
    atomic_write_json(RAW_DIR / "_latest_quotes.json", batch)
    return quotes, now


def _load_upgrade_marks():
    """读取短历史升级标记：{code: {"n": 当时根数, "at": 时间}}。
    标记只用于"接口本身历史就短"的标的，避免每 15 秒重复重拉。"""
    if not KLINE_UPGRADE_MARK.exists():
        return {}
    try:
        return json.loads(KLINE_UPGRADE_MARK.read_text(encoding="utf-8")) or {}
    except Exception:
        return {}


def _is_ascending(nodes):
    """日K是否升序（首日 <= 末日）。旧数据源遗留数据为降序，无法正确聚合周期跨度。"""
    if len(nodes) < 2:
        return True
    return str(nodes[0].get("date", "")) <= str(nodes[-1].get("date", ""))


def _load_no_data_marks(path):
    """读取标的级无数据退避标记：{code: {"day": "YYYYMMDD", "fails": N, "at": ts}}。
    与分时退避同构，但 fail 未达阈值前不设防，用于彻底无数据的标的（避免误伤抖动）。"""
    if not path.exists():
        return {}
    try:
        return json.loads(path.read_text(encoding="utf-8")) or {}
    except Exception:
        return {}


def _no_data_backoff_ok(code, marks, now_ts, today):
    """退避窗口内返回 False（本轮跳过，零请求）。
    - 无标记 / 跨日 → True（新交易日给一次机会）
    - fails < NO_DATA_FAIL_LIMIT → True（前几次失败不设防，容忍临时抖动）
    - fails >= 阈值 → 比较退避窗口是否已过，指数递增至封顶。"""
    m = marks.get(code)
    if not m or m.get("day") != today:
        return True
    fails = int(m.get("fails", 0))
    if fails < NO_DATA_FAIL_LIMIT:
        return True
    idx = min(fails - NO_DATA_FAIL_LIMIT, len(NO_DATA_BACKOFFS) - 1)
    return (now_ts - float(m.get("at", 0))) >= NO_DATA_BACKOFFS[idx]


def _update_no_data_mark(code, marks, ok, now_ts, today):
    """成功拉到数据 → 清除标记；失败 → fails+1（跨日重置到临界点，给一次机会）。
    返回 (marks, changed)。"""
    if ok:
        if code in marks:
            marks.pop(code)
            return marks, True
        return marks, False
    prev = marks.get(code)
    if prev and prev.get("day") == today:
        fails = int(prev.get("fails", 0)) + 1
    else:
        fails = NO_DATA_FAIL_LIMIT - 1   # 跨日：下一次失败即达阈值，只给一次机会
    marks[code] = {"day": today, "fails": fails, "at": now_ts}
    return marks, True


def _load_minute_marks():
    """读取分时无数据退避标记：{code: {"day": "YYYYMMDD", "fails": N, "at": ts}}。
    仅用于"接口本身不返回有效分时"的标的，避免每 15 秒无效重拉。跨日自动失效。"""
    if not MINUTE_NO_DATA_MARK.exists():
        return {}
    try:
        return json.loads(MINUTE_NO_DATA_MARK.read_text(encoding="utf-8")) or {}
    except Exception:
        return {}


def _minute_backoff_ok(code, marks, now_ts, today):
    """退避窗口内返回 False（本轮跳过重拉）。指数退避 300→600→1200→封顶 1800s。
    跨日(day != today)视为过期，返回 True 让新交易日重试一次。"""
    m = marks.get(code)
    if not m or m.get("day") != today:
        return True
    fails = int(m.get("fails", 1))
    delay = min(MINUTE_BACKOFF_BASE * (2 ** max(0, fails - 1)), MINUTE_BACKOFF_MAX)
    return (now_ts - float(m.get("at", 0))) >= delay


def _update_minute_mark(code, marks, ok, now_ts, today):
    """根据拉取结果更新标记：拉足(>=5点)清除；否则 fails+1 并记录退避起点。
    返回 (新标记字典, 是否发生变化)。"""
    changed = False
    if ok:
        if code in marks:
            marks.pop(code)
            changed = True
    else:
        prev = marks.get(code)
        fails = int(prev.get("fails", 0)) + 1 if (prev and prev.get("day") == today) else 1
        marks[code] = {"day": today, "fails": fails, "at": now_ts}
        changed = True
    return marks, changed


def _market_open(now=None):
    """A股/港股大致交易时段（北京时间，含集合竞价前 5 分钟缓冲）：
    09:25-11:35、12:55-16:05。仅用于调节分时刷新 TTL，不做精确交易日历。"""
    now = now or datetime.now(timezone(timedelta(hours=8)))
    wd = now.weekday()
    if wd >= 5:            # 周六/周日休市
        return False
    hm = now.hour * 60 + now.minute
    return (9 * 60 + 25 <= hm <= 11 * 60 + 35) or (12 * 60 + 55 <= hm <= 16 * 60 + 5)


def _minute_freshness(code, bridge, now_ts, now, open_now, minute_marks=None):
    """判断某标的分时是否需要刷新。返回 (need: Bool, reason: str)。
    - 美股：无有效分时，跳过。
    - 缺失(<5点)：补，但受退避标记约束（接口本身无数据时指数退避）。
    - 跨日：raw 存的分时 date != 今日 → 强制重拉（核心：修昨日残留）。
    - 盘中/非盘按 TTL：距上次抓取超时则刷新，让曲线随交易推进。
    """
    if str(code).lower().startswith("us"):
        return False, ""
    pts = len(bridge.get("minutes", {}).get(code) or [])
    if pts < MINUTE_MIN_POINTS:
        today = now.strftime("%Y%m%d")
        if minute_marks is not None and not _minute_backoff_ok(code, minute_marks, now_ts, today):
            return False, ""   # 退避窗口内，本轮跳过无效重拉
        return True, "缺失"

    rec_path = RAW_DIR / f"{code}.json"
    if not rec_path.exists():
        return True, "无raw"
    try:
        rec = json.loads(rec_path.read_text(encoding="utf-8"))
    except Exception:
        return True, "raw损坏"
    mentry = ((rec.get("minute") or {}).get(code) or {})
    mdata = mentry.get("data") or {}
    mdate = str(mdata.get("date") or "")
    fetched = float((rec.get("_minute_fetched_at") or 0))
    today = now.strftime("%Y%m%d")

    if mdate and mdate != today:
        # v2.62：跨日也要走退避。休市日接口恒返回 501，若跨日分支每轮强制重拉，
        # 就会每 15s 对全部标的打无效请求（实测 15+ 次/轮）。退避窗口内跳过；
        # 交易日接口恢复后 fails 会被成功拉取清零，跨日重拉次日自动恢复。
        if minute_marks is not None and not _minute_backoff_ok(code, minute_marks, now_ts, today):
            return False, ""
        return True, f"跨日({mdate}→{today})"
    ttl = MINUTE_TTL_OPEN if open_now else MINUTE_TTL_CLOSED
    if not fetched or (now_ts - fetched) >= ttl:
        return True, f"TTL{ttl}s"
    return False, ""


# bridge.json 结构元信息的进程内缓存：live 轮 bridge.json 不变时复用，避免每 15s 解析 2.9MB。
_bridge_meta_cache = {"mtime_ns": -1, "klines": {}, "minutes": {}}


def _bridge_meta():
    """返回 (klines, minutes)。仅当 bridge.json 的 (mtime_ns,size) 变化时才重新解析。"""
    p = HERE / "bridge.json"
    st = p.stat()
    sig = (st.st_mtime_ns, st.st_size)
    if _bridge_meta_cache["mtime_ns"] != sig[0] or _bridge_meta_cache.get("size") != sig[1]:
        b = json.loads(p.read_text(encoding="utf-8"))
        _bridge_meta_cache.update(mtime_ns=sig[0], size=sig[1],
                                  klines=b.get("klines", {}), minutes=b.get("minutes", {}))
    return _bridge_meta_cache["klines"], _bridge_meta_cache["minutes"]


# ---- v3.16：日K日期缺口检测 ----
# 旧检测只看根数/排序/短历史，刷新链路中断数日后恢复不会重拉历史，K线图会整周跳空。
# 这里按市场分组统计「多数标的都有的交易日」，某标的近期缺 >=2 个这样的交易日即重拉完整历史。
# 缺口是慢变事件，10 分钟检查一次；源本身没有的标的用 24h 退避避免每轮无效请求。
GAP_CHECK_INTERVAL = 600
GAP_BACKOFF_SECONDS = 86400
# v3.18：绝对新鲜度阈值。多数投票对「全体同时陈旧」先天失明（缺口日期在任一标的
# 都不存在，正是一次刷新停摆后的真实形态）。最后一根距今超过此天数即判陈旧，
# 与多数投票取并集；休市长假可能误报，但重拉后同日无数据会在成功时写 gap_at 退避。
STALE_ABSOLUTE_DAYS = 5
_gap_state = {"last_ts": 0.0, "codes": []}


def _market_group(code):
    c = str(code).lower()
    if c.startswith("cm"):
        return "cm"
    if c.startswith("us"):
        return "us"
    if c.startswith("hk"):
        return "hk"
    return "cn"


def _gap_stale_codes(codes, marks, force=False):
    """返回近期日K有连续缺口的标的。以 SQLite 为准（App 的权威源，bridge.json 可能滞后）。"""
    now_ts = time.time()
    if not force and now_ts - _gap_state["last_ts"] < GAP_CHECK_INTERVAL:
        return [c for c in _gap_state["codes"]
                if now_ts - float((marks.get(c) or {}).get("gap_at", 0)) >= GAP_BACKOFF_SECONDS]
    _gap_state["last_ts"] = now_ts
    _gap_state["codes"] = []
    if _sqlite is None:
        return []

    dates_by_code = {}
    try:
        con = _sqlite.connect()
        try:
            for c in codes:
                bars = _sqlite.read_kline(con, c) or []
                dates_by_code[c] = {str(b.get("date", "")) for b in bars}
        finally:
            con.close()
    except Exception as e:
        print(f"  ! 日K缺口检测读取 SQLite 失败: {e}", file=sys.stderr)
        return []

    # v3.46：raw/bridge 末根新鲜度。盘中合成只写 SQLite 尾根，会掩盖 mcp_raw/bridge.json
    # 的长期断档（实测网易 SQLite 到 12-09，但 raw 断在 11-27）。取三源中「最陈旧」的
    # 末根判陈旧，确保降级路径与数据源本身也会被自愈。无 K线标的（raw 空）不参与。
    def _raw_last_date(code):
        try:
            p = RAW_DIR / f"{code}.json"
            if not p.exists():
                return None
            nodes = (json.loads(p.read_text(encoding="utf-8")).get("kline") or {}).get("nodes") or []
            dates = sorted(str(n.get("date", "")) for n in nodes if n.get("date"))
            return dates[-1] if dates else None
        except Exception:
            return None

    raw_last = {c: _raw_last_date(c) for c in codes}
    bridge_klines, _ = _bridge_meta()

    local = datetime.now(timezone(timedelta(hours=8)))
    today = local.strftime("%Y-%m-%d")
    cutoff = (local - timedelta(days=14)).strftime("%Y-%m-%d")
    groups = {}
    for c in codes:
        groups.setdefault(_market_group(c), []).append(c)

    hit = []
    # 绝对新鲜度判据：不依赖其它标的，小分组（<3）与全体同时陈旧都能覆盖。
    for c in codes:
        m = marks.get(c) or {}
        if not force and (now_ts - float(m.get("gap_at", 0))) < GAP_BACKOFF_SECONDS:
            continue
        ds = sorted(d for d in dates_by_code.get(c, set()) if d)
        if not ds:
            continue
        # 取 SQLite / mcp_raw / bridge.json 三源中最陈旧的末根：任一源长期断档都要重拉，
        # 避免「App 读 SQLite 看着正常、raw 层却断档数周」的隐性腐化。
        candidates = [ds[-1]]
        if raw_last.get(c):
            candidates.append(raw_last[c])
        bnodes = bridge_klines.get(c) or []
        if bnodes:
            bd = sorted(str(n.get("date", "")) for n in bnodes if n.get("date"))
            if bd:
                candidates.append(bd[-1])
        oldest = min(candidates)
        last = datetime.strptime(oldest, "%Y-%m-%d").replace(tzinfo=timezone(timedelta(hours=8)))
        if (local - last).days > STALE_ABSOLUTE_DAYS:
            hit.append(c)
            print(f"  · 日K陈旧 {c}: 最旧末根 {oldest}（SQLite {ds[-1]} / raw {raw_last.get(c)}）距今 {(local - last).days} 天", flush=True)

    for group_codes in groups.values():
        if len(group_codes) < 3:
            continue
        counts = Counter(d for c in group_codes for d in dates_by_code.get(c, set())
                         if cutoff <= d <= today)
        threshold = max(2, (len(group_codes) + 1) // 2)
        targets = {d for d, n in counts.items() if n >= threshold}
        if not targets:
            continue
        for c in group_codes:
            m = marks.get(c) or {}
            if not force and (now_ts - float(m.get("gap_at", 0))) < GAP_BACKOFF_SECONDS:
                continue
            missing = [d for d in targets if d not in dates_by_code.get(c, set())]
            if len(missing) >= 2 and c not in hit:
                hit.append(c)
                print(f"  · 日K缺口 {c}: 缺 {sorted(missing)[:6]}", flush=True)
    _gap_state["codes"] = hit
    return list(hit)


def _merge_with_existing_kline(code, nodes):
    """重拉结果短于已有历史时按日期合并，避免备源 12 根覆盖掉 2000 根历史。
    历史来源按 SQLite → mcp_raw → bridge.json 三源取最长；任一可用即禁止缩短。
    已有 bar 的 close 转回 nodes 的 last；同日期以本次抓取为准。"""
    if not nodes:
        return nodes
    existing = []
    if _sqlite is not None:
        try:
            con = _sqlite.connect()
            try:
                existing = _sqlite.read_kline(con, code) or []
            finally:
                con.close()
        except Exception as e:
            print(f"  ! 合并读取 SQLite 失败，尝试 raw/bridge: {e}", file=sys.stderr)

    # v3.18：SQLite 不可用 / 无该标的时，从 raw 与 bridge 兜底，绝不因单点失效放行短数据。
    def _bars_from_raw():
        try:
            p = RAW_DIR / f"{code}.json"
            if p.exists():
                raw = json.loads(p.read_text(encoding="utf-8"))
                return (raw.get("kline") or {}).get("nodes") or []
        except Exception:
            pass
        return []

    def _bars_from_bridge():
        try:
            return (_bridge_meta()[0].get(code) or [])
        except Exception:
            return []

    for candidate in (_bars_from_raw(), _bars_from_bridge()):
        if len(candidate) > len(existing):
            existing = candidate
    if not existing or len(nodes) >= len(existing):
        return nodes
    by_date = {}
    for b in existing:
        d = b.get("date")
        if d:
            by_date[d] = {
                "date": d, "open": b.get("open"),
                "last": b.get("close", b.get("last")),
                "high": b.get("high"), "low": b.get("low"),
                "volume": b.get("volume"),
            }
    for n in nodes:
        by_date[n["date"]] = n
    merged = [by_date[d] for d in sorted(by_date)]
    print(f"  · kline {code}: 备源仅 {len(nodes)} 根，与已有 {len(existing)} 根合并为 {len(merged)} 根",
          flush=True)
    return merged


def fill_missing(codes, force_kline=False):
    """补齐缺口并升级异常历史。触发重拉的条件（满足任一）：
      1. K线 < 5 根（无效，如美股用错格式只拉到 1 根）；
      2. 日期降序（旧数据源遗留，如招金矿业残留 60 根降序，切周线跨度无法扩展）；
      3. 根数 < KLINE_SHORT_THRESHOLD 且未升级过（可能残留短历史，重拉一次完整 2000 根）。
    分时按新鲜度刷新：缺失 / 跨日(date≠今日) / 超 TTL（盘中 60s、休市 300s）时重拉；
    美股无有效分时跳过。这样分时曲线始终跟随当日交易，不会残留上一交易日整日数据。
    force_kline=True 时忽略标记强制重拉全部标的完整历史。
    """
    klines, minutes = _bridge_meta()
    bridge = {"minutes": minutes}   # _minute_freshness 只用 minutes
    marks = _load_upgrade_marks()
    now_ts = time.time()
    gap_codes = set(_gap_stale_codes(codes, marks, force=force_kline))

    stale_codes = []
    for c in codes:
        # 已升级过的标的一律跳过：标记表示"已重拉过一次，接口能给的就是这些"。
        # 否则新股（如 ANT 仅 1 根）会命中 len<5 每轮重拉→写 raw→触发 full 重建的死循环。
        if c in marks:
            continue
        arr = klines.get(c) or []
        if len(arr) < 5 or not _is_ascending(arr):
            stale_codes.append(c)
        elif len(arr) < KLINE_SHORT_THRESHOLD:
            stale_codes.append(c)
    missing_k = [c for c in codes if force_kline or c in stale_codes or c in gap_codes]

    open_now = _market_open()
    now_local = datetime.now(timezone(timedelta(hours=8)))
    today_local = now_local.strftime("%Y%m%d")
    minute_marks = _load_minute_marks()
    target_m, minute_reasons = [], {}
    for c in codes:
        need, why = _minute_freshness(c, bridge, now_ts, now_local, open_now, minute_marks)
        if need:
            target_m.append(c)
            minute_reasons[c] = why

    done = {"kline": [], "minute": []}
    for c in missing_k:
        mark = dict(marks.get(c) or {})
        try:
            nodes = fetch_kline(c)
            if nodes:
                nodes = _merge_with_existing_kline(c, nodes)
                write_raw(c, {"kline": {"nodes": nodes}})
                done["kline"].append(f"{c}({len(nodes)})")
                # 重拉成功即记录：即便接口本身历史偏短，也不再每轮重试。
                mark.update({"n": len(nodes), "at": now_ts})
                # v3.18：只有真正拉到完整历史才写 24h 退避；原实现失败也写，
                # 网络抖动一次就让缺口标的 24h 内失去自愈能力（永久卡死）。
                if c in gap_codes:
                    mark["gap_at"] = now_ts
        except Exception as e:
            print(f"  ! kline {c}: {e}", file=sys.stderr)
        if mark:
            marks[c] = mark
    if marks and any(c in marks for c in missing_k):
        atomic_write_json(KLINE_UPGRADE_MARK, marks)

    marks_changed = False
    for c in target_m:
        try:
            minute = fetch_minute(c)
            lines = minute.get(c, {}).get("data", {}).get("data") or []
            if lines:
                write_raw(c, {"minute": minute, "_minute_fetched_at": now_ts})
                why = minute_reasons.get(c, "")
                done["minute"].append(f"{c}({len(lines)}){':' + why if why else ''}")
            # 更新退避标记：拉到足量点清除，否则记一次失败。
            # 注意"缺失"类(pts<5)标的即使返回少量行也要按点数判定，避免卡在 1 点反复重试。
            enough = len(minute_to_points(minute.get(c) or {})) >= MINUTE_MIN_POINTS
            minute_marks, ch = _update_minute_mark(c, minute_marks, enough, now_ts, today_local)
            marks_changed = marks_changed or ch
        except Exception as e:
            print(f"  ! minute {c}: {e}", file=sys.stderr)
            # v2.62：异常（休市日 HTTP 501 / 网络错误）也必须有退避标记，否则每轮
            # full 都会对同一批标的重复打无效请求（实测 15+ 次/轮，约 1s 纯浪费）。
            # 与"返回空数据"走同一退避路径，仅 reason 不同，不阻塞主链路。
            minute_marks, ch = _update_minute_mark(c, minute_marks, False, now_ts, today_local)
            marks_changed = marks_changed or ch
    if marks_changed:
        atomic_write_json(MINUTE_NO_DATA_MARK, minute_marks)
    return done


def run_watch_change(changed_codes, full_watchlist, reason):
    """v2.62：增删自选的增量补齐路径。

    与 run_once(full) 的本质区别：只处理变动标的，**不重建 bridge.json**。
    依据（已逐层核实）：
      - App 的 K线权威源是 SQLite（DataStore.bars() 优先 sqlite.klines），
        新增标的的 K线写进 DB 即可显示，无需进 bridge.json 的 klines 基线
        （用户新增标的本就不在 bridge 基线 watchlist 里，走 UserDefaults 合并 + 本信号补齐）。
      - App 的 watchlist 由 UserDefaults(增删) 合并 bridge 基线，增删结果 App 本地已知。
      - 报价走 live.json 增量补丁，App 的 applyLivePatch 只替换 quotes/minutes/news。

    因此这里只做：
      add    → 抓变动标的报价 + K线 → 写 raw → 增量写 SQLite(quotes/klines) → 合并进 live.json
      remove → 从 live.json / SQLite 的 quotes/minutes/news 过滤掉该标的
    全程不碰 bridge.json、不重抓全量新闻、不清 App K线缓存。实测从 ~5-7s 降到 <1s。
    """
    info = {"reason": reason, "codes": changed_codes, "kline": [], "channel": "watch-incremental"}
    changed = [str(c) for c in (changed_codes or []) if str(c)]
    if not changed:
        return info

    now = datetime.now(timezone(timedelta(hours=8))).isoformat(timespec="seconds")
    now_ts = time.time()
    live = _load_live()
    quotes = dict(live.get("quotes") or {})
    minutes = dict(live.get("minutes") or {})
    news_map = dict(live.get("news") or {})

    if reason == "remove":
        # 删除：从轻量补丁与 SQLite 派生表里剔除，bridge 基线不动（App 合并规则会过滤）。
        for c in changed:
            quotes.pop(c, None)
            minutes.pop(c, None)
            news_map.pop(c, None)
        if _sqlite is not None:
            try:
                con = _sqlite.connect()
                try:
                    for c in changed:
                        con.execute("DELETE FROM quotes WHERE code=?", (c,))
                        con.execute("DELETE FROM minutes WHERE code=?", (c,))
                        con.execute("DELETE FROM news WHERE code=?", (c,))
                    con.commit()
                finally:
                    con.close()
            except Exception as e:
                print(f"  ! sqlite remove 增量写入失败: {e}", file=sys.stderr)
    else:
        # 新增（或信号里未标明 reason 时按新增处理）：总是重抓变动标的报价。
        # 不能因 c 已在 quotes 就跳过——若其报价陈旧或被上一轮覆盖为空，add 信号
        # 正是自愈机会；单标的抓取成本极低（<0.1s）。K线同理，已存在也重拉一次保新鲜。
        adds = changed
        try:
            fresh = fetch_quotes(adds)
        except Exception as e:
            print(f"  ! watch-change 报价抓取失败: {e}", file=sys.stderr)
            fresh = {}
        quotes.update(fresh)
        # K线：只补变动标的，写 raw（ingest 下次全量时会并入，但 App 此刻已从 DB 读到）。
        # v2.64：用户主动新增自选 → force=True 绕过退避强制试一次（新标的给机会）；
        # 启动全量补齐走 fill_missing（不传 force），仍受退避保护，不会被无数据标的拖慢。
        kline_updates = {}
        for c in adds:
            try:
                nodes = fetch_kline(c, force=True)
                if nodes:
                    # v3.18：与 fill_missing 同一条合并保护，避免新增自选时短历史覆盖长历史。
                    nodes = _merge_with_existing_kline(c, nodes)
                    write_raw(c, {"kline": {"nodes": nodes}})
                    kline_updates[c] = nodes
                    info["kline"].append(f"{c}({len(nodes)})")
            except Exception as e:
                print(f"  ! kline {c}: {e}", file=sys.stderr)
        if _sqlite is not None and (fresh or kline_updates):
            try:
                con = _sqlite.connect()
                try:
                    if fresh:
                        _sqlite.write_quotes(con, fresh, now)
                    if kline_updates:
                        # 把 fetch 的节点结构转成 bar 结构（与 ingest.kline_nodes_to_bars 一致）。
                        bars = {c: _nodes_to_bars(nodes) for c, nodes in kline_updates.items()}
                        _sqlite.write_klines(con, bars, now)
                    # 清单真相源同步：复用与全量同一套 effective_watchlist 语义
                    # （bridge 基线 - plist 删除 + plist 新增），不自行重建，避免元信息漂移。
                    if _sqlite.effective_watchlist:
                        bridge = json.loads((HERE / "bridge.json").read_text(encoding="utf-8"))
                        _sqlite.write_watchlist(con, _sqlite.effective_watchlist(bridge))
                    con.commit()
                finally:
                    con.close()
            except Exception as e:
                print(f"  ! sqlite add 增量写入失败（JSON 仍有效）: {e}", file=sys.stderr)

    # 统一写回 live.json：只覆盖 quotes；minutes/news 保持现状（删除分支已显式 pop）。
    live["captured_at"] = now
    live["source"] = "腾讯公开行情接口"
    live["market_status"] = compute_market_status()
    live["quotes"] = quotes
    live["minutes"] = minutes
    live["news"] = news_map
    atomic_write_json(LIVE_PATCH, live, compact=True)

    # 同步 CODES_STATE：避免下一轮把这次增删误判为 watchlist_changed 又走全量。
    # 只有当信号携带的清单看起来完整（>= 基线数量且含所有变动码）时才写入，防御残缺信号。
    base_n = len(json.loads((HERE / "bridge.json").read_text(encoding="utf-8")).get("watchlist", []))
    if full_watchlist and len(full_watchlist) >= base_n and all(c in full_watchlist for c in changed):
        atomic_write_json(CODES_STATE, [str(c) for c in full_watchlist])
    print(f"自选变更增量补齐 reason={reason} codes={changed} "
          f"K线={info['kline']} 通道={info['channel']}", flush=True)
    return info


def _nodes_to_bars(nodes):
    """fetch_kline 的 nodes → SQLite bars 结构（与 ingest.kline_nodes_to_bars 同规则）。"""
    from ingest import kline_nodes_to_bars
    return kline_nodes_to_bars(nodes)


def run_once(mode, codes=None, verbose=True, force_kline=False, force_news=False):
    codes = codes or effective_codes()
    quotes, now = write_snapshot(codes)
    info = {"captured_at": now, "quotes": len(quotes), "codes": len(codes)}
    # 每轮都检测缺口：增删自选也能自动补数据。无缺口时只读 bridge、不发请求。
    info["filled"] = fill_missing(codes, force_kline=force_kline)
    news = refresh_news(codes, force=force_news)
    info["news"] = sum(len(v) for v in news.values())

    # ---- 双通道决策 ----
    # 结构变化（增删自选 / K线补齐或升级 / 强制）才重建全量 bridge.json；
    # 否则只写轻量 live.json（quotes 每轮全覆盖，minutes/news 按需），避免每 15s
    # 为几 KB 的报价重建 + 全量解析 2.8MB bridge（klines 占 95% 且不变）。
    kline_changed = bool(info["filled"]["kline"])
    prev_codes = json.loads(CODES_STATE.read_text(encoding="utf-8")) if CODES_STATE.exists() else None
    watchlist_changed = prev_codes is None or set(codes) != set(prev_codes)
    need_full = (mode == "full" or force_kline or kline_changed or watchlist_changed)

    if need_full:
        rebuild_bridge()
        _sqlite_sync_full()
        atomic_write_json(CODES_STATE, codes)
        info["channel"] = "full"
    else:
        # 轻量轮：本轮刷新了分时的标的，从各自 raw 读取最新分时点并入补丁。
        touched = []
        for entry in info["filled"]["minute"]:
            c = entry.split("(")[0]
            if c in codes:
                pts = minute_points_from_raw(c)
                if pts:
                    touched.append((c, pts))
        minute_updates = dict(touched) if touched else None
        # v2.65：用本轮现成报价合成当日 bar（零额外请求），只写 SQLite + 通知缓存失效。
        intraday_codes = sync_intraday_kline(quotes, now)
        commodity_codes = sync_commodity_kline(codes, quotes, now)
        changed_codes = intraday_codes + commodity_codes
        write_live_patch(quotes, now, minute_updates=minute_updates, news=news,
                         kline_revision=(int(time.time()) if changed_codes else None),
                         kline_codes=changed_codes)
        _sqlite_sync_live()
        info["channel"] = "live"
        info["intraday_kline"] = changed_codes

    if verbose:
        extra = (f" | 补K线 {info['filled']['kline']}" if info["filled"]["kline"] else "")
        if info["filled"]["minute"]:
            extra += f" | 刷分时 {info['filled']['minute']}"
        if info.get("intraday_kline"):
            extra += f" | 盘中K线 {len(info['intraday_kline'])}只"
        print(f"快照 {info['quotes']}/{info['codes']} | 新闻 {info['news']}条 "
              f"| 通道={info['channel']} | 源=腾讯公开行情接口{extra}")
    _obs_log("snapshot.round", quotes=info["quotes"], codes=info["codes"],
             channel=info["channel"], news=info["news"],
             filled_kline=len(info["filled"]["kline"]),
             filled_minute=len(info["filled"]["minute"]))
    return info


# ---- v2.53：可观测性低频 tick（告警评估 + 主动拨测）----
# 两者都自带节流（alert 30min 冷却 / probe 30min 间隔），且全包 try/except，
# 任何异常都只写 stderr，绝不阻断快照刷新主链路。
_OBS_TICK = {"last_ts": 0.0}
OBS_TICK_INTERVAL = 300     # 每 5 分钟评估一次；真正的动作由各模块内部节流决定


def observability_tick(force=False):
    """在刷新循环里低频调用：拨测 + 告警评估。失败静默降级。"""
    now_ts = time.time()
    if not force and (now_ts - _OBS_TICK["last_ts"]) < OBS_TICK_INTERVAL:
        return
    _OBS_TICK["last_ts"] = now_ts
    try:
        import probe as _probe
        _probe.maybe_probe()          # 内部 30min 节流，未到点直接返回
    except Exception as e:
        print(f"  ! observability probe: {e}", file=sys.stderr)
    try:
        import alert as _alert
        _alert.check_and_emit(notify=False)   # 内部冷却去重，默认不弹原生通知
    except Exception as e:
        print(f"  ! observability alert: {e}", file=sys.stderr)


_stop_requested = False


def _handle_sigterm(signum, frame):
    """收到 App 的终止信号时置位，让循环在下一个检查点优雅退出并清理 PID 文件。"""
    global _stop_requested
    _stop_requested = True


def owner_alive(pid: int) -> bool:
    """宿主进程是否存活。pid<=0 表示无监护（旧方式手动启动）。"""
    if pid <= 0:
        return True
    try:
        os.kill(pid, 0)   # 只探测，不发送实际信号
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True       # 存在但无权探测，视为存活


def ensure_bootstrap():
    """首次安装自举：缺少 bridge.json 时用内置 seed.json 建立最小基线。

    全新安装（DMG 解压 / 首次启动）只有脚本与 seed.json，没有任何运行时数据。
    effective_codes / fill_missing 都以 bridge.json 为基线，缺文件会直接抛
    FileNotFoundError，常驻刷新进程每轮都失败且永不产出数据。
    这里先写出只含 seed 自选与历史 K 线、无行情快照的 bridge.json，以及对应
    的 live.json 与空 payload.json；随后的正常 full 轮会抓全实时报价/分时/新闻
    并重建 bridge。
    """
    bp = HERE / "bridge.json"
    if bp.exists():
        return False
    seed_path = HERE / "seed.json"
    if not seed_path.exists():
        seed_path = HERE.parent.parent / "Sources" / "Core" / "Resources" / "seed.json"
    if not seed_path.exists():
        return False
    try:
        seed = json.loads(seed_path.read_text(encoding="utf-8"))
    except Exception as e:
        print(f"  ! 首次自举读取 seed 失败: {e}", file=sys.stderr)
        return False
    watchlist = seed.get("watchlist", [])
    klines = seed.get("klines", {})
    now = datetime.now(timezone(timedelta(hours=8))).isoformat(timespec="seconds")
    bridge = {
        "schema": 1,
        "source": "seed",
        "captured_at": now,
        "market_status": compute_market_status(),
        "watchlist": watchlist,
        "quotes": {},
        "minutes": {},
        "klines": klines,
        "news": {},
        "holdings": {},
    }
    RAW_DIR.mkdir(parents=True, exist_ok=True)
    payload_path = HERE / "payload.json"
    if not payload_path.exists():
        atomic_write_json(payload_path, {
            "source": "seed",
            "captured_at": now,
            "quotes": {"data": {}},
            "minutes": {},
            "klines": {},
        }, compact=True)
    live = {k: bridge[k] for k in ("captured_at", "source", "market_status",
                                   "quotes", "minutes", "news")}
    atomic_write_json(bp, bridge, compact=True)
    atomic_write_json(LIVE_PATCH, live, compact=True)
    print(f"首次启动自举：已从 seed.json 生成基线（{len(watchlist)} 个自选，"
          f"{len(klines)} 组K线）", flush=True)
    return True


def main():
    ap = argparse.ArgumentParser(description="用腾讯公开行情接口取代 MCP 抓取自选股行情")
    ap.add_argument("--mode", choices=["snapshot", "full"], default="full")
    ap.add_argument("--codes", help="逗号分隔的自定义代码列表（默认取 App 实际自选清单）")
    ap.add_argument("--loop", type=int, default=0, metavar="SEC",
                    help="常驻模式：启动先做一次 full，此后每 SEC 秒只刷快照（默认不常驻）")
    ap.add_argument("--force-kline", action="store_true",
                    help="强制重拉全部标的的完整历史日K（≈2000根），用于拉长周期跨度")
    ap.add_argument("--force-news", action="store_true",
                    help="强制刷新全部标的的新闻（忽略 TTL 缓存）")
    ap.add_argument("--owner-pid", type=int, default=0, metavar="PID",
                    help="宿主 App 的 PID；宿主退出后本常驻进程自动停止（生命周期同步）")
    ap.add_argument("--pid-file", default="", metavar="PATH",
                    help="App 写入的 PID 文件路径；本进程退出时自行清理")
    ap.add_argument("--log-path", default="", metavar="PATH",
                    help="refresher.log 路径；启用旧日志自动裁剪")
    ap.add_argument("--log-keep-days", type=int, default=LOG_KEEP_DAYS, metavar="DAYS",
                    help=f"日志保留天数，按每行时间戳判定（默认 {LOG_KEEP_DAYS}）")
    args = ap.parse_args()

    # 首次安装：任何刷新前先确保 bridge.json 基线存在（幂等，已有则直接返回）
    ensure_bootstrap()

    # 注册优雅退出：App 主动终止时清理 PID 文件，避免残留
    signal.signal(signal.SIGTERM, _handle_sigterm)
    pid_file = Path(args.pid_file) if args.pid_file else None

    # v3.18：CLI --codes 与 plist/信号通道走同一套校验，杜绝中文名经此入口污染。
    codes, cli_rejected = sanitize_codes(args.codes.split(",")) if args.codes else (None, [])
    if cli_rejected:
        print(f"  ! --codes 忽略非法代码 {cli_rejected}", file=sys.stderr)

    # 日志被 App 重定向到文件时也需要实时落盘
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(line_buffering=True)
        except Exception:
            pass

    # 启动即裁剪超过 3 天的旧日志（原地保持 inode，避免 App 的 fd 写丢）。
    # 必须在任何 print 之前：此刻 stdout/stderr 的 fd 已指向 log 文件，裁剪后
    # 本进程的写 offset 从新文件头继续。失败静默，绝不阻断行情链路。
    keep_days = max(1, args.log_keep_days)
    pruned, kept = prune_refresher_log(args.log_path, keep_days=keep_days)
    if pruned:
        print(f"日志管理：按时间戳裁剪 {pruned} 行，保留最近 {keep_days} 天（{kept} 行）")

    if args.loop > 0:
        owner = args.owner_pid
        def host_gone() -> bool:
            return owner > 0 and not owner_alive(owner)

        tag = f"，监护宿主 PID={owner}" if owner > 0 else ""
        print(f"启动常驻刷新：先全量补齐，此后每 {args.loop}s 刷快照"
              f"，增删自选即时补齐{tag}。Ctrl-C 退出。")
        first = True
        force_full_next = False   # 保留：兼容旧逻辑，正常路径已由 watch_change_next 接管
        signal_codes_next = None  # 信号携带的最新自选集合（绕开 UserDefaults 落盘延迟）
        watch_change_next = None  # v2.62：(变动标的, 完整清单, reason)，增量补齐路径
        stop_reason = ""
        # v3.18：连续失败计数。ASCII 事故时 1111 次整轮失败只写 stderr，
        # observation 侧 snapshot.round 事件为 0，round_stall 因空集守卫永不告警。
        consecutive_failures = 0
        # 即时刷新：记录已处理的信号 mtime_ns，避免同一信号重复触发。
        # 启动时若已有信号（App 在刷新进程拉起前就写了），first 轮 full 会一并处理。
        last_signal_ns = REFRESH_SIGNAL.stat().st_mtime_ns if REFRESH_SIGNAL.exists() else 0
        # 日志按天裁剪：常驻进程可能连跑数日不重启，跨天时清理超过 3 天的旧日志。
        last_prune_day = datetime.now().astimezone().date()
        try:
            while not host_gone() and not _stop_requested:
                try:
                    # v2.62：增删自选走增量补齐（只抓变动标的 + 增量写 SQLite/live），
                    # 不再 force_full_next 触发全量重建 11MB bridge + 重抓全部新闻 + App 重载。
                    if watch_change_next:
                        wc_codes, wc_wl, wc_reason = watch_change_next
                        run_watch_change(wc_codes, wc_wl, wc_reason)
                        watch_change_next = None
                        # v2.62：增量已写入完整 quotes（含变动标的）并原子落 live.json，
                        # 不再紧跟一次 snapshot —— 那会全量覆盖 quotes，若变动标的当拍
                        # 抓取失败就把刚补的报价抹掉（实测 sh601899 被覆盖为 null）。
                        # 下一个 15s 自然快照会正常刷新全部报价。
                    else:
                        # 信号轮用信号携带的 watchlist（codes 参数非 None），避免 plist 落盘延迟
                        # 导致这一轮读不到刚加入的 code；无信号时 None → run_once 内部读 effective_codes。
                        run_codes = signal_codes_next if force_full_next else codes
                        run_once("full" if first else "snapshot", run_codes,
                                 force_kline=(first and args.force_kline),
                                 force_news=(first and args.force_news))
                    consecutive_failures = 0
                except Exception as e:
                    consecutive_failures += 1
                    print(f"刷新失败（连续 {consecutive_failures} 轮）: {e}", file=sys.stderr)
                    # 失败本身写成结构化事件：没有它，全部轮次失败时告警系统全盲。
                    _obs_log("snapshot.error", level="error",
                             consecutive=consecutive_failures, error=str(e)[:300])
                # v2.53：低频可观测性 tick（拨测 + 告警），异常已内部隔离
                observability_tick()
                # 跨天时裁剪超过 3 天的旧日志（原地保持 inode）。每日至多一次。
                today_now = datetime.now().astimezone().date()
                if today_now != last_prune_day:
                    last_prune_day = today_now
                    day_pruned, day_kept = prune_refresher_log(args.log_path, keep_days=keep_days)
                    if day_pruned:
                        print(f"日志管理：跨天按时间戳裁剪 {day_pruned} 行，"
                              f"保留最近 {keep_days} 天（{day_kept} 行）")
                first = False
                force_full_next = False
                signal_codes_next = None
                watch_change_next = None
                # 分片睡眠：v2.63 每 0.25s 检查一次宿主/信号/即时刷新标记，
                # 信号响应延迟从最坏 1s 降到 0.25s；总周期不变（loop*4*0.25 = loop 秒）。
                for _ in range(args.loop * 4):
                    if host_gone():
                        stop_reason = "宿主 App 已退出"
                        break
                    if _stop_requested:
                        stop_reason = "收到 App 终止信号"
                        break
                    # 增删自选即时触发：信号 mtime 变新则跳出睡眠，下一轮走增量补齐
                    try:
                        cur_ns = REFRESH_SIGNAL.stat().st_mtime_ns if REFRESH_SIGNAL.exists() else 0
                    except OSError:
                        cur_ns = 0
                    if cur_ns > last_signal_ns:
                        last_signal_ns = cur_ns
                        try:
                            sig = json.loads(REFRESH_SIGNAL.read_text(encoding="utf-8"))
                            # 用信号里的完整 watchlist 作为本轮 codes，绕开 plist 落盘延迟
                            wl = [c for c in (sig.get("watchlist") or []) if valid_code(c)]
                            if wl:
                                signal_codes_next = [str(c) for c in wl]
                            changed = [str(c) for c in (sig.get("codes") or []) if valid_code(c)]
                            reason = str(sig.get("reason") or "add")
                            watch_change_next = (changed, [str(c) for c in wl], reason)
                            print(f"检测到自选变更信号 {reason}: {changed} → 增量补齐"
                                  f"（不重建 bridge）", flush=True)
                        except Exception as e:
                            # 解析失败退回全量，保证功能不丢
                            print(f"  ! 信号解析失败({e})，退回全量刷新", file=sys.stderr)
                            force_full_next = True
                        break   # 结束本轮睡眠，回到 while 顶部处理
                    time.sleep(0.25)
        except KeyboardInterrupt:
            print("\n已停止。")
        finally:
            if pid_file:
                try:
                    pid_file.unlink(missing_ok=True)   # 自行清理，避免残留
                except Exception:
                    pass
        if stop_reason:
            print(f"{stop_reason}，常驻刷新自动停止。")
    else:
        run_once(args.mode, codes, force_kline=args.force_kline, force_news=args.force_news)


if __name__ == "__main__":
    main()
