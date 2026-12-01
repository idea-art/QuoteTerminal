namespace QuoteTerminal.Wpf.Core;

public static class CoreSelfTest
{
    public static List<string> Run()
    {
        var errors = new List<string>();
        Check(errors, LinkBuilders.Xueqiu("hk00700") == "https://xueqiu.com/S/00700", "xueqiu hk00700");
        Check(errors, LinkBuilders.Xueqiu("hkHSCEI") == "https://xueqiu.com/S/HKHSCEI", "xueqiu hkHSCEI");
        Check(errors, LinkBuilders.Xueqiu("usBRK.B") == "https://xueqiu.com/S/BRK.B", "xueqiu usBRK.B");
        Check(errors, LinkBuilders.Xueqiu("usIXIC") == "https://xueqiu.com/S/.IXIC", "xueqiu usIXIC");
        Check(errors, LinkBuilders.Xueqiu("cmbtc") is null, "xueqiu cmbtc disabled");
        Check(errors, LinkBuilders.StockAnalysis("sh601318") == "https://stockanalysis.com/quote/sha/601318/", "stockanalysis sh601318");
        Check(errors, LinkBuilders.StockAnalysis("usMAGS") == "https://stockanalysis.com/etf/mags/", "stockanalysis ETF");
        Check(errors, LinkBuilders.TradingView("cmoil") == "https://cn.tradingview.com/symbols/TVC-UKOIL/", "tradingview cmoil");

        var stock = WatchlistNav.MenuCommands("hk00700");
        Check(errors, stock.Count >= 6 && stock[1].Action == WatchMenuAction.OpenXueqiu, "stock menu xueqiu position");
        var bulk = WatchlistNav.MenuCommands("cmbtc");
        Check(errors, bulk.All(x => x.Action != WatchMenuAction.OpenXueqiu), "bulk menu no xueqiu");
        Check(errors, WatchlistNav.GridMove(0, "left", 6, 2) == 0, "grid left boundary");
        Check(errors, WatchlistNav.GridMove(1, "right", 6, 2) == 1, "grid right boundary");
        Check(errors, WatchlistNav.Move("hk00700", new[] { "sh601318", "hk00700", "uspdd" }, 1) == "uspdd", "nav move");
        return errors;
    }

    private static void Check(List<string> errors, bool ok, string name)
    {
        if (!ok) errors.Add(name);
    }
}
