using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Data;
using Microsoft.UI.Xaml.Media.Imaging;

namespace MeowFilm.Capabilities;

public enum SettingsLayoutMode { None, Pair }

public static class SettingsLayout
{
    public static readonly DependencyProperty ModeProperty = DependencyProperty.RegisterAttached(
        "Mode", typeof(SettingsLayoutMode), typeof(SettingsLayout), new PropertyMetadata(SettingsLayoutMode.None, ModeChanged));
    public static SettingsLayoutMode GetMode(DependencyObject element) => (SettingsLayoutMode)element.GetValue(ModeProperty);
    public static void SetMode(DependencyObject element, SettingsLayoutMode value) => element.SetValue(ModeProperty, value);
    private static void ModeChanged(DependencyObject owner, DependencyPropertyChangedEventArgs e)
    {
        if (owner is not FrameworkElement element) return;
        element.Loaded -= Loaded; element.Unloaded -= Unloaded; element.SizeChanged -= SizeChanged;
        if ((SettingsLayoutMode)e.NewValue == SettingsLayoutMode.None) return;
        element.Loaded += Loaded; element.Unloaded += Unloaded; element.SizeChanged += SizeChanged;
        Update(element);
    }
    private static void Loaded(object sender, RoutedEventArgs e)
    { var element = (FrameworkElement)sender; element.SizeChanged -= SizeChanged; element.SizeChanged += SizeChanged; Update(element); }
    private static void Unloaded(object sender, RoutedEventArgs e)
    {
        if (sender is not FrameworkElement element || element.IsLoaded) return;
        element.SizeChanged -= SizeChanged;
    }
    private static void SizeChanged(object sender, SizeChangedEventArgs e) => Update((FrameworkElement)sender);
    public static readonly DependencyProperty TableBreakpointProperty = DependencyProperty.RegisterAttached(
        "TableBreakpoint", typeof(double), typeof(SettingsLayout), new PropertyMetadata(0d, TableChanged));
    public static double GetTableBreakpoint(DependencyObject element) => (double)element.GetValue(TableBreakpointProperty);
    public static void SetTableBreakpoint(DependencyObject element, double value) => element.SetValue(TableBreakpointProperty, value);

    public static readonly DependencyProperty WideColumnsProperty = DependencyProperty.RegisterAttached(
        "WideColumns", typeof(string), typeof(SettingsLayout), new PropertyMetadata("", TableChanged));
    public static string GetWideColumns(DependencyObject element) => (string)element.GetValue(WideColumnsProperty);
    public static void SetWideColumns(DependencyObject element, string value) => element.SetValue(WideColumnsProperty, value);

    public static readonly DependencyProperty NarrowColumnsProperty = DependencyProperty.RegisterAttached(
        "NarrowColumns", typeof(string), typeof(SettingsLayout), new PropertyMetadata("", TableChanged));
    public static string GetNarrowColumns(DependencyObject element) => (string)element.GetValue(NarrowColumnsProperty);
    public static void SetNarrowColumns(DependencyObject element, string value) => element.SetValue(NarrowColumnsProperty, value);

    private static void TableChanged(DependencyObject owner, DependencyPropertyChangedEventArgs e)
    {
        if (owner is not Grid grid) return;
        grid.Loaded -= TableLoaded; grid.Unloaded -= TableUnloaded; grid.SizeChanged -= TableSizeChanged;
        if (GetTableBreakpoint(grid) <= 0) return;
        grid.Loaded += TableLoaded; grid.Unloaded += TableUnloaded; grid.SizeChanged += TableSizeChanged;
        UpdateTable(grid);
    }
    private static void TableLoaded(object sender, RoutedEventArgs e)
    { var grid = (Grid)sender; grid.SizeChanged -= TableSizeChanged; grid.SizeChanged += TableSizeChanged; UpdateTable(grid); }
    private static void TableUnloaded(object sender, RoutedEventArgs e)
    {
        if (sender is not Grid grid || grid.IsLoaded) return;
        grid.SizeChanged -= TableSizeChanged;
    }
    private static void TableSizeChanged(object sender, SizeChangedEventArgs e) => UpdateTable((Grid)sender);
    private static void UpdateTable(Grid grid)
    {
        double breakpoint = GetTableBreakpoint(grid);
        if (breakpoint <= 0 || grid.ColumnDefinitions.Count == 0) return;
        string spec = grid.ActualWidth < breakpoint ? GetNarrowColumns(grid) : GetWideColumns(grid);
        if (string.IsNullOrWhiteSpace(spec)) return;
        string[] parts = spec.Split(',', StringSplitOptions.TrimEntries);
        int count = Math.Min(parts.Length, grid.ColumnDefinitions.Count);
        for (int i = 0; i < count; i++)
        {
            if (!TryParseGridLength(parts[i], out var length)) continue;
            if (!grid.ColumnDefinitions[i].Width.Equals(length))
                grid.ColumnDefinitions[i].Width = length;
        }
    }
    private static bool TryParseGridLength(string token, out GridLength length)
    {
        if (string.Equals(token, "Auto", StringComparison.OrdinalIgnoreCase))
        { length = GridLength.Auto; return true; }
        if (token.EndsWith('*'))
        {
            string factorText = token[..^1];
            double factor = factorText.Length == 0 ? 1d : double.TryParse(factorText, System.Globalization.CultureInfo.InvariantCulture, out double parsed) ? parsed : 0d;
            if (factor > 0) { length = new GridLength(factor, GridUnitType.Star); return true; }
        }
        else if (double.TryParse(token, System.Globalization.CultureInfo.InvariantCulture, out double pixels) && pixels >= 0)
        { length = new GridLength(pixels, GridUnitType.Pixel); return true; }
        length = default;
        return false;
    }

    private static void Update(FrameworkElement element)
    {
        if (GetMode(element) != SettingsLayoutMode.Pair || element is not Grid { ColumnDefinitions.Count: 3 } grid || grid.Children.Count < 2) return;
        bool stacked = element.ActualWidth < 544;
        var right = (FrameworkElement)grid.Children[1];
        int targetColumn = stacked ? 0 : 2;
        int targetRow = stacked ? 1 : 0;
        double targetGap = stacked ? 0 : 24;
        if (Grid.GetColumn(right) == targetColumn && Grid.GetRow(right) == targetRow &&
            grid.ColumnDefinitions[1].Width.Value == targetGap &&
            grid.ColumnDefinitions[2].Width.IsStar == !stacked)
            return;
        grid.ColumnDefinitions[1].Width = new(targetGap);
        grid.ColumnDefinitions[2].Width = new(stacked ? 0 : 1, stacked ? GridUnitType.Pixel : GridUnitType.Star);
        Grid.SetColumn(right, targetColumn); Grid.SetRow(right, targetRow);
        right.Margin = new(0, stacked ? 18 : 0, 0, 0);
    }
}

public sealed class SettingsValueConverter : IValueConverter
{
    public string Kind { get; set; } = "";
    public object? Convert(object value, Type targetType, object parameter, string language) => Kind switch
    {
        "Not" => value is not true,
        "PrefixName" => $"{parameter}{value}",
        "SuffixName" => $"{value}{parameter}",
        "ImageUri" => value is string { Length: > 0 } uri ? new BitmapImage(new Uri(uri)) : null,
        _ => throw new InvalidOperationException("SETTINGS_CONVERTER_KIND")
    };
    public object ConvertBack(object value, Type targetType, object parameter, string language) => throw new NotSupportedException();
}
