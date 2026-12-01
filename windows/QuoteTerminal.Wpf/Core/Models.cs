using System.Text.Json.Serialization;

namespace QuoteTerminal.Wpf.Core;

public sealed class WatchItem
{
    [JsonPropertyName("code")]
    public string Code { get; set; } = "";

    [JsonPropertyName("name")]
    public string Name { get; set; } = "";

    [JsonPropertyName("market")]
    public string Market { get; set; } = "";
}

public sealed class Quote
{
    [JsonPropertyName("name")] public string Name { get; set; } = "";
    [JsonPropertyName("price")] public double Price { get; set; }
    [JsonPropertyName("prev_close")] public double PrevClose { get; set; }
    [JsonPropertyName("open")] public double Open { get; set; }
    [JsonPropertyName("high")] public double High { get; set; }
    [JsonPropertyName("low")] public double Low { get; set; }
    [JsonPropertyName("volume")] public double Volume { get; set; }
    [JsonPropertyName("amount")] public double Amount { get; set; }
    [JsonPropertyName("change")] public double Change { get; set; }
    [JsonPropertyName("change_percent")] public double ChangePercent { get; set; }
    [JsonPropertyName("turnover_rate")] public double TurnoverRate { get; set; }
    [JsonPropertyName("pe_ratio")] public double PeRatio { get; set; }
    [JsonPropertyName("pb_ratio")] public double PbRatio { get; set; }
    [JsonPropertyName("market_cap")] public double MarketCap { get; set; }
    [JsonPropertyName("time")] public string Time { get; set; } = "";
}

public sealed class Bar
{
    [JsonPropertyName("date")] public string Date { get; set; } = "";
    [JsonPropertyName("open")] public double Open { get; set; }
    [JsonPropertyName("close")] public double Close { get; set; }
    [JsonPropertyName("high")] public double High { get; set; }
    [JsonPropertyName("low")] public double Low { get; set; }
    [JsonPropertyName("volume")] public double Volume { get; set; }
    [JsonPropertyName("amount")] public double Amount { get; set; }
}

public sealed class MinutePoint
{
    [JsonPropertyName("t")] public string Time { get; set; } = "";
    [JsonPropertyName("p")] public double Price { get; set; }
    [JsonPropertyName("cv")] public double CumulativeVolume { get; set; }
    [JsonPropertyName("ca")] public double CumulativeAmount { get; set; }
}

public sealed class NewsItem
{
    [JsonPropertyName("id")] public string Id { get; set; } = "";
    [JsonPropertyName("title")] public string Title { get; set; } = "";
    [JsonPropertyName("time")] public string Time { get; set; } = "";
    [JsonPropertyName("src")] public string Source { get; set; } = "";
    [JsonPropertyName("url")] public string Url { get; set; } = "";
}

public sealed class BridgeSnapshot
{
    [JsonPropertyName("schema")] public int Schema { get; set; }
    [JsonPropertyName("source")] public string Source { get; set; } = "";
    [JsonPropertyName("captured_at")] public string CapturedAt { get; set; } = "";
    [JsonPropertyName("market_status")] public string MarketStatus { get; set; } = "连接中…";
    [JsonPropertyName("watchlist")] public List<WatchItem> Watchlist { get; set; } = new();
    [JsonPropertyName("quotes")] public Dictionary<string, Quote> Quotes { get; set; } = new(StringComparer.OrdinalIgnoreCase);
    [JsonPropertyName("klines")] public Dictionary<string, List<Bar>> Klines { get; set; } = new(StringComparer.OrdinalIgnoreCase);
    [JsonPropertyName("minutes")] public Dictionary<string, List<MinutePoint>> Minutes { get; set; } = new(StringComparer.OrdinalIgnoreCase);
    [JsonPropertyName("news")] public Dictionary<string, List<NewsItem>> News { get; set; } = new(StringComparer.OrdinalIgnoreCase);
    [JsonPropertyName("holdings")] public Dictionary<string, List<HoldingPoint>> Holdings { get; set; } = new(StringComparer.OrdinalIgnoreCase);
}

public sealed class HoldingPoint
{
    [JsonPropertyName("date")] public string Date { get; set; } = "";
    [JsonPropertyName("ratio")] public double Ratio { get; set; }
    [JsonPropertyName("shares")] public double Shares { get; set; }
    [JsonPropertyName("cap")] public double Cap { get; set; }
}
