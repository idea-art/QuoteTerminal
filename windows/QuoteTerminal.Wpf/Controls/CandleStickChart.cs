using System.Globalization;
using System.Windows;
using System.Windows.Media;
using QuoteTerminal.Wpf.Core;

namespace QuoteTerminal.Wpf.Controls;

public sealed class CandleStickChart : FrameworkElement
{
    public static readonly DependencyProperty BarsProperty = DependencyProperty.Register(
        nameof(Bars),
        typeof(IReadOnlyList<Bar>),
        typeof(CandleStickChart),
        new PropertyMetadata(Array.Empty<Bar>(), OnBarsChanged));

    private static readonly Brush GridBrush = new SolidColorBrush(Color.FromRgb(0x35, 0x3A, 0x45));
    private static readonly Brush UpBrush = new SolidColorBrush(Color.FromRgb(0xE0, 0x5C, 0x5C));
    private static readonly Brush DownBrush = new SolidColorBrush(Color.FromRgb(0x4C, 0xAF, 0x7D));
    private static readonly Brush TextBrush = new SolidColorBrush(Color.FromRgb(0x9A, 0xA0, 0xA8));
    private static readonly Pen GridPen = new(GridBrush, 0.5);

    static CandleStickChart()
    {
        GridPen.Freeze();
    }

    public IReadOnlyList<Bar> Bars
    {
        get => (IReadOnlyList<Bar>)GetValue(BarsProperty);
        set => SetValue(BarsProperty, value ?? Array.Empty<Bar>());
    }

    private static void OnBarsChanged(DependencyObject d, DependencyPropertyChangedEventArgs e) =>
        ((CandleStickChart)d).InvalidateVisual();

    protected override void OnRender(DrawingContext dc)
    {
        base.OnRender(dc);

        var width = ActualWidth;
        var height = ActualHeight;
        if (width <= 8 || height <= 8) return;

        dc.DrawRectangle(new SolidColorBrush(Color.FromRgb(0x1D, 0x1F, 0x24)), null,
            new Rect(0, 0, width, height));

        for (var i = 1; i < 5; i++)
        {
            var y = height * i / 5.0;
            dc.DrawLine(GridPen, new Point(0, y), new Point(width, y));
        }
        for (var i = 1; i < 6; i++)
        {
            var x = width * i / 6.0;
            dc.DrawLine(GridPen, new Point(x, 0), new Point(x, height));
        }

        var bars = Bars;
        if (bars is null || bars.Count == 0)
        {
            var text = new FormattedText(
                "暂无 K 线数据",
                CultureInfo.CurrentCulture,
                FlowDirection.LeftToRight,
                new Typeface("Microsoft YaHei UI"),
                12,
                TextBrush,
                1.0);
            dc.DrawText(text, new Point((width - text.Width) / 2, (height - text.Height) / 2));
            return;
        }

        var high = bars.Max(b => b.High);
        var low = bars.Min(b => b.Low);
        var span = Math.Max(high - low, 0.01);
        high += span * 0.05;
        low -= span * 0.05;
        span = high - low;

        var padX = 8.0;
        var padY = 10.0;
        var plotWidth = Math.Max(1, width - padX * 2);
        var plotHeight = Math.Max(1, height - padY * 2);
        var step = plotWidth / bars.Count;
        var bodyWidth = Math.Max(1.5, Math.Min(10, step * 0.62));

        double Y(double value) => padY + (high - value) / span * plotHeight;

        for (var i = 0; i < bars.Count; i++)
        {
            var bar = bars[i];
            var x = padX + step * (i + 0.5);
            var up = bar.Close >= bar.Open;
            var brush = up ? UpBrush : DownBrush;
            var pen = new Pen(brush, 1);
            pen.Freeze();

            dc.DrawLine(pen, new Point(x, Y(bar.High)), new Point(x, Y(bar.Low)));

            var top = Y(Math.Max(bar.Open, bar.Close));
            var bottom = Y(Math.Min(bar.Open, bar.Close));
            var rect = new Rect(x - bodyWidth / 2, top, bodyWidth, Math.Max(1, bottom - top));
            dc.DrawRectangle(brush, null, rect);
        }
    }
}
