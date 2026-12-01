#!/usr/bin/env python3
"""tv_kline.py — 用 TradingView 公开 WebSocket 数据补足大宗标的的日K（v2.48）。

背景
----
v2.47 的「大宗」类别里，期货/外汇/贵金属现货/美元指数只有实时快照（腾讯 hf_ /
新浪 fx_ / 东财 UDI），`fetch_live.fetch_kline()` 对这些标的直接返回空，K线区无法使用。
TradingView 的图表数据走公开 WebSocket 数据馈送（免登录、unauthorized_user_token），
可稳定拿到日K OHLCV。本模块逆向其公开协议并落地为**零第三方依赖**实现
（只用 Python 标准库 socket/ssl，App 随包部署无需 pip）。

协议要点（逆向自 TradingView chart widget / 开源 tvws 实现）
--------------------------------------------------------
1. 端点  wss://data.tradingview.com/socket.io/websocket
         备用 prodata / widgetdata（主端点失败时逐个尝试）。
2. 帧包装 所有 JSON 消息以 `~m~<字节数>~m~<json>` 发送；心跳 `~h~...` 原样回显。
3. 握手  第一条消息含 {"session_id": "..."}；随后
          set_auth_token ["unauthorized_user_token"]
4. 取数   chart_create_session [cs, ""]
          resolve_symbol [cs, "sds_sym_0", "=" + json({"symbol": "EXCH:SYM", "adjustment":"splits"})]
          create_series [cs, "sds_1", "s0", "sds_sym_0", "1D", limit, ""]
          timescale_update 事件里 p[1]["sds_1"]["s"] 为 [{v:[ts,o,h,l,c,vol,...]}, ...]
          series_completed / symbol_error 表示结束。
5. 翻页   不足 limit 且仍是整批时发 request_more_data [cs, "sds_1", batch]。

设计约束
--------
- 日K属于低频数据：缓存 6 小时；失败按指数退避（5min→1h），避免每 15s 无效握手。
- 一个标的最多尝试 N 个候选 symbol，全部失败返回 []，由调用方优雅降级。
- 单位：TradingView 按其原生报价返回，**不套用** bulk_catalog 的 scale
  （scale 只针对源站快照，如 JPYCNY×100、纽约铜×0.01）。
- 纯函数（frame/parse/解析K线/时间转换）可离线自测：`python3 tv_kline.py --selftest`。
"""
import base64
import json
import os
import re
import socket
import ssl
import struct
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

HERE = Path(__file__).resolve().parent

ENDPOINTS = [
    "wss://data.tradingview.com/socket.io/websocket",
    "wss://prodata.tradingview.com/socket.io/websocket",
    "wss://widgetdata.tradingview.com/socket.io/websocket",
]
ORIGIN = "https://www.tradingview.com"
UA = ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
      "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36")
AUTH_TOKEN = "unauthorized_user_token"

CACHE_PATH = HERE / "_tv_kline_cache.json"
FAIL_PATH = HERE / "_tv_kline_fail.json"
CACHE_TTL = 6 * 3600          # 日K 6 小时缓存
FAIL_BASE = 300               # 失败退避起点 5 分钟
FAIL_MAX = 3600               # 封顶 1 小时
# ★ 整体 wall-clock 预算：TradingView 不可达（代理 502/超时）时，
# 多个 symbol × 多个 endpoint 串行重试会累计到分钟级，把「新增自选」的
# 增量补齐线程挂死，导致新标的一直无报价/K线。设总预算，超限立即放弃 TV
# 让备源（新浪/东财）接管。单 symbol 内部各 deadline 仍生效，取更小者。
TV_TOTAL_BUDGET = 20          # 秒：一次 fetch_daily 的 TV 尝试总时限

BATCH = 5000                  # TradingView 单次最多返回的 K线根数（实测值）
CONNECT_TIMEOUT = 8
READ_TIMEOUT = 12


# ---------------------------------------------------------------------------
# 纯函数：协议帧 / 消息解析（可离线单测）
# ---------------------------------------------------------------------------
def frame_message(name, params):
    """把一次调用封装成 TradingView 的 ~m~<len>~m~<json> 文本帧。"""
    data = json.dumps({"m": name, "p": params}, separators=(",", ":"), ensure_ascii=False)
    return "~m~%d~m~%s" % (len(data), data)


def parse_messages(raw):
    """解一帧（可能含多条 ~m~ 消息 + 心跳）。返回 (kind, payload) 列表。
    kind: "ping" | "session" | "event"。"""
    out = []
    for part in re.split(r"~m~\d+~m~", raw):
        if not part:
            continue
        if part.startswith("~h~"):
            out.append(("ping", part))          # 心跳：原样回显
            continue
        try:
            obj = json.loads(part)
        except (ValueError, TypeError):
            continue
        if isinstance(obj, dict) and obj.get("session_id"):
            out.append(("session", obj))
        else:
            out.append(("event", obj))
    return out


def parse_stream(buf, text):
    """增量解析：把新到文本拼到缓冲区，只吐出完整的 ~m~ 消息，残留留待下一帧。
    防止 TradingView 把一条消息拆成多个 WebSocket 帧时丢消息。"""
    buf += text or ""
    out = []
    while True:
        m = re.search(r"~m~(\d+)~m~", buf)
        if not m:
            break
        if m.start() > 0:
            buf = buf[m.start():]
            m = re.match(r"~m~(\d+)~m~", buf)
        n = int(m.group(1))
        end = m.end() + n
        if len(buf) < end:
            break
        part = buf[m.end():end]
        buf = buf[end:]
        if part.startswith("~h~"):
            out.append(("ping", part))
            continue
        try:
            obj = json.loads(part)
        except (ValueError, TypeError):
            continue
        if isinstance(obj, dict) and obj.get("session_id"):
            out.append(("session", obj))
        else:
            out.append(("event", obj))
    return out, buf


def candle_date(ts):
    """TradingView 日K的时间戳是 UNIX 秒（UTC 00:00），转 YYYY-MM-DD。"""
    try:
        return datetime.fromtimestamp(float(ts), tz=timezone.utc).strftime("%Y-%m-%d")
    except (ValueError, TypeError, OSError, OverflowError):
        return ""


def candles_from_event(event, series="sds_1"):
    """从 timescale_update 事件提取 [{date,open,last,high,low,volume}, ...]。"""
    try:
        rows = event["p"][1][series]["s"]
    except (KeyError, IndexError, TypeError):
        return []
    out = []
    for r in rows:
        try:
            v = r["v"]
            d = candle_date(v[0])
            if not d:
                continue
            out.append({"date": d, "open": float(v[1]), "high": float(v[2]),
                        "low": float(v[3]), "last": float(v[4]),
                        "volume": float(v[5]) if len(v) > 5 else 0.0})
        except (KeyError, IndexError, TypeError, ValueError):
            continue
    return out


def normalize_candles(candles, limit):
    """按日期升序、去重（同日保留最后一条）、截断到 limit。"""
    by_date = {}
    for c in candles:
        if c.get("date"):
            by_date[c["date"]] = c
    rows = [by_date[k] for k in sorted(by_date)]
    return rows[-limit:] if limit and len(rows) > limit else rows


# ---------------------------------------------------------------------------
# 极简 WebSocket 客户端（RFC6455 子集：文本帧 + ping/pong + 掩码 + 可选代理）
# ---------------------------------------------------------------------------
class WS:
    def __init__(self, url, timeout=READ_TIMEOUT):
        m = re.match(r"wss://([^/:]+)(?::(\d+))?(/.*)$", url)
        if not m:
            raise ValueError("bad wss url: " + url)
        self.host = m.group(1)
        self.port = int(m.group(2) or 443)
        self.path = m.group(3)
        self.timeout = timeout
        self.sock = None
        self.buf = b""

    def connect(self):
        raw = self._tcp_socket()
        ctx = ssl.create_default_context()
        self.sock = ctx.wrap_socket(raw, server_hostname=self.host)
        self.sock.settimeout(self.timeout)
        key = base64.b64encode(os.urandom(16)).decode("ascii")
        req = (f"GET {self.path} HTTP/1.1\r\n"
               f"Host: {self.host}\r\n"
               f"Upgrade: websocket\r\nConnection: Upgrade\r\n"
               f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n"
               f"Origin: {ORIGIN}\r\nUser-Agent: {UA}\r\n\r\n")
        self.sock.sendall(req.encode("utf-8"))
        head = b""
        while b"\r\n\r\n" not in head:
            chunk = self.sock.recv(4096)
            if not chunk:
                raise IOError("handshake closed")
            head += chunk
        status = head.split(b"\r\n", 1)[0].decode("ascii", "ignore")
        if " 101 " not in status:
            raise IOError("handshake failed: " + status)
        self.buf = head.split(b"\r\n\r\n", 1)[1]
        return self

    def _tcp_socket(self):
        """若设置了 HTTPS_PROXY 且目标不在 NO_PROXY，则走 CONNECT 隧道；否则直连。"""
        proxy = os.environ.get("HTTPS_PROXY") or os.environ.get("https_proxy")
        no_proxy = os.environ.get("NO_PROXY") or os.environ.get("no_proxy") or ""
        bypass = any(self.host.endswith(x.strip().lstrip("."))
                     for x in no_proxy.split(",") if x.strip())
        if not proxy or bypass:
            return socket.create_connection((self.host, self.port), timeout=self.timeout)
        from urllib.parse import urlparse
        p = urlparse(proxy)
        ph, pp = p.hostname, p.port or (443 if p.scheme == "https" else 80)
        s = socket.create_connection((ph, pp), timeout=self.timeout)
        if p.scheme == "https":
            s = ssl.create_default_context().wrap_socket(s, server_hostname=ph)
        s.sendall(f"CONNECT {self.host}:{self.port} HTTP/1.1\r\n"
                  f"Host: {self.host}:{self.port}\r\n\r\n".encode("ascii"))
        resp = b""
        while b"\r\n\r\n" not in resp:
            chunk = s.recv(4096)
            if not chunk:
                raise IOError("proxy closed")
            resp += chunk
        if b" 200 " not in resp.split(b"\r\n", 1)[0]:
            raise IOError("proxy CONNECT: " + resp.split(b"\r\n", 1)[0].decode("ascii", "ignore"))
        return s

    def _read_exact(self, n):
        while len(self.buf) < n:
            chunk = self.sock.recv(65536)
            if not chunk:
                raise EOFError("socket closed")
            self.buf += chunk
        out, self.buf = self.buf[:n], self.buf[n:]
        return out

    def _send_frame(self, opcode, payload):
        mask = os.urandom(4)
        n = len(payload)
        head = bytearray([0x80 | opcode])
        if n < 126:
            head.append(0x80 | n)
        elif n < 65536:
            head.append(0x80 | 126)
            head += struct.pack("!H", n)
        else:
            head.append(0x80 | 127)
            head += struct.pack("!Q", n)
        head += mask
        body = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
        self.sock.sendall(bytes(head) + body)

    def send_text(self, text):
        self._send_frame(0x1, text.encode("utf-8"))

    def recv_text(self):
        """返回下一条文本消息；ping 自动回 pong；关闭帧返回 None。"""
        while True:
            b1, b2 = self._read_exact(2)
            opcode = b1 & 0x0F
            n = b2 & 0x7F
            if n == 126:
                n = struct.unpack("!H", self._read_exact(2))[0]
            elif n == 127:
                n = struct.unpack("!Q", self._read_exact(8))[0]
            if b2 & 0x80:
                mask = self._read_exact(4)
                data = bytes(c ^ mask[i % 4] for i, c in enumerate(self._read_exact(n)))
            else:
                data = self._read_exact(n)
            if opcode == 0x8:
                return None
            if opcode == 0x9:
                self._send_frame(0xA, data)
                continue
            if opcode in (0x1, 0x2):
                return data.decode("utf-8", "ignore")
            # 其它控制帧忽略

    def close(self):
        if self.sock:
            try:
                self.sock.close()
            except OSError:
                pass
            self.sock = None


# ---------------------------------------------------------------------------
# 拉取单个 symbol 的日K
# ---------------------------------------------------------------------------
def fetch_symbol(symbol, limit=2000, deadline=None):
    """返回 normalize 后的日K列表；失败抛异常。一个 symbol 一条连接，简单可靠。
    deadline：可选 wall-clock 绝对时限，超限立即停止尝试（交给上层备源）。"""
    def _dl(timeout):
        d = time.time() + timeout
        return min(d, deadline) if deadline is not None else d
    errors = []
    for url in ENDPOINTS:
        if deadline is not None and time.time() >= deadline:
            raise IOError("total budget exhausted")
        ws = None
        try:
            ws = WS(url).connect()
            # 1) 握手：等服务端先发 session_id，再设 token（顺序不能反）
            session = None
            pending = ""
            deadline = _dl(CONNECT_TIMEOUT)
            while time.time() < deadline and not session:
                msgs, pending = parse_stream(pending, ws.recv_text())
                for kind, payload in msgs:
                    if kind == "ping":
                        ws.send_text("~m~%d~m~%s" % (len(payload), payload))
                    elif kind == "session":
                        session = payload.get("session_id")
            if not session:
                raise IOError("no session id")

            # 2) 建图表会话并订阅日K
            ws.send_text(frame_message("set_auth_token", [AUTH_TOKEN]))
            cs = "cs_" + base64.b16encode(os.urandom(6)).decode("ascii").lower()
            ws.send_text(frame_message("chart_create_session", [cs, ""]))
            ws.send_text(frame_message("resolve_symbol", [
                cs, "sds_sym_0", "=" + json.dumps({"symbol": symbol,
                                                   "adjustment": "splits"},
                                                  separators=(",", ":"))]))
            ws.send_text(frame_message("create_series", [
                cs, "sds_1", "s0", "sds_sym_0", "1D", min(limit, BATCH), ""]))

            candles = []
            deadline = _dl(READ_TIMEOUT)
            while time.time() < deadline:
                msgs, pending = parse_stream(pending, ws.recv_text())
                for kind, payload in msgs:
                    if kind == "ping":
                        ws.send_text("~m~%d~m~%s" % (len(payload), payload))
                        continue
                    if kind != "event":
                        continue
                    name = payload.get("m")
                    if name == "timescale_update":
                        got = candles_from_event(payload)
                        if got:
                            # TradingView 偶发把已收到的 K线再推一遍：按日期归并去重
                            merged = {c["date"]: c for c in candles}
                            for c in got:
                                merged[c["date"]] = c
                            candles = [merged[k] for k in sorted(merged)]
                    elif name in ("series_completed", "symbol_error"):
                        if name == "symbol_error":
                            return []       # 该 symbol 不合法，交给下一个候选
                        need = limit - len(candles)
                        if need >= min(limit, BATCH) and len(candles) >= min(limit, BATCH):
                            ws.send_text(frame_message("request_more_data", [
                                cs, "sds_1", BATCH]))
                            deadline = _dl(READ_TIMEOUT)
                            continue
                        return normalize_candles(candles, limit)
            if candles:
                return normalize_candles(candles, limit)
            raise IOError("no candles in window")
        except Exception as e:
            errors.append(f"{url.split('//')[1].split('/')[0]}: {e}")
        finally:
            if ws:
                ws.close()
    raise IOError(" | ".join(errors))


# ---------------------------------------------------------------------------
# 带缓存 / 退避的对外入口
# ---------------------------------------------------------------------------
def _load_json(path, default):
    if not path.exists():
        return default
    try:
        return json.loads(path.read_text(encoding="utf-8")) or default
    except Exception:
        return default


def _save_json(path, obj):
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps(obj, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
    os.replace(tmp, path)


def _backoff_ok(code, fails, at):
    if not fails:
        return True
    delay = min(FAIL_BASE * (2 ** max(0, int(fails) - 1)), FAIL_MAX)
    return (time.time() - float(at or 0)) >= delay


# 网络级熔断：连续两个候选 symbol 都因连接异常失败 → 判定端点整体不可用，
# 暂停 10 分钟，避免 N 个大宗标的 × 3 端点 × 超时把 15s 刷新循环卡死。
_NET_DOWN_UNTIL = 0.0
NET_COOLDOWN = 600


def _network_down():
    return time.time() < _NET_DOWN_UNTIL


def fetch_daily(code, symbols, limit=2000, force=False):
    """App 侧入口：按候选 symbol 依次尝试，返回 (nodes, used_symbol)。
    全部失败返回 ([], "")，不抛异常（由 fetch_live 优雅降级）。
    """
    global _NET_DOWN_UNTIL
    symbols = [s for s in (symbols or []) if s]
    if not symbols or (_network_down() and not force):
        return [], ""
    now = time.time()
    cache = _load_json(CACHE_PATH, {})
    fails = _load_json(FAIL_PATH, {})
    # v3.18：缓存键含 limit，与 backup_kline 同规则，避免尾根短请求污染全量拉取。
    cache_key = f"{code}#{int(limit)}"

    if not force:
        hit = cache.get(cache_key)
        if hit and (now - float(hit.get("ts", 0))) < CACHE_TTL and hit.get("nodes"):
            # v3.18：缓存命中视为该 code 可用，清失败标记；否则缓存过期后
            # 即使数据已就绪仍要等满 1h 退避，形成「进程活着但源被卡死」。
            if code in fails:
                fails.pop(code)
                _save_json(FAIL_PATH, fails)
            return hit["nodes"], hit.get("symbol", "")

    f = fails.get(code) or {}
    if not force and not _backoff_ok(code, f.get("fails", 0), f.get("at", 0)):
        return [], ""

    conn_fails = 0
    tv_deadline = now + TV_TOTAL_BUDGET   # ★ 整体预算：超限立即转备源
    for sym in symbols:
        if time.time() >= tv_deadline:
            print(f"  ! tv kline {code}: 总预算 {TV_TOTAL_BUDGET}s 用尽，转备源", file=sys.stderr)
            break
        try:
            nodes = fetch_symbol(sym, limit=limit, deadline=tv_deadline)
            conn_fails = 0
        except Exception as e:
            conn_fails += 1
            print(f"  ! tv kline {code} {sym}: {e}", file=sys.stderr)
            if conn_fails >= 2:
                _NET_DOWN_UNTIL = time.time() + NET_COOLDOWN
                print(f"  ! TradingView 端点疑似不可达，熔断 {NET_COOLDOWN}s", file=sys.stderr)
                break
            continue
        if len(nodes) < 5:
            continue
        cache[cache_key] = {"ts": now, "symbol": sym, "nodes": nodes}
        _save_json(CACHE_PATH, cache)
        if code in fails:
            fails.pop(code)
            _save_json(FAIL_PATH, fails)
        return nodes, sym

    fails[code] = {"fails": int(f.get("fails", 0)) + 1, "at": now}
    _save_json(FAIL_PATH, fails)
    return [], ""


# ---------------------------------------------------------------------------
# 离线自测（无网络）
# ---------------------------------------------------------------------------
def selftest():
    f = frame_message("set_auth_token", [AUTH_TOKEN])
    assert f.startswith("~m~") and "~m~" in f[3:]
    n = int(f.split("~m~")[1])
    assert f[3 + len(str(n)) + 3:] == '{"m":"set_auth_token","p":["unauthorized_user_token"]}'

    raw = ("~m~10~m~" + json.dumps({"session_id": "abc"})) + \
          ("~m~10~m~" + json.dumps({"m": "ping", "p": []})) + "~m~4~m~~h~abc"
    kinds = [k for k, _ in parse_messages(raw)]
    assert kinds == ["session", "event", "ping"], kinds

    # 增量解析：一条消息拆两帧 + 下一帧补齐，不能丢消息
    m1 = frame_message("chart_create_session", ["cs_x", ""])
    half = len(m1) // 2
    a, rest = parse_stream("", m1[:half])
    assert a == [], a
    b, rest = parse_stream(rest, m1[half:])
    assert len(b) == 1 and b[0][0] == "event" and b[0][1]["m"] == "chart_create_session", b
    assert rest == "", repr(rest)

    assert candle_date(1704067200) == "2024-01-01", candle_date(1704067200)
    ev = {"m": "timescale_update", "p": [1, {"sds_1": {"s": [
        {"v": [1704067200, 10, 12, 9, 11, 100]},
        {"v": [1704153600, 11, 13, 10, 12, 120]},
    ]}}]}
    cs = candles_from_event(ev)
    assert len(cs) == 2 and cs[0]["date"] == "2024-01-01" and cs[1]["last"] == 12.0, cs
    norm = normalize_candles(cs + [cs[0]], 2)
    assert len(norm) == 2 and norm[0]["date"] == "2024-01-01", norm
    assert normalize_candles(cs, 1)[0]["date"] == "2024-01-02"

    print(f"[tv_kline selftest] PASS — {os.path.basename(__file__)} 纯函数/帧协议自测全部通过")


if __name__ == "__main__":
    if "--selftest" in sys.argv:
        selftest()
    elif "--symbol" in sys.argv:
        i = sys.argv.index("--symbol")
        sym = sys.argv[i + 1]
        limit = int(sys.argv[sys.argv.index("--limit") + 1]) if "--limit" in sys.argv else 20
        rows, used = fetch_daily("cli", [sym], limit=limit, force=True)
        print(f"symbol={used} rows={len(rows)}")
        for r in rows[:3] + (rows[-3:] if len(rows) > 3 else []):
            print(r)
    else:
        print(__doc__)
