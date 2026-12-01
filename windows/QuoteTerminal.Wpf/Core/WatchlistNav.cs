namespace QuoteTerminal.Wpf.Core;

public enum WatchMenuAction
{
    OpenMsn,
    OpenXueqiu,
    OpenStockAnalysis,
    OpenFundamentals,
    OpenTradingView,
    CopyCode,
    RemoveWatch
}

public sealed record WatchMenuCommand(
    WatchMenuAction Action,
    string Title,
    string Glyph,
    bool Destructive = false);

public static class WatchlistNav
{
    public static List<WatchMenuCommand> MenuCommands(string code)
    {
        var outList = new List<WatchMenuCommand>
        {
            new(WatchMenuAction.OpenMsn, "在 MSN 财经打开", "↗")
        };

        if (LinkBuilders.Xueqiu(code) is not null)
        {
            outList.Add(new(WatchMenuAction.OpenXueqiu, "在浏览器打开雪球个股", "◇"));
        }
        if (LinkBuilders.StockAnalysis(code) is not null)
        {
            outList.Add(new(WatchMenuAction.OpenStockAnalysis, "stockanalysis.com", "◎"));
        }
        // 基本面窗口尚未移植到 WPF 切片，先不显示这一项，避免点了没反应。
        if (LinkBuilders.TradingView(code) is not null)
        {
            outList.Add(new(WatchMenuAction.OpenTradingView, "TradingView 品种页", "⌁"));
        }

        outList.Add(new(WatchMenuAction.CopyCode, $"复制代码 {code.ToUpperInvariant()}", "⧉"));
        outList.Add(new(WatchMenuAction.RemoveWatch, "移出自选", "✕", destructive: true));
        return outList;
    }

    public static string? Move(string? current, IReadOnlyList<string> codes, int delta)
    {
        if (codes.Count == 0) return null;
        var idx = current is null
            ? (delta > 0 ? -1 : 0)
            : codes.IndexOf(current);
        if (idx < 0) idx = delta > 0 ? -1 : 0;
        var next = Math.Clamp(idx + delta, 0, codes.Count - 1);
        return codes[next];
    }

    public static int ScrollWindowTop(
        int focusIndex, int windowTop, int visibleCount, int step, int total)
    {
        if (total <= 0 || visibleCount <= 0) return 0;
        var maxTop = Math.Max(0, total - visibleCount);
        var top = Math.Clamp(windowTop, 0, maxTop);
        var lastVisible = top + visibleCount - 1;

        if (focusIndex > lastVisible)
        {
            if (focusIndex - top > visibleCount) return Math.Min(maxTop, Math.Max(0, focusIndex - visibleCount + 2));
            return Math.Min(maxTop, top + step);
        }

        const int topEdge = 3;
        if (focusIndex <= top + topEdge)
        {
            if (top - focusIndex > visibleCount) return Math.Max(0, focusIndex - 2);
            return Math.Max(0, top - step);
        }

        return top;
    }

    public static int GridMove(int current, string direction, int count, int columns)
    {
        if (count <= 0) return -1;
        if (current < 0) current = 0;
        return direction switch
        {
            "up" => current - columns >= 0 ? current - columns : current,
            "down" => current + columns < count ? current + columns : current,
            "left" => current % columns > 0 ? current - 1 : current,
            "right" => current % columns < columns - 1 && current + 1 < count ? current + 1 : current,
            _ => current
        };
    }
}
