using System.Diagnostics;
using System.IO;
using System.Windows;
using QuoteTerminal.Wpf.Core;

namespace QuoteTerminal.Wpf;

public partial class App : Application
{
    public static string DataRoot { get; } =
        Environment.GetEnvironmentVariable("QT_DATA_DIR")
        ?? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "QuoteTerminal");

    public static string BridgeDirectory => Path.Combine(DataRoot, "bridge");
    public static string LogDirectory => Path.Combine(DataRoot, "logs");

    public static RefreshProcessHost? Refresher { get; private set; }

    protected override void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);

        DispatcherUnhandledException += (_, args) =>
        {
            File.AppendAllText(
                Path.Combine(LogDirectory, "ui_error.log"),
                $"{DateTimeOffset.Now:O} {args.Exception}\n");
            args.Handled = true;
        };

        Directory.CreateDirectory(BridgeDirectory);
        Directory.CreateDirectory(LogDirectory);
        SeedBridgeFiles();

        var errors = CoreSelfTest.Run();
        if (errors.Count > 0)
        {
            File.AppendAllText(
                Path.Combine(LogDirectory, "selftest.log"),
                $"{DateTimeOffset.Now:O} {string.Join(" | ", errors)}\n");
        }

        if (Environment.GetEnvironmentVariable("QT_NO_REFRESH") != "1")
        {
            Refresher = new RefreshProcessHost(BridgeDirectory, LogDirectory);
            Refresher.Start();
        }
    }

    protected override void OnExit(ExitEventArgs e)
    {
        Refresher?.Stop();
        base.OnExit(e);
    }

    private static void SeedBridgeFiles()
    {
        var source = Path.Combine(AppContext.BaseDirectory, "bridge");
        if (!Directory.Exists(source)) return;

        foreach (var file in Directory.GetFiles(source))
        {
            var target = Path.Combine(BridgeDirectory, Path.GetFileName(file));
            if (!File.Exists(target))
            {
                File.Copy(file, target, overwrite: false);
            }
        }
    }
}
