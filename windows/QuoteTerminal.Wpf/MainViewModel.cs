using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Globalization;
using System.Windows.Media;
using QuoteTerminal.Wpf.Core;

namespace QuoteTerminal.Wpf;

public abstract class WatchRowBase : INotifyPropertyChanged
{
    public event PropertyChangedEventHandler? PropertyChanged;
    protected void Raise(params string[] names)
    {
        foreach (var name in names) PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(name));
    }
}

public sealed class WatchGroupHeaderVm : WatchRowBase
{
    public string Title { get; }
    public int Count { get; }

    public WatchGroupHeaderVm(string title, int count)
    {
        Title = title;
        Count = count;
    }
}

public sealed class WatchRowVm : WatchRowBase
{
    private static readonly SolidColorBrush UpText = new(Color.FromRgb(0xE0, 0x5C, 0x5C));
    private static readonly SolidColorBrush DownText = new(Color.FromRgb(0x4C, 0xAF, 0x7D));
    private static readonly SolidColorBrush FlatText = new(Color.FromRgb(0x9A, 0xA0, 0xA8));
    private static readonly SolidColorBrush AccentText = new(Color.FromRgb(0xF2, 0xC9, 0x4C));
    private static readonly SolidColorBrush NormalText = new(Color.FromRgb(0xE9, 0xE7, 0xE2));

    private bool _isSelected;
    private bool _isFocused;
    private Quote? _quote;

    public WatchItem Item { get; }
    public string Code => Item.Code.ToUpperInvariant();
    public string Name => string.IsNullOrWhiteSpace(Item.Name) ? Code : Item.Name;

    public Quote? Quote
    {
        get => _quote;
        set
        {
            _quote = value;
            Raise(nameof(Quote), nameof(PriceText), nameof(ChangeText), nameof(ChangeBrush));
        }
    }

    public string PriceText => _quote is null
        ? "—"
        : _quote.Price.ToString("F2", CultureInfo.InvariantCulture);

    public string ChangeText => _quote is null
        ? "—"
        : (_quote.ChangePercent >= 0 ? "+" : "") +
          _quote.ChangePercent.ToString("F2", CultureInfo.InvariantCulture) + "%";

    public Brush ChangeBrush => _quote is null
        ? FlatText
        : _quote.ChangePercent > 0 ? UpText : _quote.ChangePercent < 0 ? DownText : FlatText;

    public bool IsSelected
    {
        get => _isSelected;
        set { if (_isSelected == value) return; _isSelected = value; Raise(nameof(IsSelected)); }
    }

    public bool IsFocused
    {
        get => _isFocused;
        set { if (_isFocused == value) return; _isFocused = value; Raise(nameof(IsFocused)); }
    }

    public Brush PrimaryBrush => IsSelected || IsFocused ? AccentText : NormalText;

    public WatchRowVm(WatchItem item)
    {
        Item = item;
    }

    public void RefreshSelectionBrush() => Raise(nameof(PrimaryBrush));
}

public sealed class MainViewModel : INotifyPropertyChanged
{
    private static readonly SolidColorBrush UpText = new(Color.FromRgb(0xE0, 0x5C, 0x5C));
    private static readonly SolidColorBrush DownText = new(Color.FromRgb(0x4C, 0xAF, 0x7D));
    private static readonly SolidColorBrush FlatText = new(Color.FromRgb(0x9A, 0xA0, 0xA8));
    private static readonly Brush EmptyBrush = new SolidColorBrush(Color.FromRgb(0x9A, 0xA0, 0xA8));

    private readonly BridgeStore _store;
    private bool _suppressSelection;
    private WatchRowVm? _selectedRow;
    private string _selectedCode = "";
    private string _marketStatus = "连接中…";
    private string _capturedAt = "";
    private string _currentName = "QuoteTerminal";
    private string _currentCode = "—";
    private string _currentPrice = "—";
    private string _currentChange = "—";
    private string _currentTime = "";
    private Brush _currentChangeBrush = FlatText;
    private IReadOnlyList<Bar> _currentBars = Array.Empty<Bar>();
    private IReadOnlyList<NewsItem> _currentNews = Array.Empty<NewsItem>();

    public event PropertyChangedEventHandler? PropertyChanged;

    public ObservableCollection<WatchRowBase> WatchRows { get; } = new();

    public BridgeStore Store => _store;
    public string MarketStatus { get => _marketStatus; private set { Set(ref _marketStatus, value); } }
    public string CapturedAt { get => _capturedAt; private set { Set(ref _capturedAt, value); } }
    public string CurrentName { get => _currentName; private set { Set(ref _currentName, value); } }
    public string CurrentCode { get => _currentCode; private set { Set(ref _currentCode, value); } }
    public string CurrentPrice { get => _currentPrice; private set { Set(ref _currentPrice, value); } }
    public string CurrentChange { get => _currentChange; private set { Set(ref _currentChange, value); } }
    public string CurrentTime { get => _currentTime; private set { Set(ref _currentTime, value); } }
    public Brush CurrentChangeBrush { get => _currentChangeBrush; private set { Set(ref _currentChangeBrush, value); } }
    public IReadOnlyList<Bar> CurrentBars { get => _currentBars; private set { Set(ref _currentBars, value); } }
    public IReadOnlyList<NewsItem> CurrentNews { get => _currentNews; private set { Set(ref _currentNews, value); } }

    public WatchRowVm? SelectedRow
    {
        get => _selectedRow;
        set
        {
            if (ReferenceEquals(_selectedRow, value)) return;
            _selectedRow = value;
            if (!_suppressSelection && value is not null) SelectCode(value.Item.Code);
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(SelectedRow)));
        }
    }

    public string SelectedCode => _selectedCode;

    public MainViewModel(BridgeStore store)
    {
        _store = store;
        store.Updated += (_, _) => ReloadFromSnapshot();
        store.Start();
    }

    public void SelectCode(string code)
    {
        var normalized = code.Trim();
        if (normalized.Length == 0) return;
        _selectedCode = normalized;
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(SelectedCode)));

        foreach (var row in WatchRows.OfType<WatchRowVm>())
        {
            row.IsSelected = string.Equals(row.Item.Code, normalized, StringComparison.OrdinalIgnoreCase);
            row.RefreshSelectionBrush();
        }

        var selected = FindRow(normalized);
        if (selected is not null && !ReferenceEquals(_selectedRow, selected))
        {
            _suppressSelection = true;
            _selectedRow = selected;
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(SelectedRow)));
            _suppressSelection = false;
        }

        RefreshDetail();
    }

    public WatchRowVm? FindRow(string code) => WatchRows
        .OfType<WatchRowVm>()
        .FirstOrDefault(x => string.Equals(x.Item.Code, code, StringComparison.OrdinalIgnoreCase));

    public void SetFocusedCode(string? code)
    {
        foreach (var row in WatchRows.OfType<WatchRowVm>())
        {
            row.IsFocused = code is not null &&
                            string.Equals(row.Item.Code, code, StringComparison.OrdinalIgnoreCase);
            row.RefreshSelectionBrush();
        }
    }

    private void ReloadFromSnapshot()
    {
        var snapshot = _store.Snapshot;
        var previous = _selectedCode;

        foreach (var row in WatchRows.OfType<WatchRowVm>())
        {
            if (snapshot.Quotes.TryGetValue(row.Item.Code, out var quote)) row.Quote = quote;
        }

        var codes = WatchRows.OfType<WatchRowVm>().Select(x => x.Item.Code).ToList();
        var incoming = WatchGroups.FlattenedCodes(snapshot.Watchlist);
        if (!codes.SequenceEqual(incoming, StringComparer.OrdinalIgnoreCase))
        {
            WatchRows.Clear();
            foreach (var group in WatchGroups.Grouped(snapshot.Watchlist))
            {
                WatchRows.Add(new WatchGroupHeaderVm(group.Title, group.Items.Count));
                foreach (var item in group.Items)
                {
                    var row = new WatchRowVm(item);
                    if (snapshot.Quotes.TryGetValue(item.Code, out var quote)) row.Quote = quote;
                    WatchRows.Add(row);
                }
            }
        }

        MarketStatus = snapshot.MarketStatus;
        CapturedAt = string.IsNullOrWhiteSpace(snapshot.CapturedAt)
            ? ""
            : "数据时间 " + snapshot.CapturedAt;

        var chosen = string.IsNullOrWhiteSpace(previous) ? incoming.FirstOrDefault() : previous;
        if (string.IsNullOrWhiteSpace(chosen) || FindRow(chosen) is null) chosen = incoming.FirstOrDefault();
        if (!string.IsNullOrWhiteSpace(chosen)) SelectCode(chosen);
    }

    private void RefreshDetail()
    {
        var snapshot = _store.Snapshot;
        var code = _selectedCode;
        snapshot.Quotes.TryGetValue(code, out var quote);
        var item = snapshot.Watchlist.FirstOrDefault(x =>
            string.Equals(x.Code, code, StringComparison.OrdinalIgnoreCase));

        CurrentName = quote?.Name is { Length: > 0 } qn
            ? qn
            : item?.Name is { Length: > 0 } inn ? inn : code.ToUpperInvariant();
        CurrentCode = code.ToUpperInvariant();
        CurrentPrice = quote is null ? "—" : quote.Price.ToString("F2", CultureInfo.InvariantCulture);
        CurrentChange = quote is null
            ? "—"
            : (quote.ChangePercent >= 0 ? "+" : "") +
              quote.ChangePercent.ToString("F2", CultureInfo.InvariantCulture) + "%" +
              "  " + (quote.Change >= 0 ? "+" : "") +
              quote.Change.ToString("F2", CultureInfo.InvariantCulture);
        CurrentChangeBrush = quote is null
            ? FlatText
            : quote.ChangePercent > 0 ? UpText : quote.ChangePercent < 0 ? DownText : FlatText;
        CurrentTime = quote?.Time ?? "";

        CurrentBars = snapshot.Klines.TryGetValue(code, out var bars)
            ? bars.Skip(Math.Max(0, bars.Count - 180)).ToList()
            : Array.Empty<Bar>();
        CurrentNews = snapshot.News.TryGetValue(code, out var news)
            ? news.Take(12).ToList()
            : Array.Empty<NewsItem>();
    }

    private void Set<T>(ref T field, T value, [System.Runtime.CompilerServices.CallerMemberName] string? name = null)
    {
        if (EqualityComparer<T>.Default.Equals(field, value)) return;
        field = value;
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(name));
    }
}
