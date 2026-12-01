using System.Text.Json;

namespace QuoteTerminal.Wpf.Core;

public static class LinkBuilders
{
    private static readonly HashSet<string> EtfTickers = new(StringComparer.OrdinalIgnoreCase)
    {
        "MAGS", "SPY", "QQQ", "GLD", "SLV", "IWM", "DIA", "VTI", "VOO",
        "ARKK", "SOXL", "SOXS", "TLT", "HYG", "LQD", "USO", "XLK", "XLF",
        "XLE", "EEM", "EFA", "SCHD", "VGT", "IBIT"
    };

    private static readonly HashSet<string> HkIndexSymbols = new(StringComparer.OrdinalIgnoreCase)
    {
        "HSI", "HSCEI", "HSTECH", "HSCCI", "HSAHP"
    };

    private static readonly HashSet<string> UsIndexSymbols = new(StringComparer.OrdinalIgnoreCase)
    {
        "IXIC", "DJI", "INX"
    };

    private static readonly Dictionary<string, string> MsnKnown = new(StringComparer.OrdinalIgnoreCase)
    {
        ["hk00700"] = "https://www.msn.cn/zh-cn/money/stockdetails/700-hk-stock/fi-ah5lh7?ocid=ansMSNMoney11",
        ["hk00388"] = "https://www.msn.cn/zh-cn/money/stockdetails/388-hk-stock/fi-ah4ovh?ocid=ansMSNMoney11",
        ["hk01810"] = "https://www.msn.cn/zh-cn/money/stockdetails/1810-hk-stock/fi-bgnyp2?ocid=ansMSNMoney11",
        ["hk03690"] = "https://www.msn.cn/zh-cn/money/stockdetails/3690-hk-stock/fi-bgpeqh?ocid=ansMSNMoney11",
        ["hk09618"] = "https://www.msn.cn/zh-cn/money/stockdetails/9618-hk-stock/fi-busxgh?ocid=ansMSNMoney11",
        ["hk06862"] = "https://www.msn.cn/zh-cn/money/stockdetails/6862-hk-stock/fi-bgqe1h?ocid=ansMSNMoney11",
        ["sh601318"] = "https://www.msn.cn/zh-cn/money/stockdetails/601318-cn-stock/fi-ad99yc?ocid=ansMSNMoney11",
        ["sh600489"] = "https://www.msn.cn/zh-cn/money/stockdetails/600489-cn-stock/fi-ad86im?ocid=ansMSNMoney11",
        ["sh513050"] = "https://www.msn.cn/zh-cn/money/stockdetails/513050-cn-etf/fi-ad79im?ocid=ansMSNMoney11",
        ["sh000001"] = "https://www.msn.cn/zh-cn/money/stockdetails/000001-cn-index/fi-adfh77?ocid=ansMSNMoney11",
        ["sz000001"] = "https://www.msn.cn/zh-cn/money/stockdetails/000001-cn-stock/fi-adaimw?ocid=ansMSNMoney11",
        ["sh601398"] = "https://www.msn.cn/zh-cn/money/stockdetails/601398-cn-stock/fi-ad9b1h?ocid=ansMSNMoney11",
        ["uspdd"] = "https://www.msn.cn/zh-cn/money/stockdetails/pdd-us-stock/fi-bjojk2?ocid=ansMSNMoney11"
    };

    private static Dictionary<string, List<string>>? _bulkTvMap;

    public static string Normalize(string code) => (code ?? "").Trim().ToLowerInvariant();

    public static string? Xueqiu(string code)
    {
        var s = Normalize(code);
        if (s.Length == 0) return null;

        if (s.StartsWith("hk", StringComparison.Ordinal))
        {
            var raw = s[2..];
            if (raw.Length is > 0 and <= 5 && raw.All(char.IsDigit))
            {
                return "https://xueqiu.com/S/" + raw.PadLeft(5, '0');
            }
            var upper = raw.ToUpperInvariant();
            if (HkIndexSymbols.Contains(upper)) return "https://xueqiu.com/S/HK" + upper;
            return null;
        }

        if (s.StartsWith("us", StringComparison.Ordinal))
        {
            var raw = s[2..];
            if (raw.Length == 0 || !raw.All(c => char.IsLetterOrDigit(c) || c == '.' || c == '-')) return null;
            var upper = raw.ToUpperInvariant();
            return "https://xueqiu.com/S/" + (UsIndexSymbols.Contains(upper) ? "." + upper : upper);
        }

        if (s.StartsWith("sh", StringComparison.Ordinal) ||
            s.StartsWith("sz", StringComparison.Ordinal) ||
            s.StartsWith("bj", StringComparison.Ordinal))
        {
            var raw = s[2..];
            if (raw.Length != 6 || !raw.All(char.IsDigit)) return null;
            return "https://xueqiu.com/S/" + s[..2].ToUpperInvariant() + raw;
        }

        return null;
    }

    public static string? StockAnalysis(string code)
    {
        var s = Normalize(code);
        if (s.StartsWith("us", StringComparison.Ordinal))
        {
            var ticker = s[2..];
            if (ticker.Length == 0 || !ticker.All(c => char.IsLetterOrDigit(c) || c == '.' || c == '-')) return null;
            return EtfTickers.Contains(ticker)
                ? $"https://stockanalysis.com/etf/{ticker.ToLowerInvariant()}/"
                : $"https://stockanalysis.com/stocks/{ticker.ToLowerInvariant()}/";
        }

        if (s.StartsWith("hk", StringComparison.Ordinal))
        {
            var raw = s[2..];
            if (raw.Length == 0 || !raw.All(char.IsDigit)) return null;
            var num = raw;
            while (num.Length > 4 && num.StartsWith('0')) num = num[1..];
            num = num.PadLeft(4, '0');
            return $"https://stockanalysis.com/quote/hkg/{num}/";
        }

        if (s.StartsWith("sh", StringComparison.Ordinal))
        {
            var raw = s[2..];
            return raw.Length > 0 && raw.All(char.IsDigit)
                ? $"https://stockanalysis.com/quote/sha/{raw}/"
                : null;
        }

        if (s.StartsWith("sz", StringComparison.Ordinal))
        {
            var raw = s[2..];
            return raw.Length > 0 && raw.All(char.IsDigit)
                ? $"https://stockanalysis.com/quote/she/{raw}/"
                : null;
        }

        return null;
    }

    public static string? TradingView(string code)
    {
        var s = Normalize(code);
        if (!s.StartsWith("cm", StringComparison.Ordinal)) return null;
        if (_bulkTvMap is null) _bulkTvMap = LoadBulkTvMap();

        if (!_bulkTvMap.TryGetValue(s, out var symbols)) return null;
        foreach (var symbol in symbols)
        {
            var idx = symbol.IndexOf(':');
            if (idx <= 0 || idx == symbol.Length - 1) continue;
            var exchange = symbol[..idx];
            var ticker = symbol[(idx + 1)..];
            if (exchange.All(IsTvChar) && ticker.All(IsTvChar))
            {
                return $"https://cn.tradingview.com/symbols/{exchange}-{ticker}/";
            }
        }
        return null;
    }

    public static string? Msn(string code) => MsnKnown.TryGetValue(Normalize(code), out var url) ? url : null;

    public static string? Primary(string code)
    {
        var tv = TradingView(code);
        if (tv is not null) return tv;
        return Msn(code) ?? StockAnalysis(code) ?? TradingView(code);
    }

    private static bool IsTvChar(char c) =>
        char.IsLetterOrDigit(c) || c is '.' or '_' or '-' or '!' or '^' or '=';

    private static Dictionary<string, List<string>> LoadBulkTvMap()
    {
        var result = new Dictionary<string, List<string>>(StringComparer.OrdinalIgnoreCase);
        try
        {
            var path = Path.Combine(App.BridgeDirectory, "bulk_catalog.json");
            if (!File.Exists(path)) return result;
            using var doc = JsonDocument.Parse(File.ReadAllText(path));
            if (!doc.RootElement.TryGetProperty("instruments", out var arr) ||
                arr.ValueKind != JsonValueKind.Array) return result;

            foreach (var item in arr.EnumerateArray())
            {
                if (!item.TryGetProperty("code", out var codeEl)) continue;
                var code = codeEl.GetString();
                if (string.IsNullOrWhiteSpace(code)) continue;
                if (!item.TryGetProperty("tv", out var tvEl) || tvEl.ValueKind != JsonValueKind.Array) continue;

                var symbols = tvEl.EnumerateArray()
                    .Select(x => x.GetString())
                    .Where(x => !string.IsNullOrWhiteSpace(x))
                    .Select(x => x!)
                    .ToList();
                result[code] = symbols;
            }
        }
        catch
        {
            // 映射加载失败时只影响大宗 TradingView 兜底，不阻塞主界面。
        }
        return result;
    }
}
