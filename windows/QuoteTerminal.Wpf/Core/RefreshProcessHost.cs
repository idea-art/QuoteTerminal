using System.Diagnostics;

namespace QuoteTerminal.Wpf.Core;

public sealed class RefreshProcessHost
{
    private readonly string _bridgeDirectory;
    private readonly string _logDirectory;
    private readonly object _gate = new();
    private Process? _process;
    private bool _stopping;
    private int _failures;

    public RefreshProcessHost(string bridgeDirectory, string logDirectory)
    {
        _bridgeDirectory = bridgeDirectory;
        _logDirectory = logDirectory;
    }

    public void Start()
    {
        lock (_gate)
        {
            _stopping = false;
        }
        Spawn();
    }

    public void Stop()
    {
        Process? process;
        lock (_gate)
        {
            _stopping = true;
            process = _process;
            _process = null;
        }

        if (process is null || process.HasExited) return;
        try
        {
            process.Kill(entireProcessTree: true);
            process.WaitForExit(3000);
        }
        catch
        {
            // 退出路径不抛错，避免掩盖主窗口关闭异常。
        }
    }

    private void Spawn()
    {
        lock (_gate)
        {
            if (_stopping || _process is not null && !_process.HasExited) return;
        }

        var candidates = new[]
        {
            Environment.GetEnvironmentVariable("QT_PYTHON"),
            "python",
            "py"
        }.Where(x => !string.IsNullOrWhiteSpace(x)).Select(x => x!).Distinct().ToArray();

        foreach (var candidate in candidates)
        {
            try
            {
                var extraArgs = candidate.Equals("py", StringComparison.OrdinalIgnoreCase) ? "-3 " : "";
                var psi = new ProcessStartInfo
                {
                    FileName = candidate,
                    Arguments = $"{extraArgs}fetch_live.py --mode full --loop 15",
                    WorkingDirectory = _bridgeDirectory,
                    UseShellExecute = false,
                    CreateNoWindow = true,
                    RedirectStandardOutput = true,
                    RedirectStandardError = true
                };

                var process = new Process { StartInfo = psi, EnableRaisingEvents = true };
                process.OutputDataReceived += (_, e) => WriteLog("refresher.log", e.Data);
                process.ErrorDataReceived += (_, e) => WriteLog("refresher.log", e.Data);
                process.Exited += (_, _) => OnExited(process);

                if (!process.Start()) continue;

                lock (_gate)
                {
                    _process = process;
                    _failures = 0;
                }

                process.BeginOutputReadLine();
                process.BeginErrorReadLine();
                WriteLog("refresher.log", $"started {candidate} {psi.Arguments}");
                return;
            }
            catch (Exception ex)
            {
                WriteLog("refresher.log", $"start failed ({candidate}): {ex.Message}");
            }
        }

        ScheduleRetry();
    }

    private void OnExited(Process process)
    {
        lock (_gate)
        {
            if (ReferenceEquals(_process, process)) _process = null;
        }

        int code;
        try { code = process.ExitCode; }
        catch { code = -1; }

        WriteLog("refresher.log", $"exited code={code}");
        if (!_stopping) ScheduleRetry();
    }

    private void ScheduleRetry()
    {
        _failures = Math.Min(_failures + 1, 5);
        var delay = Math.Min(30, 2 * (1 << Math.Max(0, _failures - 1)));
        _ = Task.Run(async () =>
        {
            await Task.Delay(TimeSpan.FromSeconds(delay));
            if (!_stopping) Spawn();
        });
    }

    private void WriteLog(string name, string? line)
    {
        if (string.IsNullOrWhiteSpace(line)) return;
        try
        {
            Directory.CreateDirectory(_logDirectory);
            File.AppendAllText(
                Path.Combine(_logDirectory, name),
                $"{DateTimeOffset.Now:O} {line}\n");
        }
        catch
        {
            // 日志失败不应影响刷新主链路。
        }
    }
}
