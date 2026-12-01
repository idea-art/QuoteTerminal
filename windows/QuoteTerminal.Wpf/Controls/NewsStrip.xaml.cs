using System.Diagnostics;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using QuoteTerminal.Wpf.Core;

namespace QuoteTerminal.Wpf.Controls;

public partial class NewsStrip : UserControl
{
    public static readonly DependencyProperty HeadingProperty = DependencyProperty.Register(
        nameof(Heading), typeof(string), typeof(NewsStrip), new PropertyMetadata("个股相关新闻"));

    public static readonly DependencyProperty ItemsProperty = DependencyProperty.Register(
        nameof(Items), typeof(IReadOnlyList<NewsItem>), typeof(NewsStrip),
        new PropertyMetadata(Array.Empty<NewsItem>(), OnItemsChanged));

    public static readonly DependencyProperty ColumnsProperty = DependencyProperty.Register(
        nameof(Columns), typeof(int), typeof(NewsStrip), new PropertyMetadata(2));

    public static readonly DependencyProperty IsCollapsedProperty = DependencyProperty.Register(
        nameof(IsCollapsed), typeof(bool), typeof(NewsStrip),
        new PropertyMetadata(false, OnCollapsedChanged));

    public static readonly DependencyProperty ToggleGlyphProperty = DependencyProperty.Register(
        nameof(ToggleGlyph), typeof(string), typeof(NewsStrip), new PropertyMetadata("⌄"));

    public static readonly DependencyProperty FocusedIndexProperty = DependencyProperty.Register(
        nameof(FocusedIndex), typeof(int), typeof(NewsStrip),
        new PropertyMetadata(-1, OnFocusChanged));

    public event EventHandler<bool>? CollapsedChanged;

    private static readonly Brush FocusBrush = new SolidColorBrush(Color.FromRgb(0x5D, 0x59, 0x60));
    private static readonly Brush IdleBrush = new SolidColorBrush(Colors.Transparent);

    public string Heading
    {
        get => (string)GetValue(HeadingProperty);
        set => SetValue(HeadingProperty, value);
    }

    public IReadOnlyList<NewsItem> Items
    {
        get => (IReadOnlyList<NewsItem>)GetValue(ItemsProperty);
        set => SetValue(ItemsProperty, value ?? Array.Empty<NewsItem>());
    }

    public int Columns
    {
        get => (int)GetValue(ColumnsProperty);
        set => SetValue(ColumnsProperty, Math.Max(1, value));
    }

    public bool IsCollapsed
    {
        get => (bool)GetValue(IsCollapsedProperty);
        set => SetValue(IsCollapsedProperty, value);
    }

    public string ToggleGlyph
    {
        get => (string)GetValue(ToggleGlyphProperty);
        private set => SetValue(ToggleGlyphProperty, value);
    }

    public int FocusedIndex
    {
        get => (int)GetValue(FocusedIndexProperty);
        set => SetValue(FocusedIndexProperty, value);
    }

    public NewsStrip()
    {
        InitializeComponent();
        RefreshFocus();
    }

    public void Move(string direction)
    {
        if (IsCollapsed || Items.Count == 0) return;
        FocusedIndex = WatchlistNav.GridMove(FocusedIndex, direction, Items.Count, Columns);
        EnsureFocusedVisible();
    }

    public void ClearFocus()
    {
        FocusedIndex = -1;
    }

    public void OpenFocused()
    {
        if (FocusedIndex < 0 || FocusedIndex >= Items.Count) return;
        OpenUrl(Items[FocusedIndex].Url);
    }

    private static void OnItemsChanged(DependencyObject d, DependencyPropertyChangedEventArgs e)
    {
        var control = (NewsStrip)d;
        control.FocusedIndex = -1;
        control.RefreshFocus();
    }

    private static void OnCollapsedChanged(DependencyObject d, DependencyPropertyChangedEventArgs e)
    {
        var control = (NewsStrip)d;
        var collapsed = (bool)e.NewValue;
        control.Hint.Visibility = collapsed ? Visibility.Collapsed : Visibility.Visible;
        control.Scroller.Visibility = collapsed ? Visibility.Collapsed : Visibility.Visible;
        control.ToggleGlyph = collapsed ? "⌃" : "⌄";
        control.CollapsedChanged?.Invoke(control, collapsed);
    }

    private static void OnFocusChanged(DependencyObject d, DependencyPropertyChangedEventArgs e)
    {
        ((NewsStrip)d).RefreshFocus();
    }

    private void ToggleButton_Click(object sender, RoutedEventArgs e)
    {
        IsCollapsed = !IsCollapsed;
    }

    private void UserControl_KeyDown(object sender, KeyEventArgs e)
    {
        var handled = true;
        switch (e.Key)
        {
            case Key.Up: Move("up"); break;
            case Key.Down: Move("down"); break;
            case Key.Left: Move("left"); break;
            case Key.Right: Move("right"); break;
            case Key.Enter: OpenFocused(); break;
            default: handled = false; break;
        }
        if (handled) e.Handled = true;
    }

    private void UserControl_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        Focus();
    }

    private void NewsCard_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button button || button.DataContext is not NewsItem item) return;
        var index = -1;
        for (var i = 0; i < Items.Count; i++)
        {
            if (!ReferenceEquals(Items[i], item)) continue;
            index = i;
            break;
        }
        if (index >= 0) FocusedIndex = index;
        OpenUrl(item.Url);
    }

    private void RefreshFocus()
    {
        for (var i = 0; i < Items.Count; i++)
        {
            if (NewsItems.ItemContainerGenerator.ContainerFromIndex(i) is not DependencyObject container) continue;
            var button = FindChild<Button>(container);
            if (button is null) continue;
            button.Background = i == FocusedIndex ? FocusBrush : IdleBrush;
        }
    }

    private void EnsureFocusedVisible()
    {
        if (FocusedIndex < 0) return;
        var container = NewsItems.ItemContainerGenerator.ContainerFromIndex(FocusedIndex) as FrameworkElement;
        container?.BringIntoView();
    }

    private static T? FindChild<T>(DependencyObject parent) where T : DependencyObject
    {
        if (parent is T match) return match;
        var count = VisualTreeHelper.GetChildrenCount(parent);
        for (var i = 0; i < count; i++)
        {
            var child = VisualTreeHelper.GetChild(parent, i);
            var found = FindChild<T>(child);
            if (found is not null) return found;
        }
        return null;
    }

    private static void OpenUrl(string url)
    {
        if (string.IsNullOrWhiteSpace(url)) return;
        try
        {
            Process.Start(new ProcessStartInfo(url) { UseShellExecute = true });
        }
        catch
        {
            // 浏览器不可用时静默失败，与 macOS 版的 webError 提示等价由下一阶段补齐。
        }
    }
}
