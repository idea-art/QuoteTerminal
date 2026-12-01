using System.Text;
using System.Text.Json;
using System.Windows.Threading;

namespace QuoteTerminal.Wpf.Core;

public sealed class BridgeStore : IDisposable
{
    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNameCaseInsensitive = true
    };

    private readonly string _bridgePath;
    private readonly string _livePath;
    private readonly Dispatcher _dispatcher;
    private FileSystemWatcher? _watcher;
    private int _generation;

    public BridgeSnapshot Snapshot { get; private set; } = new();
    public event EventHandler? Updated;

    public BridgeStore(string bridgeDirectory, Dispatcher dispatcher)
    {
        _bridgePath = Path.Combine(bridgeDirectory, "bridge.json");
        _livePath = Path.Combine(bridgeDirectory, "live.json");
        _dispatcher = dispatcher;
    }

    public void Start()
    {
        Load();

        var dir = Path.GetDirectoryName(_bridgePath)!;
        _watcher = new FileSystemWatcher(dir)
        {
            Filter = "*.*",
            NotifyFilter = NotifyFilters.LastWrite | NotifyFilters.FileName | NotifyFilters.Size,
            EnableRaisingEvents = true
        };
        _watcher.Changed += OnFileChanged;
        _watcher.Created += OnFileChanged;
        _watcher.Renamed += OnFileChanged;
    }

    public void Load()
    {
        try
        {
            var full = Deserialize<BridgeSnapshot>(_bridgePath);
            if (full is null) return;

            var live = Deserialize<BridgeSnapshot>(_livePath);
            if (live is not null)
            {
                if (live.Quotes.Count > 0) full.Quotes = live.Quotes;
                if (live.News.Count > 0) full.News = live.News;
                if (live.Minutes.Count > 0) full.Minutes = live.Minutes;
                if (!string.IsNullOrWhiteSpace(live.MarketStatus)) full.MarketStatus = live.MarketStatus;
                if (!string.IsNullOrWhiteSpace(live.CapturedAt)) full.CapturedAt = live.CapturedAt;
            }

            Snapshot = full;
            _dispatcher.BeginInvoke(new Action(() => Updated?.Invoke(this, EventArgs.Empty)));
        }
        catch (Exception ex)
        {
            File.AppendAllText(
                Path.Combine(App.LogDirectory, "bridge_store.log"),
                $"{DateTimeOffset.Now:O} {ex}\n");
        }
    }

    private void OnFileChanged(object sender, FileSystemEventArgs e)
    {
        var name = Path.GetFileName(e.FullPath);
        if (!string.Equals(name, "bridge.json", StringComparison.OrdinalIgnoreCase) &&
            !string.Equals(name, "live.json", StringComparison.OrdinalIgnoreCase))
        {
            return;
        }

        var gen = Interlocked.Increment(ref _generation);
        _ = Task.Run(async () =>
        {
            await Task.Delay(180);
            if (gen != _generation) return;
            Load();
        });
    }

    private static T? Deserialize<T>(string path) where T : class
    {
        if (!File.Exists(path)) return null;
        return JsonSerializer.Deserialize<T>(ReadAllTextShared(path), JsonOptions);
    }

    private static string ReadAllTextShared(string path)
    {
        using var stream = new FileStream(
            path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
        using var reader = new StreamReader(stream, Encoding.UTF8);
        return reader.ReadToEnd();
    }

    public void Dispose()
    {
        if (_watcher is null) return;
        _watcher.Changed -= OnFileChanged;
        _watcher.Created -= OnFileChanged;
        _watcher.Renamed -= OnFileChanged;
        _watcher.Dispose();
        _watcher = null;
    }
}
