using System.Globalization;
using System.IO;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Capabilities;

public sealed partial class NovelAppearanceEditor : UserControl
{
    private static readonly string[] Modes = ["cover", "slide", "none", "scroll"];
    private static readonly string[] Conversions = ["none", "simplified", "traditional"];
    private readonly NovelAppearance initial;
    private readonly Dictionary<string, TextBox> fields = [];
    private readonly Dictionary<string, string> initialText = [];
    private readonly string initialFont;
    private byte[]? backgroundImage;
    private bool initializing = true;
    private bool modeChanged, conversionChanged, themeChanged;

    internal NovelAppearanceEditor(NovelAppearance value)
    {
        initial = value;
        InitializeComponent();
        var display = value.ForReading();
        ModeBox.ItemsSource = new[] { "覆盖", "平移", "无动画分页", "上下连续滚动" };
        ModeBox.SelectedIndex = Array.IndexOf(Modes, display.Mode);
        ConversionBox.ItemsSource = new[] { "原文", "简体", "繁体" };
        ConversionBox.SelectedIndex = Array.IndexOf(Conversions, display.Conversion);
        FontsBox.ItemsSource = NovelTextStyle.FontFamilies();
        FontsBox.Text = display.FontFamily;
        initialFont = display.FontFamily;
        BoldCheck.IsChecked = value.Bold;
        ThemeBox.ItemsSource = NovelAppearance.Themes.Select(t => t.Name).ToArray();
        ThemeBox.SelectedIndex = display.Theme;

        Register("字号", FontSizeBox, display.FontSize.ToString(CultureInfo.CurrentCulture));
        Register("行距倍数", LineHeightBox, display.LineHeight.ToString(CultureInfo.CurrentCulture));
        Register("段距", ParagraphSpacingBox, display.ParagraphSpacing.ToString(CultureInfo.CurrentCulture));
        Register("页边距", MarginBox, display.Margin.ToString(CultureInfo.CurrentCulture));
        Register("正文宽度", ContentWidthBox, display.ContentWidth.ToString(CultureInfo.CurrentCulture));
        Register("自动阅读速度（1–10）", AutoSpeedBox, display.AutoSpeed.ToString(CultureInfo.CurrentCulture));
        Register("背景颜色", BackgroundBox, display.Background);
        Register("文字颜色", ForegroundBox, display.Foreground);
        backgroundImage = display.BackgroundImage;
        Loaded += async (_, _) =>
        {
            try { await PresentBackgroundAsync(); }
            catch (OperationCanceledException) { }
            catch (Exception) { ShowError("背景图片读取失败"); }
        };
        initializing = false;
    }

    private void Register(string label, TextBox box, string value)
    {
        box.Text = value;
        fields[label] = box;
        initialText[label] = value;
    }

    private void Mode_Changed(object sender, SelectionChangedEventArgs e)
    {
        if (!initializing) modeChanged = true;
    }

    private void Conversion_Changed(object sender, SelectionChangedEventArgs e)
    {
        if (!initializing) conversionChanged = true;
    }

    private void Theme_Changed(object sender, SelectionChangedEventArgs e)
    {
        if (initializing) return;
        themeChanged = true;
        if (ThemeBox.SelectedIndex >= 0 && ThemeBox.SelectedIndex < NovelAppearance.Themes.Length)
        {
            BackgroundBox.Text = NovelAppearance.Themes[ThemeBox.SelectedIndex].Background;
            ForegroundBox.Text = NovelAppearance.Themes[ThemeBox.SelectedIndex].Foreground;
        }
    }

    private async void PickBackground_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            string? path = await NovelPresentation.OpenFileAsync(this, ".png", ".jpg", ".jpeg", ".bmp", ".webp", "*");
            if (path is not null)
            {
                var bytes = await File.ReadAllBytesAsync(path);
                await DecodeBackgroundAsync(bytes);
                backgroundImage = bytes;
                await PresentBackgroundAsync();
            }
        }
        catch (OperationCanceledException) { }
        catch { if (IsLoaded) ShowError("所选图片无法读取"); }
    }

    private void RemoveBackground_Click(object sender, RoutedEventArgs e)
    { backgroundImage = null; BackgroundPreview.Source = null; }

    private async Task PresentBackgroundAsync()
    {
        if (backgroundImage is not { } bytes) { BackgroundPreview.Source = null; return; }
        var bitmap = await DecodeBackgroundAsync(bytes);
        if (ReferenceEquals(bytes, backgroundImage)) BackgroundPreview.Source = bitmap;
    }

    private static async Task<Microsoft.UI.Xaml.Media.Imaging.BitmapImage> DecodeBackgroundAsync(byte[] bytes)
    {
        using var stream = new Windows.Storage.Streams.InMemoryRandomAccessStream();
        using (var writer = new Windows.Storage.Streams.DataWriter(stream.GetOutputStreamAt(0)))
        { writer.WriteBytes(bytes); await writer.StoreAsync(); }
        stream.Seek(0);
        var bitmap = new Microsoft.UI.Xaml.Media.Imaging.BitmapImage();
        await bitmap.SetSourceAsync(stream);
        return bitmap;
    }


    internal void ShowError(string message) => MeowFilm.Desktop.NoticeOutlet.Post(this, message);

    internal NovelAppearance Read()
    {
        bool Edited(string name) => fields[name].Text != initialText[name];
        double Get(string name, double original, bool positive = true)
        {
            if (!Edited(name)) return original;
            if (!double.TryParse(fields[name].Text, out double value) || !double.IsFinite(value) || value < 0 || positive && value == 0)
                throw new InvalidDataException("输入的排版数值无效");
            if (name == "字号" && !NovelAppearance.ValidSize(value)) throw new InvalidDataException("字号无效");
            return value;
        }
        string ReadColor(string name, string original)
        {
            if (!Edited(name)) return original;
            var value = fields[name].Text;
            _ = NovelTextStyle.Color(value);
            return value;
        }
        double speed = Get("自动阅读速度（1–10）", initial.AutoSpeed);
        if (Edited("自动阅读速度（1–10）") && speed is < 1 or > 10) throw new InvalidDataException("自动阅读速度应为 1–10");
        string font = FontsBox.Text == initialFont ? initial.FontFamily : FontsBox.Text;
        if (FontsBox.Text != initialFont && !NovelAppearance.ValidFamily(font)) throw new InvalidDataException("字体无效");
        double fontSize = Get("字号", initial.FontSize), lineHeight = Get("行距倍数", initial.LineHeight);
        if ((Edited("字号") || Edited("行距倍数")) && !NovelAppearance.ValidLineHeight(fontSize, lineHeight))
            throw new InvalidDataException("字号与行距组合无效");
        return initial with
        {
            Mode = modeChanged ? Modes[ModeBox.SelectedIndex] : initial.Mode,
            Conversion = conversionChanged ? Conversions[ConversionBox.SelectedIndex] : initial.Conversion,
            FontFamily = font,
            FontSize = fontSize,
            Bold = BoldCheck.IsChecked == true,
            LineHeight = lineHeight,
            ParagraphSpacing = Get("段距", initial.ParagraphSpacing, false),
            Margin = Get("页边距", initial.Margin, false),
            ContentWidth = Get("正文宽度", initial.ContentWidth),
            AutoSpeed = speed,
            Theme = themeChanged ? ThemeBox.SelectedIndex : initial.Theme,
            Background = ReadColor("背景颜色", initial.Background),
            Foreground = ReadColor("文字颜色", initial.Foreground),
            BackgroundImage = backgroundImage
        };
    }
}
