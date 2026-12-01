"""按交易日历 + 时区计算 A股/港股/美股的实时开收盘状态。

供 fetch_live.py / ingest.py / ingest_live.py / build_bridge.py 共用，
替换此前写死的 "港股/沪深交易中 · 美股已收盘"。

设计要点：
- 只用标准库，纯函数、可单测（compute 接受可选 now，便于测试任意时刻）。
- 时区用固定偏移的 datetime.timezone，避免依赖系统 tz 数据库。
  北京时间 = UTC+8；美东夏令时 = UTC-4，冬令时 = UTC-5。
- 美股夏令时规则（美国 2007 起）：3 月第二个周日 02:00 起，至 11 月第一个周日 02:00 止。
- 交易时段（当地时间，含 5 分钟集合竞价/缓冲边界，取宽松区间，仅用于状态提示，不做精确交易日历/节假日）：
  * 沪深：09:25-11:35、12:55-15:05（UTC+8）
  * 港股：09:15-12:10、12:55-16:10（UTC+8）
  * 美股：09:25-16:05（美东，含盘前盘后缓冲）
- 周末（周六/周日）一律休市。法定节假日无法从纯日历推断，属已知限制；
  但快照时间戳交叉校验能覆盖大多数场景（见 fetch_live 调用处）。
"""

from datetime import datetime, timedelta, timezone

CN_TZ = timezone(timedelta(hours=8))       # 北京时间
US_ET_STD = timezone(timedelta(hours=-5))  # 美东冬令时 EST
US_ET_DST = timezone(timedelta(hours=-4))  # 美东夏令时 EDT


def _nth_sunday(year, month, n):
    """返回 year-month 的第 n 个周日（day 数值）。"""
    first = datetime(year, month, 1)
    # weekday(): Mon=0 ... Sun=6
    first_sunday = 1 + ((6 - first.weekday()) % 7)
    return first_sunday + (n - 1) * 7


def us_eastern_tz(now_utc):
    """按美国夏令时规则返回此刻美东应使用的 tzinfo。"""
    y = now_utc.year
    dst_start = datetime(y, 3, _nth_sunday(y, 3, 2), 2, 0, tzinfo=US_ET_STD)  # 3月第2个周日 02:00 EST
    dst_end = datetime(y, 11, _nth_sunday(y, 11, 1), 2, 0, tzinfo=US_ET_DST)  # 11月第1个周日 02:00 EDT
    return US_ET_DST if dst_start <= now_utc < dst_end else US_ET_STD


def _phase(hm, sessions, pre_open, lunch=None):
    """返回 'open' / 'lunch' / 'pre' / 'closed'。hm 为当地分钟数。"""
    if any(a <= hm <= b for a, b in sessions):
        return "open"
    if lunch and lunch[0] <= hm <= lunch[1]:
        return "lunch"
    if pre_open[0] <= hm < pre_open[1]:
        return "pre"
    return "closed"


def cn_phase(local):
    """沪深所处阶段（北京时间）。午休 11:35-12:55。"""
    if local.weekday() >= 5:
        return "weekend"
    return _phase(local.hour * 60 + local.minute,
                  [(9 * 60 + 25, 11 * 60 + 35), (12 * 60 + 55, 15 * 60 + 5)],
                  pre_open=(8 * 60 + 30, 9 * 60 + 25),
                  lunch=(11 * 60 + 35, 12 * 60 + 55))


def hk_phase(local):
    """港股所处阶段（北京时间，香港同时区）。午休 12:10-12:55。"""
    if local.weekday() >= 5:
        return "weekend"
    return _phase(local.hour * 60 + local.minute,
                  [(9 * 60 + 15, 12 * 60 + 10), (12 * 60 + 55, 16 * 60 + 10)],
                  pre_open=(8 * 60 + 45, 9 * 60 + 15),
                  lunch=(12 * 60 + 10, 12 * 60 + 55))


def us_phase(now_utc):
    """美股所处阶段（美东时间 09:25-16:05，自动夏令时）。盘前 04:00-09:25。"""
    et = now_utc.astimezone(us_eastern_tz(now_utc))
    if et.weekday() >= 5:
        return "weekend"
    return _phase(et.hour * 60 + et.minute,
                  [(9 * 60 + 25, 16 * 60 + 5)],
                  pre_open=(4 * 60, 9 * 60 + 25))


_PHASE_TEXT = {
    "open": "交易中",
    "lunch": "午间休市",
    "pre": "待开盘",
    "closed": "已收盘",
    "weekend": "休市",
}


def compute(now=None):
    """返回左侧栏展示的市场状态文案：沪深X · 港股Y · 美股Z。
    每市场状态 ∈ {交易中, 午间休市, 待开盘, 已收盘, 休市(周末)}。"""
    now = now or datetime.now(timezone.utc)
    if now.tzinfo is None:
        now = now.replace(tzinfo=timezone.utc)
    cn = now.astimezone(CN_TZ)
    a, h, u = cn_phase(cn), hk_phase(cn), us_phase(now)
    return f"沪深{_PHASE_TEXT[a]} · 港股{_PHASE_TEXT[h]} · 美股{_PHASE_TEXT[u]}"


def detail(now=None):
    """返回结构化状态（供测试），字段：cn/hk/us ∈ {open,lunch,pre,closed,weekend}。"""
    now = now or datetime.now(timezone.utc)
    if now.tzinfo is None:
        now = now.replace(tzinfo=timezone.utc)
    cn = now.astimezone(CN_TZ)
    return {"cn": cn_phase(cn), "hk": hk_phase(cn), "us": us_phase(now)}


if __name__ == "__main__":
    print(compute())
    print(detail())
