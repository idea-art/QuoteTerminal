using System.ComponentModel;
using System.Diagnostics;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using QuoteTerminal.Wpf.Core;

namespace QuoteTerminal.Wpf;

public partial class MainWindow : Window
{
    private readonly BridgeStore _store;
    private readonly MainViewModel _vm;
    private string? _focusedCode;

    public MainWindow()
    {
        InitializeComponent();

        _store = new BridgeStore(App.BridgeDirectory, Dispatcher);
        _vm = new MainViewModel(_store);
        DataContext = _vm;
        _vm.PropertyChanged += (_, e) =>
        {
            if (e.PropertyName == nameof(MainViewModel.SelectedCode))
            {
                _focusedCode = _vm.SelectedCode;
                _vm.SetFocusedCode(_focusedCode);
                ScrollToCode(_focusedCode);
            }
        };

        PreviewKeyDown += Window_PreviewKeyDown;
        Loaded += (_, _) =>
        {
            var first = _vm.WatchRows.OfType<WatchRowVm>().FirstOrDefault();
            if (first is not null && string.IsNullOrWhiteSpace(_vm.SelectedCode))
            {
                _vm.SelectCode(first.Item.Code);
            }
            _focusedCode = _vm.SelectedCode;
            _vm.SetFocusedCode(_focusedCode);
            ScrollToCode(_focusedCode);
        };
    }

    private void Minimize_Click(object sender, RoutedEventArgs e) => WindowState = WindowState.Minimized;

    private void Maximize_Click(object sender, RoutedEventArgs e) =>
        WindowState = WindowState == WindowState.Maximized ? WindowState.Normal : WindowState.Maximized;

    private void Close_Click(object sender, RoutedEventArgs e) => Close();

    private void AddButton_Click(object sender, RoutedEventArgs e)
    {
        MessageBox.Show(this,
            "添加自选股搜索窗口将在完整版接入；当前切片已保留按钮位置、配色和 tooltip。",
            "QuoteTerminal",
            MessageBoxButton.OK,
            MessageBoxImage.Information);
    }

    private void Window_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key is Key.OemPlus or Key.Add)
        {
            AddButton_Click(this, e);
            e.Handled = true;
        }
    }

    private void WatchList_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        var codes = _vm.WatchRows.OfType<WatchRowVm>().Select(x => x.Item.Code).ToList();
        if (codes.Count == 0) return;

        switch (e.Key)
        {
            case Key.Up:
            case Key.Down:
                var delta = e.Key == Key.Up ? -1 : 1;
                var next = WatchlistNav.Move(_focusedCode ?? _vm.SelectedCode, codes, delta);
                if (next is not null)
                {
                    _focusedCode = next;
                    _vm.SetFocusedCode(next);
                    _vm.SelectCode(next);
                    ScrollToCode(next);
                }
                e.Handled = true;
                break;

            case Key.Left:
            case Key.Right:
                var row = _vm.FindRow(_focusedCode ?? _vm.SelectedCode);
                if (row is not null) ShowContextMenu(row);
                e.Handled = true;
                break;
        }
    }

    private void WatchList_MouseDoubleClick(object sender, MouseButtonEventArgs e)
    {
        if (GetRowFromMouse(e) is not { } row) return;
        OpenUrl(LinkBuilders.Primary(row.Item.Code));
    }

    private void WatchList_MouseRightButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (GetRowFromMouse(e) is not { } row) return;
        _focusedCode = row.Item.Code;
        _vm.SetFocusedCode(_focusedCode);
        _vm.SelectCode(_focusedCode);
        ShowContextMenu(row);
        e.Handled = true;
    }

    private void ShowContextMenu(WatchRowVm row)
    {
        var menu = new ContextMenu();
        foreach (var command in WatchlistNav.MenuCommands(row.Item.Code))
        {
            var item = new MenuItem { Header = command.Title };
            if (command.Destructive)
            {
                item.Foreground = new SolidColorBrush(Color.FromRgb(0xE0, 0x5C, 0x5C));
            }
            var captured = command;
            item.Click += (_, _) => ExecuteMenu(captured.Action, row.Item.Code);
            menu.Items.Add(item);
        }

        var container = WatchList.ItemContainerGenerator.ContainerFromItem(row) as FrameworkElement;
        if (container is not null)
        {
            menu.PlacementTarget = container;
            menu.Placement = PlacementMode.Right;
        }
        else
        {
            menu.PlacementTarget = WatchList;
            menu.Placement = PlacementMode.MousePoint;
        }
        menu.IsOpen = true;
    }

    private void ExecuteMenu(WatchMenuAction action, string code)
    {
        switch (action)
        {
            case WatchMenuAction.OpenMsn:
                OpenUrl(LinkBuilders.Primary(code));
                break;
            case WatchMenuAction.OpenXueqiu:
                OpenUrl(LinkBuilders.Xueqiu(code));
                break;
            case WatchMenuAction.OpenStockAnalysis:
                OpenUrl(LinkBuilders.StockAnalysis(code));
                break;
            case WatchMenuAction.OpenTradingView:
                OpenUrl(LinkBuilders.TradingView(code));
                break;
            case WatchMenuAction.CopyCode:
                Clipboard.SetText(code.ToUpperInvariant());
                break;
            case WatchMenuAction.OpenFundamentals:
                MessageBox.Show(this, "基本面窗口将在完整版移植。", "QuoteTerminal");
                break;
            case WatchMenuAction.RemoveWatch:
                MessageBox.Show(this, "移出自选将写入 codes 状态并触发 Python 增量刷新，当前切片仅展示菜单。", "QuoteTerminal");
                break;
        }
    }

    private void StockNews_CollapsedChanged(object sender, bool collapsed)
    {
        NewsRow.Height = new GridLength(collapsed ? 30 : 220);
    }

    private static WatchRowVm? GetRowFromMouse(MouseButtonEventArgs e) =>
        (e.OriginalSource as FrameworkElement)?.DataContext as WatchRowVm;

    private void ScrollToCode(string? code)
    {
        if (string.IsNullOrWhiteSpace(code)) return;
        var row = _vm.FindRow(code);
        if (row is not null) WatchList.ScrollIntoView(row);
    }

    private void OpenUrl(string? url)
    {
        if (string.IsNullOrWhiteSpace(url)) return;
        try
        {
            Process.Start(new ProcessStartInfo(url) { UseShellExecute = true });
        }
        catch (Exception ex)
        {
            MessageBox.Show(this, ex.Message, "无法打开网页", MessageBoxButton.OK, MessageBoxImage.Warning);
        }
    }

    protected override void OnClosing(CancelEventArgs e)
    {
        _store.Dispose();
        base.OnClosing(e);
    }
}
