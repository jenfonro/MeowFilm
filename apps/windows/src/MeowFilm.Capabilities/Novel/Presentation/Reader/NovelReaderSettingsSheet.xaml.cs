using System.IO;
using MeowFilm.Desktop;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace MeowFilm.Capabilities;

public sealed partial class NovelReaderSettingsSheet : UserControl
{
    private readonly NovelCapability module;
    private readonly CancellationToken token;
    private string panel = "main";
    private NovelAppearance Value => module.Library.Appearance;
    internal NovelReaderSettingsSheet(NovelCapability module, CancellationToken token)
    {
        this.module = module; this.token = token; InitializeComponent(); PresentPanel();
    }
    private void Save(Func<NovelAppearance, NovelAppearance> update) => module.RunUi(ct => module.Library.UpdateAppearanceAsync(update, ct));
    internal string ActiveSubPanelName => panel == "main" ? "settings" : $"settings:{panel}";

    internal void SelectSubPanel(string subPanel)
    {
        if (subPanel is not ("main" or "font" or "spacing" or "tips" or "click")) throw new ArgumentException("Unknown reader settings panel.", nameof(subPanel));
        panel = subPanel; PresentPanel();
    }

    private void PresentPanel()
    {
        Fields.Children.Clear(); BackButton.Visibility = panel == "main" ? Visibility.Collapsed : Visibility.Visible;
        TitleText.Text = panel switch { "font" => "字体", "spacing" => "间距与版心", "tips" => "页眉页脚", "click" => "点击区域", _ => "阅读设置" };
        switch (panel)
        {
            case "font":
                Choice("字体", NovelTextStyle.FontFamilies(), Value.FontFamily, v => Save(current => current with { FontFamily = v }));
                Action("重置默认字体", () => { Save(current => current with { FontFamily = new NovelAppearance().FontFamily }); });
                break;
            case "spacing":
                Number("页宽", Value.ContentWidth, 280, 1600, 10, v => Save(current => current with { ContentWidth = v }));
                Number("页边距", Value.Margin, 0, 120, 1, v => Save(current => current with { Margin = v }));
                Number("行距", Value.LineHeight, 1, 3, .1, v => Save(current => current with { LineHeight = v }));
                Number("段距", Value.ParagraphSpacing, 0, 80, 1, v => Save(current => current with { ParagraphSpacing = v }));
                Number("字距", Value.LetterSpacing, 0, 10, .1, v => Save(current => current with { LetterSpacing = v }));
                Number("首行缩进", Value.ParagraphIndent, 0, 6, 1, v => Save(current => current with { ParagraphIndent = v }));
                Number("标题字号", Value.TitleSize, 12, 60, 1, v => Save(current => current with { TitleSize = v }));
                Number("标题上间距", Value.TitleTopSpacing, 0, 100, 1, v => Save(current => current with { TitleTopSpacing = v }));
                Number("标题下间距", Value.TitleBottomSpacing, 0, 100, 1, v => Save(current => current with { TitleBottomSpacing = v }));
                Number("翻页动画时长", Value.AnimateMs, 0, 500, 10, v => Save(current => current with { AnimateMs = v }));
                break;
            case "tips":
                string[] slots = ["none", "book", "chapter", "time", "progress", "page"];
                string[] labels = ["无", "书名", "章名", "时间", "进度", "页码"];
                Choice("页眉左", labels, labels[Array.IndexOf(slots, Value.TipHeaderLeft)], v => Save(current => current with { TipHeaderLeft = slots[Array.IndexOf(labels, v)] }));
                Choice("页眉中", labels, labels[Array.IndexOf(slots, Value.TipHeaderCenter)], v => Save(current => current with { TipHeaderCenter = slots[Array.IndexOf(labels, v)] }));
                Choice("页眉右", labels, labels[Array.IndexOf(slots, Value.TipHeaderRight)], v => Save(current => current with { TipHeaderRight = slots[Array.IndexOf(labels, v)] }));
                Choice("页脚左", labels, labels[Array.IndexOf(slots, Value.TipFooterLeft)], v => Save(current => current with { TipFooterLeft = slots[Array.IndexOf(labels, v)] }));
                Choice("页脚中", labels, labels[Array.IndexOf(slots, Value.TipFooterCenter)], v => Save(current => current with { TipFooterCenter = slots[Array.IndexOf(labels, v)] }));
                Choice("页脚右", labels, labels[Array.IndexOf(slots, Value.TipFooterRight)], v => Save(current => current with { TipFooterRight = slots[Array.IndexOf(labels, v)] }));
                Toggle("页眉分割线", Value.HeaderShowDivider, v => Save(current => current with { HeaderShowDivider = v }));
                Toggle("页脚分割线", Value.FooterShowDivider, v => Save(current => current with { FooterShowDivider = v }));
                break;
            case "click": Action("编辑九宫格点击区域", () => module.RunUi(async ct =>
                await DesktopModalHost.ShowSurfaceAsync(this, new NovelClickAreaEditorView(module), dismissOnOutside: true, cancellationToken: ct, stack: true))); break;
            default:
                var themes = new Grid { ColumnSpacing = 8, RowSpacing = 8 };
                for (int i = 0; i < 4; i++) themes.ColumnDefinitions.Add(new ColumnDefinition());
                themes.RowDefinitions.Add(new RowDefinition()); themes.RowDefinitions.Add(new RowDefinition());
                for (int i = 0; i < NovelAppearance.Themes.Length; i++)
                {
                    int index = i; var theme = NovelAppearance.Themes[i];
                    var button = new Button { Content = theme.Name, Height = 48, CornerRadius = new(12), HorizontalAlignment = HorizontalAlignment.Stretch,
                        Background = new SolidColorBrush(NovelTextStyle.Color(theme.Background)), Foreground = new SolidColorBrush(NovelTextStyle.Color(theme.Foreground)), FontWeight = Microsoft.UI.Text.FontWeights.Normal };
                    button.Click += (_, _) => Save(current => current with { Theme = index, Background = theme.Background, Foreground = theme.Foreground });
                    Grid.SetColumn(button, i % 4); Grid.SetRow(button, i / 4); themes.Children.Add(button);
                }
                Fields.Children.Add(themes);
                Text("背景颜色", Value.Background, v => Save(current => current with { Background = v }));
                Text("文字颜色", Value.Foreground, v => Save(current => current with { Foreground = v }));
                Action("选择背景图片", () => module.RunUi(async ct =>
                {
                    var path = await NovelPresentation.OpenFileAsync(this, ".png", ".jpg", ".jpeg", ".webp");
                    if (path is not null) { var image = await File.ReadAllBytesAsync(path, ct); await module.Library.UpdateAppearanceAsync(current => current with { BackgroundImage = image }, ct); }
                }));
                Action("移除背景图片", () => Save(current => current with { BackgroundImage = null }));
                string[] modes = ["cover", "slide", "scroll", "none"], names = ["覆盖", "平移", "上下", "无动画"];
                Choice("翻页模式", names, names[Array.IndexOf(modes, Value.Mode)], v => Save(current => current with { Mode = modes[Array.IndexOf(names, v)] }));
                var sizes = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 12 };
                var minus = new Button { Content = "−", FontWeight = Microsoft.UI.Text.FontWeights.Normal };
                var plus = new Button { Content = "+", FontWeight = Microsoft.UI.Text.FontWeights.Normal };
                var size = new TextBlock { Text = Value.FontSize.ToString("0"), VerticalAlignment = VerticalAlignment.Center };
                minus.Click += (_, _) => { double next = Math.Clamp(Value.FontSize - 1, 12, 72); size.Text = next.ToString("0"); Save(current => current with { FontSize = next }); };
                plus.Click += (_, _) => { double next = Math.Clamp(Value.FontSize + 1, 12, 72); size.Text = next.ToString("0"); Save(current => current with { FontSize = next }); };
                sizes.Children.Add(minus); sizes.Children.Add(size); sizes.Children.Add(plus); Fields.Children.Add(sizes);
                Number("字重", Value.FontWeight, 100, 900, 100, v => Save(current => current with { FontWeight = (int)v }));
                string[] conversions = ["none", "simplified", "traditional"], conversionNames = ["默认", "转简体", "转繁体"];
                Choice("简繁转换", conversionNames, conversionNames[Array.IndexOf(conversions, Value.Conversion)], v => Save(current => current with { Conversion = conversions[Array.IndexOf(conversionNames, v)] }));
                var brightness = new Slider { Minimum = .2, Maximum = 1, Value = Value.Brightness, StepFrequency = .01 };
                brightness.ValueChanged += (_, e) => Save(current => current with { Brightness = e.NewValue }); Add("亮度", brightness);
                Number("自动阅读速度", Value.AutoSpeed, 1, 10, 1, v => Save(current => current with { AutoSpeed = v }));
                foreach (var (key, title) in new[] { ("font", "字体"), ("spacing", "间距与版心"), ("tips", "页眉页脚"), ("click", "点击区域") })
                    Action(title + "  ›", () => { panel = key; PresentPanel(); });
                break;
        }
    }
    private void Add(string label, FrameworkElement control)
    {
        var row = new StackPanel { Spacing = 6 }; row.Children.Add(new TextBlock { Text = label }); row.Children.Add(control); Fields.Children.Add(row);
    }
    private void Number(string label, double value, double minimum, double maximum, double step, Action<double> change)
    {
        var input = new NumberBox { Value = value, Minimum = minimum, Maximum = maximum, SmallChange = step, Height = 34, MinHeight = 34,
            SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Compact, FontWeight = Microsoft.UI.Text.FontWeights.Normal };
        input.ValueChanged += (_, e) => { if (double.IsFinite(e.NewValue)) change(e.NewValue); }; Add(label, input);
    }
    private void Text(string label, string value, Action<string> change)
    {
        var input = new TextBox { Text = value, Height = 34, MinHeight = 34, FontWeight = Microsoft.UI.Text.FontWeights.Normal };
        input.LostFocus += (_, _) => change(input.Text); Add(label, input);
    }
    private void Choice(string label, string[] items, string value, Action<string> change)
    {
        var input = new ComboBox { ItemsSource = items, SelectedItem = value, Height = 34, MinHeight = 34, HorizontalAlignment = HorizontalAlignment.Stretch, FontWeight = Microsoft.UI.Text.FontWeights.Normal };
        if (input.SelectedIndex < 0) input.SelectedItem = items[0];
        input.SelectionChanged += (_, _) => { if (input.SelectedItem is string selected && Array.IndexOf(items, selected) >= 0) change(selected); }; Add(label, input);
    }
    private void Toggle(string label, bool value, Action<bool> change)
    {
        var input = new CheckBox { Content = label, IsChecked = value, FontWeight = Microsoft.UI.Text.FontWeights.Normal };
        input.Click += (_, _) => change(input.IsChecked == true); Fields.Children.Add(input);
    }
    private void Action(string title, Action run)
    {
        var button = new Button { Content = title, HorizontalAlignment = HorizontalAlignment.Stretch, FontWeight = Microsoft.UI.Text.FontWeights.Normal };
        button.Click += (_, _) => run(); Fields.Children.Add(button);
    }
    private void Back_Click(object sender, RoutedEventArgs e) { panel = "main"; PresentPanel(); }
    private void Close_Click(object sender, RoutedEventArgs e) => DesktopModalHost.CloseFor(this, this);
}
