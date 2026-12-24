using System.IO;
using MeowFilm.Desktop;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.UI;

namespace MeowFilm.Capabilities;

public sealed partial class NovelReaderSettingsSheet : UserControl
{
    private static readonly (string Label, string Family)[] FontPresets =
    [
        ("系统字体", "Microsoft YaHei UI"),
        ("黑体", "SimHei"),
        ("楷体", "KaiTi"),
        ("宋体", "SimSun"),
        ("仿宋", "FangSong")
    ];

    private static readonly string[] TextColorSwatches =
    [
        "#F6F5EF", "#DED8BF", "#DFF0D8", "#DCE9F0", "#111111", "#333333", "#555555"
    ];

    private static readonly string[] QuickStageColors =
    [
        "#E9E3D6", "#DFCEA0", "#CEE0CE", "#CEDCE0", "#EBCECE", "#D1D1D1", "#101113", "#EFEFEF"
    ];

    private static readonly string[] QuickPaperColors =
    [
        "#F7F2E8", "#F3E9C7", "#E3EFE3", "#E1EEF2", "#F5E4E4", "#DCDCDC", "#17191A", "#FFFFFF"
    ];

    private static readonly string[] QuickPopupColors =
    [
        "#F2ECE0", "#F8F1D9", "#EEF6EE", "#ECF5F8", "#FAECEB", "#E6E6E6", "#202225", "#F7F7F7"
    ];

    private readonly NovelCapability module;
    private readonly CancellationToken token;
    private readonly Action? openClickAreaEditor;
    private string panel = "main";
    private bool subscribed;
    private bool rebuilding;

    private NovelAppearance Value => module.Library.ReadingAppearance;

    internal NovelReaderSettingsSheet(NovelCapability module, CancellationToken token, Action? openClickAreaEditor = null)
    {
        this.module = module;
        this.token = token;
        this.openClickAreaEditor = openClickAreaEditor;
        InitializeComponent();
        Loaded += Sheet_Loaded;
        Unloaded += Sheet_Unloaded;
        PresentPanel();
    }

    internal string ActiveSubPanelName => panel == "main" ? "settings" : $"settings:{panel}";

    internal void SelectSubPanel(string subPanel)
    {
        if (subPanel is not ("main" or "font" or "background" or "spacing" or "more"))
            throw new ArgumentException("Unknown reader settings panel.", nameof(subPanel));
        panel = subPanel;
        HidePicker();
        PresentPanel();
    }

    private void Sheet_Loaded(object sender, RoutedEventArgs e)
    {
        if (subscribed) return;
        subscribed = true;
        module.Library.Changed += Library_Changed;
        PresentPanel();
    }

    private void Sheet_Unloaded(object sender, RoutedEventArgs e)
    {
        if (!subscribed) return;
        subscribed = false;
        module.Library.Changed -= Library_Changed;
    }

    private void Library_Changed(object? sender, EventArgs e)
    {
        if (e is NovelLibraryChangeEventArgs { Appearance: false }) return;
        if (DispatcherQueue.HasThreadAccess) PresentPanel();
        else _ = DispatcherQueue.TryEnqueue(PresentPanel);
    }

    private void Save(Func<NovelAppearance, NovelAppearance> update) =>
        module.RunUi(ct => module.Library.UpdateAppearanceAsync(update, ct));

    private static SolidColorBrush Brush(Color color) => new(color);

    private void ApplyCardPalette()
    {
        var appearance = Value;
        RequestedTheme = NovelTextStyle.IsDark(appearance) ? ElementTheme.Dark : ElementTheme.Light;
        RootCard.Background = Brush(NovelTextStyle.PanelColor(appearance));
        RootCard.BorderBrush = Brush(NovelTextStyle.PanelBorderColor(appearance));
        BackButton.Background = Brush(NovelTextStyle.PanelCellColor(appearance));
        BackButton.Foreground = Brush(NovelTextStyle.PanelForeground(appearance));
        TitleText.Foreground = Brush(NovelTextStyle.PanelForeground(appearance));
        PickerCard.Background = Brush(NovelTextStyle.PanelColor(appearance));
        PickerCard.BorderBrush = Brush(NovelTextStyle.PanelBorderColor(appearance));
        PickerTitle.Foreground = Brush(NovelTextStyle.PanelMutedForeground(appearance));
    }

    private void PresentPanel()
    {
        if (rebuilding) return;
        rebuilding = true;
        try
        {
            ApplyCardPalette();
            Fields.Children.Clear();
            bool isMain = panel == "main";
            SubHeader.Visibility = isMain ? Visibility.Collapsed : Visibility.Visible;
            TitleText.Text = panel switch
            {
                "font" => "字体设置",
                "background" => "背景设置",
                "spacing" => "间距设置",
                "more" => "更多设置",
                _ => "阅读设置"
            };
            switch (panel)
            {
                case "font":
                    BuildFontPanel();
                    break;
                case "background":
                    BuildBackgroundPanel();
                    break;
                case "spacing":
                    BuildSpacingPanel();
                    break;
                case "more":
                    BuildMorePanel();
                    break;
                default:
                    BuildMainPanel();
                    break;
            }
        }
        finally
        {
            rebuilding = false;
        }
    }

    private void BuildMainPanel()
    {
        var a = Value;
        var fg = Brush(NovelTextStyle.PanelForeground(a));
        var muted = Brush(NovelTextStyle.PanelMutedForeground(a));
        var cell = Brush(NovelTextStyle.PanelCellColor(a));
        var selectedBg = Brush(NovelTextStyle.PanelSelectedCellColor(a));
        var selectedFg = Brush(NovelTextStyle.PanelSelectedForeground(a));
        var border = Brush(NovelTextStyle.PanelBorderColor(a));
        bool isDarkTheme = NovelTextStyle.IsDark(a);

        // 1. 亮度
        var brightnessSlider = new Slider
        {
            Minimum = 30,
            Maximum = 100,
            StepFrequency = 1,
            Value = Math.Round(a.Brightness * 100),
            VerticalAlignment = VerticalAlignment.Center,
            HorizontalAlignment = HorizontalAlignment.Stretch
        };
        var activeTrackBrush = isDarkTheme ? selectedBg : fg;
        var thumbBrush = Brush(Windows.UI.Color.FromArgb(255, 0xFF, 0xFF, 0xFF));
        brightnessSlider.Resources["SliderTrackFill"] = cell;
        brightnessSlider.Resources["SliderTrackFillPointerOver"] = cell;
        brightnessSlider.Resources["SliderTrackFillPressed"] = cell;
        brightnessSlider.Resources["SliderTrackValueFill"] = activeTrackBrush;
        brightnessSlider.Resources["SliderTrackValueFillPointerOver"] = activeTrackBrush;
        brightnessSlider.Resources["SliderTrackValueFillPressed"] = activeTrackBrush;
        brightnessSlider.Resources["SliderThumbBackground"] = thumbBrush;
        brightnessSlider.Resources["SliderThumbBackgroundPointerOver"] = thumbBrush;
        brightnessSlider.Resources["SliderThumbBackgroundPressed"] = thumbBrush;
        brightnessSlider.ValueChanged += (_, e) =>
        {
            if (rebuilding) return;
            double next = Math.Clamp(Math.Round(e.NewValue) / 100.0, 0.3, 1.0);
            Save(current => current with { Brightness = next });
        };
        Fields.Children.Add(MakeMainRow("亮度", brightnessSlider));

        // 2. 字体
        var fontRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10, VerticalAlignment = VerticalAlignment.Center };
        var minusFont = MakeCircleButton("A⁻", 42, cell, fg, 14);
        minusFont.Click += (_, _) =>
        {
            double next = Math.Clamp(Value.FontSize - 1, 8, 72);
            Save(current => current with { FontSize = next });
        };
        var fontSizePill = new Border
        {
            Width = 52,
            Height = 42,
            CornerRadius = new(21),
            Background = cell,
            Child = new TextBlock
            {
                Text = a.FontSize.ToString("0"),
                FontSize = 14,
                FontWeight = FontWeights.Normal,
                Foreground = fg,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center
            }
        };
        var plusFont = MakeCircleButton("A⁺", 42, cell, fg, 14);
        plusFont.Click += (_, _) =>
        {
            double next = Math.Clamp(Value.FontSize + 1, 8, 72);
            Save(current => current with { FontSize = next });
        };
        var fontSettingsBtn = MakePillButton("字体设置  ›", 42, cell, fg, new(18, 0, 18, 0));
        fontSettingsBtn.Margin = new(6, 0, 0, 0);
        fontSettingsBtn.Click += (_, _) =>
        {
            panel = "font";
            PresentPanel();
        };
        fontRow.Children.Add(minusFont);
        fontRow.Children.Add(fontSizePill);
        fontRow.Children.Add(plusFont);
        fontRow.Children.Add(fontSettingsBtn);
        Fields.Children.Add(MakeMainRow("字体", fontRow));

        // 3. 颜色 (8 个圆形色盘)
        var colorsPanel = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 12, VerticalAlignment = VerticalAlignment.Center };
        bool isDark = NovelTextStyle.IsDark(a);
        for (int i = 0; i < NovelAppearance.Themes.Length; i++)
        {
            int index = i;
            var theme = NovelAppearance.Themes[i];
            bool selected = a.Theme == index && string.IsNullOrEmpty(a.StageColor) && string.IsNullOrEmpty(a.PopupColor);
            var ringColor = selected
                ? (isDark ? Windows.UI.Color.FromArgb(255, 0xD8, 0xDC, 0xE2) : Windows.UI.Color.FromArgb(255, 0x26, 0x22, 0x1B))
                : NovelTextStyle.PanelBorderColor(a);
            var checkColor = theme.IsNight
                ? Windows.UI.Color.FromArgb(255, 0xE8, 0xEA, 0xED)
                : Windows.UI.Color.FromArgb(255, 0x26, 0x22, 0x1B);
            var swatch = new Button
            {
                Style = DesktopVisual.TryAppStyle("MeowFilm.QuietButton"),
                Width = 40,
                Height = 40,
                MinWidth = 40,
                MinHeight = 40,
                Padding = new(0),
                CornerRadius = new(20),
                Background = Brush(NovelTextStyle.Color(theme.Preview)),
                BorderBrush = Brush(ringColor),
                BorderThickness = new(selected ? 2 : 1),
                FontWeight = FontWeights.Normal,
                Content = selected
                    ? new TextBlock
                    {
                        Text = "✓",
                        FontSize = 16,
                        FontWeight = FontWeights.Normal,
                        Foreground = Brush(checkColor),
                        HorizontalAlignment = HorizontalAlignment.Center,
                        VerticalAlignment = VerticalAlignment.Center
                    }
                    : null
            };
            DesktopCursor.SetShape(swatch, DesktopCursorShape.Hand);
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(swatch, theme.Name);
            swatch.Click += (_, _) => Save(current => current with
            {
                Theme = index,
                StageColor = "",
                Background = theme.Paper,
                PopupColor = "",
                Foreground = theme.Foreground
            });
            colorsPanel.Children.Add(swatch);
        }
        var colorsScroll = new ScrollViewer
        {
            HorizontalScrollBarVisibility = ScrollBarVisibility.Hidden,
            VerticalScrollBarVisibility = ScrollBarVisibility.Disabled,
            HorizontalScrollMode = ScrollMode.Auto,
            VerticalScrollMode = ScrollMode.Disabled,
            Content = colorsPanel
        };
        Fields.Children.Add(MakeMainRow("颜色", colorsScroll));

        // 4. 背景
        var bgRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10, VerticalAlignment = VerticalAlignment.Center };
        bool noImage = a.BackgroundImage is null || a.BackgroundImage.Length == 0;
        var emptyBgCard = new Button
        {
            Style = DesktopVisual.TryAppStyle("MeowFilm.QuietButton"),
            Width = 88,
            Height = 38,
            MinWidth = 88,
            MinHeight = 38,
            Padding = new(0),
            CornerRadius = new(10),
            Background = Brush(NovelTextStyle.BodyColor(a)),
            BorderBrush = noImage ? fg : border,
            BorderThickness = new(noImage ? 1.5 : 1),
            Foreground = fg,
            FontSize = 12,
            FontWeight = FontWeights.Normal,
            Content = "空背景"
        };
        DesktopCursor.SetShape(emptyBgCard, DesktopCursorShape.Hand);
        emptyBgCard.Click += (_, _) => Save(current => current with { BackgroundImage = null });
        bgRow.Children.Add(emptyBgCard);

        if (!noImage)
        {
            var imageBgCard = new Button
            {
                Style = DesktopVisual.TryAppStyle("MeowFilm.QuietButton"),
                Width = 88,
                Height = 38,
                MinWidth = 88,
                MinHeight = 38,
                Padding = new(0),
                CornerRadius = new(10),
                Background = Brush(NovelTextStyle.AccentSoftColor(a)),
                BorderBrush = Brush(NovelTextStyle.AccentColor(a)),
                BorderThickness = new(1.5),
                Foreground = Brush(NovelTextStyle.AccentColor(a)),
                FontSize = 12,
                FontWeight = FontWeights.Normal,
                Content = "自定义图"
            };
            DesktopCursor.SetShape(imageBgCard, DesktopCursorShape.Hand);
            imageBgCard.Click += (_, _) => { panel = "background"; PresentPanel(); };
            bgRow.Children.Add(imageBgCard);
        }

        var customContent = new StackPanel { HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
        customContent.Children.Add(new TextBlock
        {
            Text = "＋",
            FontSize = 12,
            FontWeight = FontWeights.Normal,
            Foreground = muted,
            HorizontalAlignment = HorizontalAlignment.Center
        });
        customContent.Children.Add(new TextBlock
        {
            Text = "自定义",
            FontSize = 11,
            FontWeight = FontWeights.Normal,
            Foreground = muted,
            HorizontalAlignment = HorizontalAlignment.Center
        });
        var customCard = new Button
        {
            Style = DesktopVisual.TryAppStyle("MeowFilm.QuietButton"),
            Width = 88,
            Height = 38,
            MinWidth = 88,
            MinHeight = 38,
            Padding = new(0),
            CornerRadius = new(10),
            Background = cell,
            BorderBrush = border,
            BorderThickness = new(1),
            FontWeight = FontWeights.Normal,
            Content = customContent
        };
        DesktopCursor.SetShape(customCard, DesktopCursorShape.Hand);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(customCard, "自定义背景");
        customCard.Click += (_, _) => { panel = "background"; PresentPanel(); };
        bgRow.Children.Add(customCard);
        Fields.Children.Add(MakeMainRow("背景", bgRow));

        // 5. 翻页 (4 段式胶囊)
        var modeTrack = new Border
        {
            Height = 42,
            CornerRadius = new(21),
            Padding = new(4),
            Background = cell
        };
        var modeGrid = new Grid();
        (string Key, string Label)[] modes =
        [
            ("cover", "覆盖"),
            ("slide", "平移"),
            ("scroll", "上下"),
            ("none", "无动画")
        ];
        for (int i = 0; i < modes.Length; i++)
        {
            modeGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            var (key, label) = modes[i];
            bool selected = a.Mode == key;
            var btn = new Button
            {
                Style = DesktopVisual.TryAppStyle("MeowFilm.QuietButton"),
                MinHeight = 0,
                Content = label,
                HorizontalAlignment = HorizontalAlignment.Stretch,
                VerticalAlignment = VerticalAlignment.Stretch,
                Padding = new(0),
                CornerRadius = new(17),
                BorderThickness = new(0),
                Background = selected ? selectedBg : Brush(Windows.UI.Color.FromArgb(0, 0, 0, 0)),
                Foreground = selected ? selectedFg : fg,
                FontSize = 13,
                FontWeight = FontWeights.Normal
            };
            DesktopCursor.SetShape(btn, DesktopCursorShape.Hand);
            btn.Click += (_, _) => Save(current => current with { Mode = key });
            Grid.SetColumn(btn, i);
            modeGrid.Children.Add(btn);
        }
        modeTrack.Child = modeGrid;
        Fields.Children.Add(MakeMainRow("翻页", modeTrack));

        // 6. 其他 (双等宽胶囊)
        var otherGrid = new Grid { ColumnSpacing = 12 };
        otherGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        otherGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        var spacingBtn = MakePillButton("间距设置", 42, cell, fg, new(16, 0, 16, 0));
        spacingBtn.HorizontalAlignment = HorizontalAlignment.Stretch;
        spacingBtn.Click += (_, _) => { panel = "spacing"; PresentPanel(); };
        var moreBtn = MakePillButton("更多  ›", 42, cell, fg, new(16, 0, 16, 0));
        moreBtn.HorizontalAlignment = HorizontalAlignment.Stretch;
        moreBtn.Click += (_, _) => { panel = "more"; PresentPanel(); };
        Grid.SetColumn(spacingBtn, 0);
        Grid.SetColumn(moreBtn, 1);
        otherGrid.Children.Add(spacingBtn);
        otherGrid.Children.Add(moreBtn);
        Fields.Children.Add(MakeMainRow("其他", otherGrid));
    }

    private void BuildFontPanel()
    {
        var a = Value;
        var fg = Brush(NovelTextStyle.PanelForeground(a));
        var cell = Brush(NovelTextStyle.PanelCellColor(a));
        var selectedBg = Brush(NovelTextStyle.PanelSelectedCellColor(a));
        var selectedFg = Brush(NovelTextStyle.PanelSelectedForeground(a));
        var border = Brush(NovelTextStyle.PanelBorderColor(a));
        bool isDarkTheme = NovelTextStyle.IsDark(a);

        // 正文字体
        var chips = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        var items = FontPresets.ToList();
        if (!items.Any(p => string.Equals(p.Family, a.FontFamily, StringComparison.OrdinalIgnoreCase)) && !string.IsNullOrWhiteSpace(a.FontFamily))
            items.Add((a.FontFamily, a.FontFamily));
        foreach (var (label, family) in items)
        {
            bool selected = string.Equals(a.FontFamily, family, StringComparison.OrdinalIgnoreCase);
            var chip = MakePillButton(label, 36, selected ? selectedBg : cell, selected ? selectedFg : fg, new(16, 0, 16, 0));
            chip.FontSize = 13;
            if (selected)
            {
                chip.BorderThickness = new(1);
                chip.BorderBrush = border;
            }
            chip.Click += (_, _) => Save(current => current with { FontFamily = family });
            chips.Children.Add(chip);
        }
        var chipScroll = new ScrollViewer
        {
            HorizontalScrollBarVisibility = ScrollBarVisibility.Hidden,
            VerticalScrollBarVisibility = ScrollBarVisibility.Disabled,
            HorizontalScrollMode = ScrollMode.Auto,
            VerticalScrollMode = ScrollMode.Disabled,
            Content = chips
        };
        Fields.Children.Add(MakeLabeledRow("正文字体", chipScroll, 72));

        // 字体大小
        Fields.Children.Add(MakeStepperRow("字体大小", a.FontSize.ToString("0"),
            () => Save(c => c with { FontSize = Math.Clamp(c.FontSize - 1, 8, 72) }),
            () => Save(c => c with { FontSize = Math.Clamp(c.FontSize + 1, 8, 72) })));

        // 字体粗细
        Fields.Children.Add(MakeStepperRow("字体粗细", a.FontWeight.ToString(),
            () => Save(c => c with { FontWeight = Math.Clamp(c.FontWeight - 100, 100, 900) }),
            () => Save(c => c with { FontWeight = Math.Clamp(c.FontWeight + 100, 100, 900) })));

        // 字体颜色 (7 个色点)
        var colorsRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 12, VerticalAlignment = VerticalAlignment.Center };
        foreach (string hex in TextColorSwatches)
        {
            bool selected = string.Equals(a.Foreground, hex, StringComparison.OrdinalIgnoreCase);
            var swatchColor = NovelTextStyle.Color(hex);
            bool darkSwatch = 0.299 * swatchColor.R + 0.587 * swatchColor.G + 0.114 * swatchColor.B < 128;
            var checkColor = darkSwatch
                ? Windows.UI.Color.FromArgb(255, 0xF5, 0xF5, 0xF5)
                : Windows.UI.Color.FromArgb(255, 0x26, 0x22, 0x1B);
            var ringColor = selected
                ? (NovelTextStyle.IsDark(a) ? Windows.UI.Color.FromArgb(255, 0xD8, 0xDC, 0xE2) : Windows.UI.Color.FromArgb(255, 0x26, 0x22, 0x1B))
                : NovelTextStyle.PanelBorderColor(a);
            var btn = new Button
            {
                Style = DesktopVisual.TryAppStyle("MeowFilm.QuietButton"),
                Width = 36,
                Height = 36,
                MinWidth = 36,
                MinHeight = 36,
                Padding = new(0),
                CornerRadius = new(18),
                Background = Brush(swatchColor),
                BorderBrush = Brush(ringColor),
                BorderThickness = new(selected ? 2 : 1),
                FontWeight = FontWeights.Normal,
                Content = selected
                    ? new TextBlock
                    {
                        Text = "✓",
                        FontSize = 14,
                        FontWeight = FontWeights.Normal,
                        Foreground = Brush(checkColor),
                        HorizontalAlignment = HorizontalAlignment.Center,
                        VerticalAlignment = VerticalAlignment.Center
                    }
                    : null
            };
            DesktopCursor.SetShape(btn, DesktopCursorShape.Hand);
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(btn, hex);
            btn.Click += (_, _) => Save(current => current with { Foreground = hex });
            colorsRow.Children.Add(btn);
        }
        Fields.Children.Add(MakeLabeledRow("字体颜色", colorsRow, 72));
    }

    private void BuildBackgroundPanel()
    {
        var a = Value;
        var fg = Brush(NovelTextStyle.PanelForeground(a));
        var muted = Brush(NovelTextStyle.PanelMutedForeground(a));
        var cell = Brush(NovelTextStyle.PanelCellColor(a));
        var border = Brush(NovelTextStyle.PanelBorderColor(a));
        bool isDarkTheme = NovelTextStyle.IsDark(a);

        Fields.Children.Add(MakeColorEditorRow("页面背景", a.ResolvedStageColor, QuickStageColors,
            hex => Save(c => c with { StageColor = hex })));
        Fields.Children.Add(MakeColorEditorRow("阅读背景", a.ResolvedPaperColor, QuickPaperColors,
            hex => Save(c => c with { Background = hex })));
        Fields.Children.Add(MakeColorEditorRow("浮窗背景", a.ResolvedPopupColor, QuickPopupColors,
            hex => Save(c => c with { PopupColor = hex })));

        var uploadRow = MakeActionRow("上传背景图片", "›", cell, fg, muted);
        uploadRow.Click += (_, _) => module.RunUi(async ct =>
        {
            var path = await NovelPresentation.OpenFileAsync(this, ".png", ".jpg", ".jpeg", ".webp");
            if (path is null) return;
            var image = await File.ReadAllBytesAsync(path, ct);
            await module.Library.UpdateAppearanceAsync(current => current with { BackgroundImage = image }, ct);
        });
        Fields.Children.Add(uploadRow);

        if (a.BackgroundImage is { Length: > 0 })
        {
            var clearRow = MakeActionRow("清除背景图片", "", Brush(NovelTextStyle.DangerSoftColor(a)), Brush(NovelTextStyle.DangerColor), muted);
            clearRow.BorderBrush = border;
            clearRow.Click += (_, _) => Save(current => current with { BackgroundImage = null });
            Fields.Children.Add(clearRow);
        }
    }

    private void BuildSpacingPanel()
    {
        var a = Value;
        // Exact 6-row order matching desktop/07-settings-spacing.png
        Fields.Children.Add(MakeStepperRow("段落行高", a.LineHeight.ToString("0.#"),
            () => Save(c => c with { LineHeight = Math.Clamp(Math.Round((c.LineHeight - 0.2) * 10) / 10.0, 1.2, 4.0) }),
            () => Save(c => c with { LineHeight = Math.Clamp(Math.Round((c.LineHeight + 0.2) * 10) / 10.0, 1.2, 4.0) })));
        Fields.Children.Add(MakeStepperRow("段落间距", a.ParagraphSpacing.ToString("0"),
            () => Save(c => c with { ParagraphSpacing = Math.Clamp(c.ParagraphSpacing - 2, 0, 60) }),
            () => Save(c => c with { ParagraphSpacing = Math.Clamp(c.ParagraphSpacing + 2, 0, 60) })));
        Fields.Children.Add(MakeStepperRow("左右边距", a.Margin.ToString("0"),
            () => Save(c => c with { Margin = Math.Clamp(c.Margin - 2, 0, 120) }),
            () => Save(c => c with { Margin = Math.Clamp(c.Margin + 2, 0, 120) })));
        Fields.Children.Add(MakeStepperRow("顶部边距", a.TopMargin.ToString("0"),
            () => Save(c => c with { TopMargin = Math.Clamp(c.TopMargin - 2, 0, 120) }),
            () => Save(c => c with { TopMargin = Math.Clamp(c.TopMargin + 2, 0, 120) })));
        Fields.Children.Add(MakeStepperRow("底部边距", a.BottomMargin.ToString("0"),
            () => Save(c => c with { BottomMargin = Math.Clamp(c.BottomMargin - 2, 0, 120) }),
            () => Save(c => c with { BottomMargin = Math.Clamp(c.BottomMargin + 2, 0, 120) })));
        Fields.Children.Add(MakeStepperRow("页面宽度", a.ContentWidth.ToString("0"),
            () => Save(c => c with { ContentWidth = Math.Clamp(c.ContentWidth - 80, 640, 1440) }),
            () => Save(c => c with { ContentWidth = Math.Clamp(c.ContentWidth + 80, 640, 1440) })));
    }

    private void BuildMorePanel()
    {
        var a = Value;
        var fg = Brush(NovelTextStyle.PanelForeground(a));
        var muted = Brush(NovelTextStyle.PanelMutedForeground(a));
        var cell = Brush(NovelTextStyle.PanelCellColor(a));

        string convLabel = a.ReadingConversion switch
        {
            "simplified" => "简体",
            "traditional" => "繁体",
            _ => "原文"
        };
        var convRow = MakeActionRow("简繁体设置", $"{convLabel}  ›", cell, fg, muted);
        convRow.Click += (_, _) => ShowChoicePicker(
            "简繁体设置",
            [("none", "原文"), ("simplified", "简体"), ("traditional", "繁体")],
            a.ReadingConversion,
            selected => Save(c => c with { Conversion = selected }));
        Fields.Children.Add(convRow);

        string clickModeLabel = a.ClickAreaMode == "nine-grid" ? "九宫格" : "三段式";
        var clickModeRow = MakeActionRow("点击区域模式", $"{clickModeLabel}  ›", cell, fg, muted);
        clickModeRow.Click += (_, _) => ShowChoicePicker(
            "点击区域模式",
            [("three-zone", "三段式"), ("nine-grid", "九宫格")],
            a.ClickAreaMode,
            selected => Save(c => c with { ClickAreaMode = selected }));
        Fields.Children.Add(clickModeRow);

        var clickEditorRow = MakeActionRow("点击区域设置", $"{clickModeLabel}  ›", cell, fg, muted);
        clickEditorRow.Click += (_, _) =>
        {
            var open = openClickAreaEditor;
            DesktopModalHost.CloseFor(this, this);
            open?.Invoke();
        };
        Fields.Children.Add(clickEditorRow);

        Fields.Children.Add(MakeStepperRow("动画时长", a.AnimateMs.ToString("0"),
            () => Save(c => c with { AnimateMs = Math.Clamp(c.AnimateMs - 50, 0, 500) }),
            () => Save(c => c with { AnimateMs = Math.Clamp(c.AnimateMs + 50, 0, 500) })));
    }

    private void ShowChoicePicker(string title, (string Key, string Label)[] options, string currentKey, Action<string> onSelect)
    {
        var a = Value;
        var fg = Brush(NovelTextStyle.PanelForeground(a));
        var selectedBg = Brush(NovelTextStyle.PanelSelectedCellColor(a));
        var selectedFg = Brush(NovelTextStyle.PanelSelectedForeground(a));
        PickerTitle.Text = title;
        PickerItems.Children.Clear();
        foreach (var (key, label) in options)
        {
            bool selected = key == currentKey;
            var grid = new Grid();
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            grid.Children.Add(new TextBlock
            {
                Text = label,
                FontSize = 14,
                FontWeight = FontWeights.Normal,
                Foreground = selected ? selectedFg : fg,
                VerticalAlignment = VerticalAlignment.Center
            });
            if (selected)
            {
                var check = new TextBlock
                {
                    Text = "✓",
                    FontSize = 14,
                    FontWeight = FontWeights.Normal,
                    Foreground = selectedFg,
                    VerticalAlignment = VerticalAlignment.Center
                };
                Grid.SetColumn(check, 1);
                grid.Children.Add(check);
            }
            var btn = new Button
            {
                Style = DesktopVisual.TryAppStyle("MeowFilm.QuietButton"),
                HorizontalAlignment = HorizontalAlignment.Stretch,
                HorizontalContentAlignment = HorizontalAlignment.Stretch,
                Height = 40,
                MinHeight = 40,
                Padding = new(12, 0, 12, 0),
                CornerRadius = new(12),
                BorderThickness = new(0),
                Background = selected ? selectedBg : Brush(Windows.UI.Color.FromArgb(0, 0, 0, 0)),
                FontWeight = FontWeights.Normal,
                Content = grid
            };
            DesktopCursor.SetShape(btn, DesktopCursorShape.Hand);
            btn.Click += (_, _) =>
            {
                HidePicker();
                onSelect(key);
            };
            PickerItems.Children.Add(btn);
        }
        PickerOverlay.Visibility = Visibility.Visible;
    }

    private void HidePicker() => PickerOverlay.Visibility = Visibility.Collapsed;

    private Grid MakeMainRow(string label, FrameworkElement content) => MakeLabeledRow(label, content, 52);

    private Grid MakeLabeledRow(string label, FrameworkElement content, double labelWidth)
    {
        var row = new Grid { ColumnSpacing = 12 };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(labelWidth) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        var text = new TextBlock
        {
            Text = label,
            FontSize = 14,
            FontWeight = FontWeights.Normal,
            Foreground = Brush(NovelTextStyle.PanelMutedForeground(Value)),
            VerticalAlignment = VerticalAlignment.Center
        };
        row.Children.Add(text);
        Grid.SetColumn(content, 1);
        row.Children.Add(content);
        return row;
    }

    private Grid MakeStepperRow(string label, string valueText, Action onMinus, Action onPlus)
    {
        var a = Value;
        var fg = Brush(NovelTextStyle.PanelForeground(a));
        var cell = Brush(NovelTextStyle.PanelCellColor(a));
        var controls = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10, VerticalAlignment = VerticalAlignment.Center };
        var minus = MakeCircleButton("−", 40, cell, fg, 16);
        minus.Click += (_, _) => onMinus();
        var valuePill = new Border
        {
            Width = 58,
            Height = 40,
            CornerRadius = new(20),
            Background = cell,
            Child = new TextBlock
            {
                Text = valueText,
                FontSize = 14,
                FontWeight = FontWeights.Normal,
                Foreground = fg,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center
            }
        };
        var plus = MakeCircleButton("+", 40, cell, fg, 16);
        plus.Click += (_, _) => onPlus();
        controls.Children.Add(minus);
        controls.Children.Add(valuePill);
        controls.Children.Add(plus);
        return MakeLabeledRow(label, controls, 72);
    }

    private Grid MakeColorEditorRow(string label, string currentHex, string[] quickHexes, Action<string> onApply)
    {
        var a = Value;
        var fg = Brush(NovelTextStyle.PanelForeground(a));
        var cell = Brush(NovelTextStyle.PanelCellColor(a));
        var border = Brush(NovelTextStyle.PanelBorderColor(a));
        bool isDarkTheme = NovelTextStyle.IsDark(a);

        var stack = new StackPanel { Spacing = 8 };
        var top = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10, VerticalAlignment = VerticalAlignment.Center };
        var previewBorder = new Border
        {
            Width = 76,
            Height = 34,
            CornerRadius = new(8),
            BorderThickness = new(1),
            BorderBrush = border,
            Background = Brush(NovelTextStyle.Color(currentHex))
        };
        var input = new TextBox
        {
            Text = currentHex,
            Width = 104,
            Height = 34,
            MinHeight = 34,
            FontSize = 13,
            FontWeight = FontWeights.Normal,
            CornerRadius = new(10),
            Background = cell,
            Foreground = fg,
            BorderBrush = border,
            BorderThickness = new(1),
            PlaceholderText = "#RRGGBB"
        };
        void CommitInput()
        {
            string trimmed = input.Text.Trim();
            if (NovelAppearance.TryParseColor(trimmed, out _, out _, out _, out _))
                onApply(trimmed);
            else
                input.Text = currentHex;
        }
        input.LostFocus += (_, _) => CommitInput();
        input.KeyDown += (_, e) =>
        {
            if (e.Key == Windows.System.VirtualKey.Enter)
            {
                CommitInput();
                e.Handled = true;
            }
        };
        top.Children.Add(previewBorder);
        top.Children.Add(input);
        stack.Children.Add(top);

        var dots = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        foreach (string hex in quickHexes)
        {
            bool selected = string.Equals(currentHex, hex, StringComparison.OrdinalIgnoreCase);
            var dot = new Button
            {
                Style = DesktopVisual.TryAppStyle("MeowFilm.QuietButton"),
                Width = 26,
                Height = 26,
                MinWidth = 26,
                MinHeight = 26,
                Padding = new(0),
                CornerRadius = new(13),
                Background = Brush(NovelTextStyle.Color(hex)),
                BorderBrush = selected ? fg : border,
                BorderThickness = new(selected ? 2 : 1),
                FontWeight = FontWeights.Normal
            };
            DesktopCursor.SetShape(dot, DesktopCursorShape.Hand);
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(dot, hex);
            dot.Click += (_, _) => onApply(hex);
            dots.Children.Add(dot);
        }
        stack.Children.Add(dots);

        return MakeLabeledRow(label, stack, 72);
    }

    private static Button MakeCircleButton(string text, double size, Brush bg, Brush fg, double fontSize)
    {
        var btn = new Button
        {
            Style = DesktopVisual.TryAppStyle("MeowFilm.QuietButton"),
            Width = size,
            Height = size,
            MinWidth = size,
            MinHeight = size,
            Padding = new(0),
            CornerRadius = new(size / 2),
            Background = bg,
            Foreground = fg,
            BorderThickness = new(0),
            FontSize = fontSize,
            FontWeight = FontWeights.Normal,
            Content = text
        };
        DesktopCursor.SetShape(btn, DesktopCursorShape.Hand);
        return btn;
    }

    private static Button MakePillButton(string text, double height, Brush bg, Brush fg, Thickness padding)
    {
        var btn = new Button
        {
            Style = DesktopVisual.TryAppStyle("MeowFilm.QuietButton"),
            Height = height,
            MinHeight = height,
            Padding = padding,
            CornerRadius = new(height / 2),
            Background = bg,
            Foreground = fg,
            BorderThickness = new(0),
            FontSize = 14,
            FontWeight = FontWeights.Normal,
            Content = text
        };
        DesktopCursor.SetShape(btn, DesktopCursorShape.Hand);
        return btn;
    }

    private static Button MakeActionRow(string label, string trailing, Brush bg, Brush fg, Brush muted)
    {
        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.Children.Add(new TextBlock
        {
            Text = label,
            FontSize = 14,
            FontWeight = FontWeights.Normal,
            Foreground = fg,
            VerticalAlignment = VerticalAlignment.Center
        });
        if (!string.IsNullOrEmpty(trailing))
        {
            var right = new TextBlock
            {
                Text = trailing,
                FontSize = 13,
                FontWeight = FontWeights.Normal,
                Foreground = muted,
                VerticalAlignment = VerticalAlignment.Center
            };
            Grid.SetColumn(right, 1);
            grid.Children.Add(right);
        }
        var btn = new Button
        {
            Style = DesktopVisual.TryAppStyle("MeowFilm.QuietButton"),
            Height = 44,
            MinHeight = 44,
            HorizontalAlignment = HorizontalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            Padding = new(16, 0, 16, 0),
            CornerRadius = new(16),
            BorderThickness = new(0),
            Background = bg,
            FontWeight = FontWeights.Normal,
            Content = grid
        };
        DesktopCursor.SetShape(btn, DesktopCursorShape.Hand);
        return btn;
    }

    private void Back_Click(object sender, RoutedEventArgs e)
    {
        panel = "main";
        HidePicker();
        PresentPanel();
    }

    private void PickerOverlay_Tapped(object sender, TappedRoutedEventArgs e) => HidePicker();

    private void PickerCard_Tapped(object sender, TappedRoutedEventArgs e) => e.Handled = true;
}
