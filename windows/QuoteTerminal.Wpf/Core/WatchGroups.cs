namespace QuoteTerminal.Wpf.Core;

public enum WatchGroupKind
{
    AShare,
    HK,
    US,
    Bulk,
    Other
}

public sealed class WatchGroup
{
    public WatchGroupKind Kind { get; }
    public string Title { get; }
    public List<WatchItem> Items { get; } = new();

    public WatchGroup(WatchGroupKind kind, string title)
    {
        Kind = kind;
        Title = title;
    }
}

public static class WatchGroups
{
    public static readonly WatchGroupKind[] Ordered =
    {
        WatchGroupKind.AShare,
        WatchGroupKind.HK,
        WatchGroupKind.US,
        WatchGroupKind.Bulk,
        WatchGroupKind.Other
    };

    public static string Title(WatchGroupKind kind) => kind switch
    {
        WatchGroupKind.AShare => "中国A股",
        WatchGroupKind.HK => "港股",
        WatchGroupKind.US => "美股",
        WatchGroupKind.Bulk => "大宗",
        _ => "其他"
    };

    public static WatchGroupKind ForCode(string code)
    {
        var s = (code ?? "").Trim().ToLowerInvariant();
        if (s.StartsWith("cm", StringComparison.Ordinal)) return WatchGroupKind.Bulk;
        if (s.StartsWith("sh", StringComparison.Ordinal) ||
            s.StartsWith("sz", StringComparison.Ordinal) ||
            s.StartsWith("bj", StringComparison.Ordinal)) return WatchGroupKind.AShare;
        if (s.StartsWith("hk", StringComparison.Ordinal)) return WatchGroupKind.HK;
        if (s.StartsWith("us", StringComparison.Ordinal)) return WatchGroupKind.US;
        return WatchGroupKind.Other;
    }

    public static List<WatchGroup> Grouped(IEnumerable<WatchItem> items)
    {
        var buckets = new Dictionary<WatchGroupKind, WatchGroup>();
        foreach (var item in items)
        {
            var kind = ForCode(item.Code);
            if (!buckets.TryGetValue(kind, out var group))
            {
                group = new WatchGroup(kind, Title(kind));
                buckets[kind] = group;
            }
            group.Items.Add(item);
        }

        return Ordered
            .Where(buckets.ContainsKey)
            .Select(kind => buckets[kind])
            .ToList();
    }

    public static List<string> FlattenedCodes(IEnumerable<WatchItem> items) =>
        Grouped(items).SelectMany(g => g.Items).Select(i => i.Code).ToList();
}
