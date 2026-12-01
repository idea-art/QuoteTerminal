#!/usr/bin/env python3
"""bulk_news.py — 大宗标的（期货/外汇/贵金属/指数）相关新闻源（v2.54，零依赖/Py3.9）。

为什么需要
----------
腾讯个股新闻接口 `symbol=` 只认股票代码，大宗内部码（cmoil）与源符号（hf_OIL）
都返回 `bad prama`，所以 v2.47 起大宗点开新闻区一直是空的。
本模块改用**东方财富搜索 API**（免鉴权、国内可直连），按每标的在 bulk_catalog.json
里配置的精准中文关键词（news 字段）搜索新闻，返回与个股新闻完全一致的 5 字段结构，
让 build_bridge / DataStore / NewsPanel / NewsReaderWindow 全链路零改动直接复用。

接口（实测 2026-11-22）:
  https://search-api-web.eastmoney.com/search/jsonp?cb=&param=<urlencoded JSON>
  param.type=["cmsArticleWebOld"], sort=time, pageSize=n
  返回 result.cmsArticleWebOld = [{date,title,content,mediaName,url,code}, ...]

相关性控制
----------
东财按关键词全文搜索，宽泛词（如"美元人民币"）会混入无关新闻。两级过滤：
  1. 目录里为每个标的精选辨识度高的中文词（如"在岸人民币""WTI原油"）；
  2. 标题必须命中关键词的核心词（2-gram 或完整词），否则丢弃。
过滤后仍为空时返回空列表（App 显示"暂无相关新闻"），不塞噪声。

纯函数 parse/search 可离线 selftest（注入 fetcher）。
"""
import json
import os
import re
import sys
import urllib.parse
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
UA = {"User-Agent": ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
                     "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36")}
SEARCH_URL = "https://search-api-web.eastmoney.com/search/jsonp?cb=&param={param}"
TIMEOUT = 12
DEFAULT_LIMIT = 10


def load_keywords():
    """读共享目录 → {code: news_keyword}；无文件返回空。"""
    p = HERE / "bulk_catalog.json"
    try:
        obj = json.loads(p.read_text(encoding="utf-8"))
    except Exception:
        return {}
    return {str(x["code"]).lower(): str(x["news"]).strip()
            for x in obj.get("instruments", []) if x.get("code") and x.get("news")}


KEYWORDS = load_keywords()


def build_url(keyword, n=DEFAULT_LIMIT):
    param = {
        "uid": "", "keyword": keyword, "type": ["cmsArticleWebOld"],
        "client": "web", "clientType": "web", "clientVersion": "curr",
        "param": {"cmsArticleWebOld": {
            "searchScope": "default", "sort": "time", "pageIndex": 1,
            "pageSize": n, "preTag": "", "postTag": ""}},
    }
    return SEARCH_URL.format(param=urllib.parse.quote(
        json.dumps(param, ensure_ascii=False, separators=(",", ":"))))


def _core_terms(keyword):
    """从关键词提取核心匹配词：完整词 + 关键子词。用于标题/摘要相关性过滤。"""
    terms = {keyword}
    # 常见主词：命中其一即可认为相关（避免"在岸人民币"这种窄词漏掉真实新闻）
    for stem in ("原油", "黄金", "白银", "铜", "镍", "锌", "人民币", "汇率", "美元指数",
                 "美元", "天然气", "国债逆回购", "逆回购", "沪深300", "上证50",
                 "中证500", "中证全指", "中证流通", "A50", "白银ETF", "欧元", "英镑",
                 "日元", "澳元", "纽元", "港元", "宽基ETF", "A股"):
        if stem in keyword:
            terms.add(stem)
    # "沪深300指数"这类带"指数"后缀的，去掉后缀再匹配一次
    if keyword.endswith("指数") or keyword.endswith("期指"):
        terms.add(keyword[:-2])
    return {t for t in terms if t}


def parse_em_search(text, keyword, n=DEFAULT_LIMIT):
    """解析东财搜索响应 → [{id,title,time,src,url}]，按标题相关性过滤。"""
    if not text:
        return []
    try:
        obj = json.loads(text.strip())
    except (ValueError, TypeError):
        return []
    rows = ((obj.get("result") or {}).get("cmsArticleWebOld") or [])
    terms = _core_terms(keyword)
    out = []
    for r in rows:
        title = (r.get("title") or "").strip()
        url = (r.get("url") or "").strip()
        if not title or not url or not url.startswith("http"):
            continue
        # 标题或摘要须命中核心词：过窄的标题匹配会漏掉"宽基ETF"这类实质相关但不含指数名的新闻；
        # 摘要参与匹配可救回它们，同时仍排除完全无关的新闻（如 Databricks 融资）。
        summary = (r.get("content") or "")
        if not any(t in title or t in summary for t in terms):
            continue
        out.append({
            "id": str(r.get("code") or url),
            "title": title,
            "time": _norm_time(r.get("date", "")),
            "src": (r.get("mediaName") or "").strip(),
            "url": url,
        })
        if len(out) >= n:
            break
    return out


def _norm_time(t):
    t = (t or "").strip()
    m = re.match(r"(\d{4})-?(\d{2})-?(\d{2})[\s]+(\d{2}):(\d{2}):(\d{2})", t)
    if m:
        return f"{m.group(1)}-{m.group(2)}-{m.group(3)} {m.group(4)}:{m.group(5)}:{m.group(6)}"
    return t


def fetch_news(code, n=DEFAULT_LIMIT, fetcher=None):
    """按大宗内部码抓新闻；无关键词或抓取失败返回 []。fetcher 可注入（selftest）。"""
    kw = KEYWORDS.get(str(code).lower())
    if not kw:
        return []
    try:
        text = (fetcher or _http)(build_url(kw, n))
        return parse_em_search(text, kw, n)
    except Exception:
        return []


def _http(url):
    req = urllib.request.Request(url, headers=UA)
    with urllib.request.urlopen(req, timeout=TIMEOUT) as resp:
        return resp.read().decode("utf-8", "ignore")


def selftest():
    assert len(KEYWORDS) == 35 and KEYWORDS["cmoil"] == "布伦特原油", KEYWORDS.get("cmoil")
    assert KEYWORDS["cmusdcny"] == "人民币汇率" and KEYWORDS["cmcsi300"] == "沪深300指数"

    url = build_url("布伦特原油", 5)
    assert "cmsArticleWebOld" in urllib.parse.unquote(url) and "布伦特原油" in urllib.parse.unquote(url)

    # 解析 + 相关性过滤：伪响应含一条相关、一条无关
    payload = json.dumps({"result": {"cmsArticleWebOld": [
        {"date": "2026-11-22 09:12:00", "title": "布伦特原油期货价格走高", "mediaName": "证券时报",
         "url": "http://finance.eastmoney.com/a/1.html", "code": "001"},
        {"date": "2026-11-22 09:13:00", "title": "Databricks 正洽谈融资", "mediaName": "财联社",
         "url": "http://finance.eastmoney.com/a/2.html", "code": "002"},
    ]}})
    rows = parse_em_search(payload, "布伦特原油", 10)
    assert len(rows) == 1 and rows[0]["title"].startswith("布伦特"), rows
    assert rows[0]["time"] == "2026-11-22 09:12:00" and rows[0]["src"] == "证券时报", rows
    assert rows[0]["id"] == "001" and rows[0]["url"].startswith("http"), rows

    # 注入 fetcher：整链路
    got = fetch_news("cmoil", fetcher=lambda u: payload)
    assert len(got) == 1 and got[0]["id"] == "001", got
    assert fetch_news("unknown", fetcher=lambda u: payload) == []
    assert fetch_news("cmoil", fetcher=lambda u: "BAD") == []

    print(f"[bulk_news selftest] PASS — {len(KEYWORDS)} 个关键词/解析/相关性过滤/注入全通过")


if __name__ == "__main__":
    if "--selftest" in sys.argv:
        selftest()
    elif "--code" in sys.argv:
        c = sys.argv[sys.argv.index("--code") + 1]
        n = int(sys.argv[sys.argv.index("--n") + 1]) if "--n" in sys.argv else 5
        rows = fetch_news(c, n)
        print(f"code={c} keyword={KEYWORDS.get(c)} rows={len(rows)}")
        for r in rows:
            print(r["time"], r["src"], r["title"][:50])
    else:
        print(__doc__)
