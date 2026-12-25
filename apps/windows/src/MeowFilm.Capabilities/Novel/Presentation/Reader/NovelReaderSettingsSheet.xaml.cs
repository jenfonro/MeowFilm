using System.Globalization;
using System.IO;
using MeowFilm.Desktop;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.UI;
using Windows.System;
using SkiaSharp;

namespace MeowFilm.Capabilities;

public sealed partial class NovelReaderSettingsSheet : UserControl, IDesktopEscapeInterceptor
{
    private readonly NovelCapability module;
    private readonly CancellationToken token;
    private readonly Action? openClickAreaEditor;
    private string panel = "main";
    private bool subscribed, updating;
    private NovelAppearance Value => module.Library.ReadingAppearance;
    internal string ActiveSubPanelName => panel == "main" ? "settings" : $"settings:{panel}";

    internal NovelReaderSettingsSheet(NovelCapability module, CancellationToken token, Action? openClickAreaEditor = null)
    {
        this.module = module; this.token = token; this.openClickAreaEditor = openClickAreaEditor;
        InitializeComponent(); Loaded += Loaded_; Unloaded += Unloaded_; Present();
    }
    internal void SelectSubPanel(string value)
    {
        if (value is not ("main" or "font" or "background" or "spacing" or "more")) throw new ArgumentException("Unknown reader settings panel.", nameof(value));
        panel = value; HidePicker(); Present();
    }
    private void Loaded_(object s, RoutedEventArgs e) { if (subscribed) return; subscribed = true; module.Library.Changed += Changed_; Present(); }
    private void Unloaded_(object s, RoutedEventArgs e) { if (!subscribed) return; subscribed = false; module.Library.Changed -= Changed_; }
    private void Changed_(object? s, EventArgs e) { if (e is NovelLibraryChangeEventArgs { Appearance: false }) return; if (DispatcherQueue.HasThreadAccess) Present(); else _ = DispatcherQueue.TryEnqueue(Present); }
    private void Save(Func<NovelAppearance, NovelAppearance> update, bool debounce = false)
    {
        if (debounce) module.RunUi(ct => module.Library.UpdateAppearanceDebouncedAsync(update, ct));
        else module.RunUi(ct => module.Library.UpdateAppearanceAsync(update, ct));
    }
    private static SolidColorBrush B(Color c) => new(c);
    private void Present()
    {
        if (updating) return; updating = true;
        try
        {
            var a = Value; RequestedTheme = NovelTextStyle.IsDark(a) ? ElementTheme.Dark : ElementTheme.Light;
            bool highContrast = DesktopTheme.GetIsHighContrast(this);
            var panelColor = highContrast ? SystemAppearance.GetElementColor(UIElementType.Window) : NovelTextStyle.PanelColor(a);
            var panelBorder = highContrast ? SystemAppearance.GetElementColor(UIElementType.WindowText) : NovelTextStyle.PanelBorderColor(a);
            var fgColor = highContrast ? SystemAppearance.GetElementColor(UIElementType.WindowText) : NovelTextStyle.PanelForeground(a);
            var mutedColor = highContrast ? SystemAppearance.GetElementColor(UIElementType.GrayText) : NovelTextStyle.PanelMutedForeground(a);
            var cellColor = highContrast ? SystemAppearance.GetElementColor(UIElementType.ButtonFace) : NovelTextStyle.PanelCellColor(a);
            var selectedColor = highContrast ? SystemAppearance.GetElementColor(UIElementType.Highlight) : NovelTextStyle.PanelSelectedCellColor(a);
            var selectedForeground = highContrast ? SystemAppearance.GetElementColor(UIElementType.HighlightText) : NovelTextStyle.PanelForeground(a);
            RootCard.Background = B(panelColor); RootCard.BorderBrush = B(panelBorder);
            var fg = B(fgColor); var muted = B(mutedColor); var cell = B(cellColor); var border = B(panelBorder);
            ((SolidColorBrush)Resources["ReaderForeground"]).Color = fgColor;
            ((SolidColorBrush)Resources["ReaderMuted"]).Color = mutedColor;
            ((SolidColorBrush)Resources["ReaderCell"]).Color = cellColor;
            ((SolidColorBrush)Resources["ReaderBorder"]).Color = panelBorder;
            ((SolidColorBrush)Resources["ReaderSelected"]).Color = selectedColor;
            ((SolidColorBrush)Resources["ReaderSelectedForeground"]).Color = selectedForeground;
            PickerCard.Background = B(panelColor); PickerCard.BorderBrush = B(panelBorder);
            foreach (var e in new FrameworkElement[] { MainPanel, FontPanel, BackgroundPanel, SpacingPanel, MorePanel }) e.Visibility = Visibility.Collapsed;
            var active = panel switch { "font" => FontPanel, "background" => BackgroundPanel, "spacing" => SpacingPanel, "more" => MorePanel, _ => MainPanel }; active.Visibility = Visibility.Visible;
            SubHeader.Visibility = panel == "main" ? Visibility.Collapsed : Visibility.Visible;
            TitleText.Text = panel switch { "font" => "字体设置", "background" => "背景设置", "spacing" => "间距设置", "more" => "更多设置", _ => "阅读设置" };
            MainFontSize.Text = a.FontSize.ToString("0.#", CultureInfo.InvariantCulture); Brightness.Value = a.Brightness * 100;
            FontSizeValue.Text = a.FontSize.ToString("0.#", CultureInfo.InvariantCulture); FontWeightValue.Text = a.FontWeight.ToString(CultureInfo.InvariantCulture);
            LineHeightValue.Text = a.LineHeight.ToString("0.#", CultureInfo.InvariantCulture); ParagraphSpacingValue.Text = a.ParagraphSpacing.ToString("0.#", CultureInfo.InvariantCulture);
            MarginValue.Text = a.Margin.ToString("0.#", CultureInfo.InvariantCulture); TopMarginValue.Text = a.TopMargin.ToString("0.#", CultureInfo.InvariantCulture); BottomMarginValue.Text = a.BottomMargin.ToString("0.#", CultureInfo.InvariantCulture); ContentWidthValue.Text = a.ContentWidth.ToString("0.#", CultureInfo.InvariantCulture); AnimateMsValue.Text = a.AnimateMs.ToString("0.#", CultureInfo.InvariantCulture);
            ConversionLabel.Text = a.Conversion switch { "simplified" => "简体 ›", "traditional" => "繁体 ›", _ => "原文 ›" }; ClickModeLabel.Text = a.ClickAreaMode == "nine-grid" ? "九宫格 ›" : "三段式 ›"; ClickEditorLabel.Text = ClickModeLabel.Text;
            BlankBackground.Background = B(NovelTextStyle.BodyColor(a)); BlankBackground.BorderBrush = B(a.BackgroundImage is null ? NovelTextStyle.PanelForeground(a) : NovelTextStyle.PanelBorderColor(a));
            for (int i=0;i<NovelAppearance.Themes.Length;i++) { var t=NovelAppearance.Themes[i]; ((Button)FindName($"Theme{i}")!).Background=B(NovelTextStyle.Color(t.Paper)); ThemeCheck(i, a.Theme == i); } var modes=new[]{"cover","slide","scroll","none"}; for(int i=0;i<4;i++) { var b=(Button)FindName($"Mode{i}")!; b.Background=B(modes[i]==a.Mode?NovelTextStyle.PanelSelectedCellColor(a):NovelTextStyle.PanelCellColor(a)); } for(int i=0;i<5;i++){var b=(Button)FindName($"Font{i}")!; b.Background=B(new[]{"Microsoft YaHei UI","SimHei","KaiTi","SimSun","FangSong"}[i]==a.FontFamily?NovelTextStyle.PanelSelectedCellColor(a):NovelTextStyle.PanelCellColor(a));} var textColors=new[]{"#F6F5EF","#DED8BF","#DFF0D8","#DCE9F0","#111111","#333333","#555555"}; for(int i=0;i<7;i++) ((DesktopIcon)FindName($"TextColorCheck{i}")!).Visibility=string.Equals(a.Foreground,textColors[i],StringComparison.OrdinalIgnoreCase)?Visibility.Visible:Visibility.Collapsed; StagePicker.Color=NovelTextStyle.Color(a.ResolvedStageColor); PaperPicker.Color=NovelTextStyle.Color(a.ResolvedPaperColor); PopupPicker.Color=NovelTextStyle.Color(a.ResolvedPopupColor);
            ApplyColors(a, fg, cell, border);
        } finally { updating = false; }
    }
    private void ApplyColors(NovelAppearance a, Brush fg, Brush cell, Brush border)
    {
        StageSwatch.Background = B(NovelTextStyle.Color(a.ResolvedStageColor)); PaperSwatch.Background = B(NovelTextStyle.Color(a.ResolvedPaperColor)); PopupSwatch.Background = B(NovelTextStyle.Color(a.ResolvedPopupColor));
        var colors = new[] { "#F6F5EF", "#DED8BF", "#DFF0D8", "#DCE9F0", "#111111", "#333333", "#555555" };
        for (int i=0;i<colors.Length;i++) { var b = (Button)FindName($"TextColor{i}")!; b.Background = B(NovelTextStyle.Color(colors[i])); }
    }
    private void ThemeCheck(int i, bool selected) => ((DesktopIcon)FindName($"ThemeCheck{i}")!).Visibility = selected ? Visibility.Visible : Visibility.Collapsed;
    private void Mode(int i, string mode) => ((Button)FindName($"Mode{i}")!).Background = B(NovelTextStyle.PanelSelectedCellColor(Value));
    private void Panel_Click(object s, RoutedEventArgs e) { panel = (string)((FrameworkElement)s).Tag; Present(); }
    private void Back_Click(object s, RoutedEventArgs e) { panel = "main"; HidePicker(); Present(); }
    private void Brightness_ValueChanged(object s, RangeBaseValueChangedEventArgs e) { if (!updating) Save(a => a with { Brightness = Math.Clamp(e.NewValue / 100, .3, 1) }, true); }
    private void Mode_Click(object s, RoutedEventArgs e) => Save(a => a with { Mode = (string)((FrameworkElement)s).Tag });
    private void Font_Click(object s, RoutedEventArgs e) { var i = int.Parse((string)((FrameworkElement)s).Tag); Save(a => a with { FontFamily = new[]{"Microsoft YaHei UI","SimHei","KaiTi","SimSun","FangSong"}[i] }); }
    private void Theme_Click(object s, RoutedEventArgs e) { var i = int.Parse((string)((FrameworkElement)s).Tag); var t = NovelAppearance.Themes[i]; Save(a => a with { Theme=i, StageColor="", Background=t.Paper, PopupColor="", Foreground=t.Foreground }); }
    private void TextColor_Click(object s, RoutedEventArgs e) { var i=int.Parse((string)((FrameworkElement)s).Tag); Save(a => a with { Foreground = new[]{"#F6F5EF","#DED8BF","#DFF0D8","#DCE9F0","#111111","#333333","#555555"}[i] }); }
    private void BlankBackground_Click(object s, RoutedEventArgs e) => Save(a => a with { BackgroundImage = null });
    private void Minus_Click(object s, RoutedEventArgs e) => Step((string)((FrameworkElement)s).Tag, -1);
    private void Plus_Click(object s, RoutedEventArgs e) => Step((string)((FrameworkElement)s).Tag, 1);
    private void Step(string field, double direction) => Save(a => Set(a, field, direction), true);
    private static NovelAppearance Set(NovelAppearance a, string field, double d) => field switch { "FontWeight" => a with { FontWeight=Math.Clamp(a.FontWeight+(int)d*50,100,900) }, "FontSize" => a with { FontSize=Math.Clamp(a.FontSize+d,8,72) }, "LineHeight"=>a with{LineHeight=Math.Clamp(a.LineHeight+d*.2,1.2,4)}, "ParagraphSpacing"=>a with{ParagraphSpacing=Math.Clamp(a.ParagraphSpacing+d*2,0,60)}, "Margin"=>a with{Margin=Math.Clamp(a.Margin+d*2,0,120)}, "TopMargin"=>a with{TopMargin=Math.Clamp(a.TopMargin+d*2,0,120)}, "BottomMargin"=>a with{BottomMargin=Math.Clamp(a.BottomMargin+d*2,0,120)}, "ContentWidth"=>a with{ContentWidth=Math.Clamp(a.ContentWidth+d*40,420,1080)}, "AnimateMs"=>a with{AnimateMs=Math.Clamp(a.AnimateMs+d*50,0,500)}, _=>a };
    private void Numeric_KeyDown(object s, KeyRoutedEventArgs e) { if (e.Key == VirtualKey.Enter) { Commit((TextBox)s); e.Handled=true; } }
    private void Numeric_LostFocus(object s, RoutedEventArgs e) => Commit((TextBox)s);
    private void Commit(TextBox box) { if (!double.TryParse(box.Text, NumberStyles.Float, CultureInfo.InvariantCulture, out var v)) { Present(); return; } var field=(string)box.Tag; Save(a => field switch { "FontSize"=>a with{FontSize=Math.Clamp(v,8,72)}, "LineHeight"=>a with{LineHeight=Math.Clamp(v,1.2,4)}, "ParagraphSpacing"=>a with{ParagraphSpacing=Math.Clamp(v,0,60)}, "Margin"=>a with{Margin=Math.Clamp(v,0,120)}, "TopMargin"=>a with{TopMargin=Math.Clamp(v,0,120)}, "BottomMargin"=>a with{BottomMargin=Math.Clamp(v,0,120)}, "ContentWidth"=>a with{ContentWidth=Math.Clamp(v,420,1080)}, _=>a }, true); }
    private void Conversion_Click(object s, RoutedEventArgs e) => ShowPicker("简繁体设置",new[]{("none","原文"),("simplified","简体"),("traditional","繁体")},Value.Conversion,k=>Save(a=>a with{Conversion=k}));
    private void ClickMode_Click(object s, RoutedEventArgs e) => ShowPicker("点击区域模式",new[]{("three-zone","三段式"),("nine-grid","九宫格")},Value.ClickAreaMode,k=>Save(a=>a with{ClickAreaMode=k}));
    private void ClickEditor_Click(object s, RoutedEventArgs e) { DesktopModalHost.CloseFor(this,this); openClickAreaEditor?.Invoke(); }
    private void ShowPicker(string title, (string Key,string Label)[] choices, string current, Action<string> apply) { PickerTitle.Text=title; for(int i=0;i<3;i++){var b=(Button)FindName($"Choice{i}")!; b.Visibility=i<choices.Length?Visibility.Visible:Visibility.Collapsed; if(i<choices.Length){ChoiceLabel(i).Text=choices[i].Label; ChoiceCheck(i).Visibility=choices[i].Key==current?Visibility.Visible:Visibility.Collapsed; b.Tag=(choices[i].Key,apply);}} PickerOverlay.Visibility=Visibility.Visible; RootCard.IsEnabled=false; PickerItems.Focus(FocusState.Programmatic); }
    private TextBlock ChoiceLabel(int i)=>(TextBlock)FindName($"ChoiceLabel{i}")!; private DesktopIcon ChoiceCheck(int i)=>(DesktopIcon)FindName($"ChoiceCheck{i}")!;
    private void Choice_Click(object s,RoutedEventArgs e){var t=((FrameworkElement)s).Tag; if(t is ValueTuple<string,Action<string>> x){HidePicker();x.Item2(x.Item1);}}
    private void HidePicker(){PickerOverlay.Visibility=Visibility.Collapsed;RootCard.IsEnabled=true;}
    private void PickerOverlay_Tapped(object s,TappedRoutedEventArgs e)=>HidePicker(); private void PickerCard_Tapped(object s,TappedRoutedEventArgs e)=>e.Handled=true;
    private void PickerOverlay_KeyDown(object s,KeyRoutedEventArgs e){if(e.Key==VirtualKey.Escape){HidePicker();e.Handled=true;}}
    private void ColorFlyout_Closed(object s, object e) { }
    private void BackgroundColor_Changed(ColorPicker s, ColorChangedEventArgs e) { if (updating) return; if(s.Tag is not string key)return; Save(a=>key switch{"Stage"=>a with{StageColor=$"#{e.NewColor.R:X2}{e.NewColor.G:X2}{e.NewColor.B:X2}"},"Paper"=>a with{Background=$"#{e.NewColor.R:X2}{e.NewColor.G:X2}{e.NewColor.B:X2}"},"Popup"=>a with{PopupColor=$"#{e.NewColor.R:X2}{e.NewColor.G:X2}{e.NewColor.B:X2}"},_=>a},true); }
    private async void Upload_Click(object s,RoutedEventArgs e){try{var path=await NovelPresentation.OpenFileAsync(this,".png",".jpg",".jpeg",".webp");if(path is null)return;const long max=16*1024*1024;if(new FileInfo(path).Length>max)throw new InvalidDataException("IMAGE_TOO_LARGE");await using var stream=File.OpenRead(path);using var ms=new MemoryStream();await stream.CopyToAsync(ms);var pixels=SafeImageDecoder.Decode(ms.ToArray(),2048,2048);using var bitmap=new SKBitmap(pixels.Width,pixels.Height,SKColorType.Bgra8888,SKAlphaType.Premul);System.Runtime.InteropServices.Marshal.Copy(pixels.Pixels,0,bitmap.GetPixels(),pixels.Pixels.Length);using var image=SKImage.FromBitmap(bitmap);using var output=image.Encode(SKEncodedImageFormat.Jpeg,90);Save(a=>a with{BackgroundImage=output.ToArray()});}catch(Exception ex){NoticeOutlet.Post(this,ex is InvalidDataException?ex.Message:"图片上传失败，请重试");}}
    public bool TryHandleEscape(){if(PickerOverlay.Visibility==Visibility.Visible){HidePicker();return true;}return false;}
}
