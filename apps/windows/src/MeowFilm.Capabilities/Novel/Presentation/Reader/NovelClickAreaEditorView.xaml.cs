using MeowFilm.Desktop;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.UI;

namespace MeowFilm.Capabilities;

public sealed partial class NovelClickAreaEditorView : UserControl
{
    private static readonly (string Key, string Label)[] ActionOptions =
    [
        ("previous", "上一页"),
        ("menu", "显示菜单"),
        ("next", "下一页"),
        ("none", "无操作")
    ];

    private static readonly Color ZoneCardColor = Color.FromArgb(0xC2, 0x30, 0x30, 0x30);
    private static readonly Color PickerSelectedColor = Color.FromArgb(0x38, 0xFF, 0xFF, 0xFF);
    private static readonly Color WhiteColor = Color.FromArgb(0xFF, 0xFF, 0xFF, 0xFF);
    private static readonly Color TransparentColor = Color.FromArgb(0x00, 0x00, 0x00, 0x00);

    private readonly NovelCapability module;
    private bool subscribed;

    internal NovelClickAreaEditorView(NovelCapability module)
    {
        this.module = module;
        InitializeComponent();
        Loaded += Editor_Loaded;
        Unloaded += Editor_Unloaded;
        Present();
    }

    private void Editor_Loaded(object sender, RoutedEventArgs e)
    {
        if (subscribed) return;
        subscribed = true;
        module.Library.Changed += Library_Changed;
        Present();
    }

    private void Editor_Unloaded(object sender, RoutedEventArgs e)
    {
        if (!subscribed) return;
        subscribed = false;
        module.Library.Changed -= Library_Changed;
    }

    private void Library_Changed(object? sender, EventArgs e)
    {
        if (e is NovelLibraryChangeEventArgs { Appearance: false }) return;
        if (DispatcherQueue.HasThreadAccess) Present();
        else _ = DispatcherQueue.TryEnqueue(Present);
    }

    private static string LabelFor(string action)
    {
        foreach (var (key, label) in ActionOptions)
        {
            if (key == action) return label;
        }
        return "无操作";
    }

    private void Present()
    {
        var appearance = module.Library.ReadingAppearance;
        bool isNineGrid = appearance.ClickAreaMode == "nine-grid";
        var zones = appearance.ClickZones ?? NovelClickZones.Default;
        string[] items = isNineGrid ? zones.NineGridArray() : zones.ThreeZoneArray();

        Zones.Children.Clear();
        Zones.RowDefinitions.Clear();
        Zones.ColumnDefinitions.Clear();
        Zones.RowSpacing = 6;
        Zones.ColumnSpacing = isNineGrid ? 6 : 0;

        int rows = 3;
        int cols = isNineGrid ? 3 : 1;
        for (int r = 0; r < rows; r++)
            Zones.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        for (int c = 0; c < cols; c++)
            Zones.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        var cardBrush = new SolidColorBrush(ZoneCardColor);
        var whiteBrush = new SolidColorBrush(WhiteColor);

        for (int i = 0; i < items.Length; i++)
        {
            int index = i;
            string currentAction = items[i];
            var btn = new Button
            {
                Style = DesktopVisual.TryAppStyle("MeowFilm.QuietButton"),
                MinHeight = 0,
                Content = LabelFor(currentAction),
                HorizontalAlignment = HorizontalAlignment.Stretch,
                VerticalAlignment = VerticalAlignment.Stretch,
                HorizontalContentAlignment = HorizontalAlignment.Center,
                VerticalContentAlignment = VerticalAlignment.Center,
                CornerRadius = new CornerRadius(6),
                BorderThickness = new Thickness(0),
                Background = cardBrush,
                Foreground = whiteBrush,
                FontSize = 16,
                FontWeight = FontWeights.Normal
            };
            DesktopCursor.SetShape(btn, DesktopCursorShape.Hand);
            btn.Click += (_, _) => ShowActionPicker(isNineGrid, index, currentAction);
            Grid.SetRow(btn, i / cols);
            Grid.SetColumn(btn, i % cols);
            Zones.Children.Add(btn);
        }
    }

    private void ShowActionPicker(bool isNineGrid, int index, string currentAction)
    {
        PickerItems.Children.Clear();
        var whiteBrush = new SolidColorBrush(WhiteColor);
        var selectedBrush = new SolidColorBrush(PickerSelectedColor);
        var clearBrush = new SolidColorBrush(TransparentColor);

        foreach (var (key, label) in ActionOptions)
        {
            bool selected = key == currentAction;
            var grid = new Grid();
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            grid.Children.Add(new TextBlock
            {
                Text = label,
                FontSize = 14,
                FontWeight = FontWeights.Normal,
                Foreground = whiteBrush,
                VerticalAlignment = VerticalAlignment.Center
            });
            if (selected)
            {
                var check = new TextBlock
                {
                    Text = "✓",
                    FontSize = 14,
                    FontWeight = FontWeights.Normal,
                    Foreground = whiteBrush,
                    VerticalAlignment = VerticalAlignment.Center
                };
                Grid.SetColumn(check, 1);
                grid.Children.Add(check);
            }
            var optionBtn = new Button
            {
                Style = DesktopVisual.TryAppStyle("MeowFilm.QuietButton"),
                HorizontalAlignment = HorizontalAlignment.Stretch,
                HorizontalContentAlignment = HorizontalAlignment.Stretch,
                Height = 40,
                MinHeight = 40,
                Padding = new Thickness(12, 0, 12, 0),
                CornerRadius = new CornerRadius(10),
                BorderThickness = new Thickness(0),
                Background = selected ? selectedBrush : clearBrush,
                FontWeight = FontWeights.Normal,
                Content = grid
            };
            DesktopCursor.SetShape(optionBtn, DesktopCursorShape.Hand);
            optionBtn.Click += (_, _) =>
            {
                PickerOverlay.Visibility = Visibility.Collapsed;
                SaveZoneAction(isNineGrid, index, key);
            };
            PickerItems.Children.Add(optionBtn);
        }
        PickerOverlay.Visibility = Visibility.Visible;
    }

    private void SaveZoneAction(bool isNineGrid, int index, string action)
    {
        module.RunUi(ct => module.Library.UpdateAppearanceAsync(current =>
        {
            var zones = current.ClickZones ?? NovelClickZones.Default;
            string[] three = zones.ThreeZoneArray();
            string[] nine = zones.NineGridArray();
            if (isNineGrid)
            {
                if (index >= 0 && index < nine.Length) nine[index] = action;
            }
            else
            {
                if (index >= 0 && index < three.Length) three[index] = action;
            }
            return current with { ClickZones = NovelClickZones.FromArrays(three, nine) };
        }, ct));
    }

    private void PickerOverlay_Tapped(object sender, TappedRoutedEventArgs e) =>
        PickerOverlay.Visibility = Visibility.Collapsed;

    private void PickerCard_Tapped(object sender, TappedRoutedEventArgs e) =>
        e.Handled = true;

    private void Close_Click(object sender, RoutedEventArgs e) =>
        DesktopModalHost.CloseFor(this, this);
}
