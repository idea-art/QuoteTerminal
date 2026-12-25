(function () {
  'use strict';
  // 个股外部链接：MSN 财经（预解析映射表）+ stockanalysis（按代码规则构造）
  var MSN = {
    'hk00388': "https://www.msn.cn/zh-cn/money/stockdetails/388-hk-stock/fi-ah4ovh?ocid=ansMSNMoney11",
    'hk00668': "https://www.msn.cn/zh-cn/money/stockdetails/668-hk-stock/fi-d9baec?ocid=ansMSNMoney11",
    'hk00700': "https://www.msn.cn/zh-cn/money/stockdetails/700-hk-stock/fi-ah5lh7?ocid=ansMSNMoney11",
    'hk00883': "https://www.msn.cn/zh-cn/money/stockdetails/883-hk-stock/fi-ah6umw?ocid=ansMSNMoney11",
    'hk01810': "https://www.msn.cn/zh-cn/money/stockdetails/1810-hk-stock/fi-bgnyp2?ocid=ansMSNMoney11",
    'hk01818': "https://www.msn.cn/zh-cn/money/stockdetails/1818-hk-stock/fi-ah37h7?ocid=ansMSNMoney11",
    'hk01910': "https://www.msn.cn/zh-cn/money/stockdetails/1910-hk-stock/fi-ah3atc?ocid=ansMSNMoney11",
    'hk02015': "https://www.msn.cn/zh-cn/money/stockdetails/2015-hk-stock/fi-c2yrvh?ocid=ansMSNMoney11",
    'hk02020': "https://www.msn.cn/zh-cn/money/stockdetails/2020-hk-stock/fi-ah3ez2?ocid=ansMSNMoney11",
    'hk03690': "https://www.msn.cn/zh-cn/money/stockdetails/3690-hk-stock/fi-bgpeqh?ocid=ansMSNMoney11",
    'hk06862': "https://www.msn.cn/zh-cn/money/stockdetails/6862-hk-stock/fi-bgqe1h?ocid=ansMSNMoney11",
    'hk09618': "https://www.msn.cn/zh-cn/money/stockdetails/9618-hk-stock/fi-busxgh?ocid=ansMSNMoney11",
    'hk09927': "https://www.msn.cn/zh-cn/money/stockdetails/9927-hk-stock/fi-cijzkr?ocid=ansMSNMoney11",
    'hk09988': "https://www.msn.cn/zh-cn/money/stockdetails/9988-hk-stock/fi-bsrlk2?ocid=ansMSNMoney11",
    'hk09992': "https://www.msn.cn/zh-cn/money/stockdetails/9992-hk-stock/fi-bwypar?ocid=ansMSNMoney11",
    'hk09999': "https://www.msn.cn/zh-cn/money/stockdetails/9999-hk-stock/fi-buqubh?ocid=ansMSNMoney11",
    'sh000001': "https://www.msn.cn/zh-cn/money/stockdetails/000001-cn-index/fi-adfh77?ocid=ansMSNMoney11",
    'sh513050': "https://www.msn.cn/zh-cn/money/stockdetails/513050-cn-etf/fi-ad79im?ocid=ansMSNMoney11",
    'sh600489': "https://www.msn.cn/zh-cn/money/stockdetails/600489-cn-stock/fi-ad86im?ocid=ansMSNMoney11",
    'sh600519': "https://www.msn.cn/zh-cn/money/stockdetails/600519-cn-stock/fi-ad88mw?ocid=ansMSNMoney11",
    'sh601318': "https://www.msn.cn/zh-cn/money/stockdetails/601318-cn-stock/fi-ad99yc?ocid=ansMSNMoney11",
    'sh601899': "https://www.msn.cn/zh-cn/money/stockdetails/601899-cn-stock/fi-ad9fww?ocid=ansMSNMoney11",
    'sz000002': "https://www.msn.cn/zh-cn/money/stockdetails/000002-cn-stock/fi-adaipr?ocid=ansMSNMoney11",
    'sz002594': "https://www.msn.cn/zh-cn/money/stockdetails/002594-cn-stock/fi-adcw2w?ocid=ansMSNMoney11",
    'usaapl': "https://www.msn.cn/zh-cn/money/stockdetails/aapl-us-stock/fi-a1mou2?ocid=ansMSNMoney11",
    'usamd': "https://www.msn.cn/zh-cn/money/stockdetails/amd-us-stock/fi-a1ndww?ocid=ansMSNMoney11",
    'usant': "https://www.msn.cn/zh-cn/money/stockdetails/ant-us-stock/fi-daz1sm?ocid=ansMSNMoney11",
    'usintc': "https://www.msn.cn/zh-cn/money/stockdetails/intc-us-stock/fi-a1vmf2?ocid=ansMSNMoney11",
    'uslvmuy': "https://www.msn.cn/zh-cn/money/stockdetails/lvmuy-us-stock/fi-a2nj7w?ocid=ansMSNMoney11",
    'usmags': "https://www.msn.cn/zh-cn/money/stockdetails/mags-us-stock/fi-c9dn5r?ocid=ansMSNMoney11",
    'usmu': "https://www.msn.cn/zh-cn/money/stockdetails/mu-us-stock/fi-a1y4oc?ocid=ansMSNMoney11",
    'usnvda': "https://www.msn.cn/zh-cn/money/stockdetails/nvda-us-stock/fi-a1yv52?ocid=ansMSNMoney11",
    'uspdd': "https://www.msn.cn/zh-cn/money/stockdetails/pdd-us-stock/fi-bjojk2?ocid=ansMSNMoney11"
  };
  var ETF = { MAGS:1, SPY:1, QQQ:1, GLD:1, SLV:1, IWM:1, DIA:1, VTI:1, VOO:1,
    ARKK:1, SOXL:1, SOXS:1, TLT:1, HYG:1, LQD:1, USO:1, XLK:1, XLF:1,
    XLE:1, EEM:1, EFA:1, SCHD:1, VGT:1, IBIT:1 };

  function msnSearchUrl(code) {
    var q = code;
    var m = /^(sh|sz|hk|us)(.+)$/.exec(String(code).toLowerCase());
    if (m) q = m[2];
    return 'https://www.msn.cn/zh-cn/money?q=' + encodeURIComponent(q);
  }
  function msn(code) {
    var key = String(code).toLowerCase();
    return MSN[key] || msnSearchUrl(code);
  }
  function saPath(code) {
    var s = String(code).trim().toLowerCase();
    if (!s) return null;
    if (s.indexOf('hk') === 0) {
      var raw = s.slice(2);
      if (!/^\d+$/.test(raw)) return null;
      var num = raw;
      while (num.length > 4 && num.charAt(0) === '0') num = num.slice(1);
      while (num.length < 4) num = '0' + num;
      return '/quote/hkg/' + num + '/';
    }
    if (s.indexOf('us') === 0) {
      var raw2 = s.slice(2);
      if (!/^[a-z0-9.\-]+$/.test(raw2)) return null;
      var t = raw2.toUpperCase();
      if (ETF[t]) return '/etf/' + t.toLowerCase() + '/';
      return '/stocks/' + raw2 + '/';
    }
    if (s.indexOf('sh') === 0) {
      var r3 = s.slice(2);
      return /^\d+$/.test(r3) ? '/quote/sha/' + r3 + '/' : null;
    }
    if (s.indexOf('sz') === 0) {
      var r4 = s.slice(2);
      return /^\d+$/.test(r4) ? '/quote/she/' + r4 + '/' : null;
    }
    return null;
  }
  function stockanalysis(code) {
    // AH 两地上市：stockanalysis 常只收录 A 股，H 股 statistics 页 404；
    // 已通过同名镜像解析出 primary 时，外链直接跳到对应 A 股页。
    var key = String(code || '').toLowerCase();
    var f = (window.QT_FUND || {})[key];
    if (f && f.primary) code = f.primary;
    var p = saPath(code);
    return p ? 'https://stockanalysis.com' + p : null;
  }
  window.QTLinks = { msn: msn, stockanalysis: stockanalysis, msnSearchUrl: msnSearchUrl };
})();
