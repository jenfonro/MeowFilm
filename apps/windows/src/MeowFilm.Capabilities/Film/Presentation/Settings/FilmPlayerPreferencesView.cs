using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using MeowFilm.Desktop;

namespace MeowFilm.Capabilities;

internal sealed class FilmPlayerPreferencesView : UserControl
{
    private readonly StackPanel panel = new() { Spacing = 12 };
    private event Action? Refresh;
    private bool syncing;
    internal FilmPlayerPreferencesView(FilmDanmakuSettingsStore store, bool rateOnly = false)
    {
        Content = panel;
        if (rateOnly)
        {
            var rate = new ComboBox { ItemsSource = FilmDanmakuSettingsStore.Rates.Select(value => $"{value:0.##}x").ToArray() };
            Row("默认倍速", rate);
            rate.SelectionChanged += (_, _) =>
            {
                if (!syncing && rate.SelectedIndex >= 0) Run(() => store.SaveDefaultAsync(FilmDanmakuSettingsStore.Rates[rate.SelectedIndex]));
            };
            Refresh += () => rate.SelectedIndex = Array.IndexOf(FilmDanmakuSettingsStore.Rates, store.DefaultRate);
        }
        else
        {
            Toggle("弹幕", s => s.Enabled, (s, v) => s with { Enabled = v });
            Select("显示区域", [25, 50, 75, 100], s => s.DisplayArea, (s, v) => s with { DisplayArea = v });
            Select("不透明度", Enumerable.Range(10, 91).ToArray(), s => s.Opacity, (s, v) => s with { Opacity = v });
            Select("字号", [75, 85, 100, 115, 130], s => s.FontScale, (s, v) => s with { FontScale = v });
            panel.Children.Add(new TextBlock { Text = "按类型屏蔽", FontSize = 16 });
            Toggle("固定", s => s.BlockFixed, (s, v) => s with { BlockFixed = v });
            Toggle("滚动", s => s.BlockScroll, (s, v) => s with { BlockScroll = v });
            Toggle("彩色", s => s.BlockColor, (s, v) => s with { BlockColor = v });
            Toggle("高级", s => s.BlockAdvanced, (s, v) => s with { BlockAdvanced = v });
            Toggle("计数", s => s.BlockRepeatCount, (s, v) => s with { BlockRepeatCount = v });
        }
        Loaded += (_, _) => { store.Changed += Apply; Apply(); };
        Unloaded += (_, _) => store.Changed -= Apply;

        void Toggle(string label, Func<FilmDanmakuSettings, bool> get, Func<FilmDanmakuSettings, bool, FilmDanmakuSettings> set)
        {
            var toggle = new CheckBox { Style = (Style)DesktopVisual.Resource(this, "MeowFilm.Switch") };
            Row(label, toggle);
            toggle.Click += (_, _) =>
            {
                bool value = toggle.IsChecked == true;
                Run(() => store.SetAsync(s => set(s, value)));
            };
            Refresh += () => toggle.IsChecked = get(store.Current);
        }
        void Select(string label, int[] values, Func<FilmDanmakuSettings, int> get, Func<FilmDanmakuSettings, int, FilmDanmakuSettings> set)
        {
            var combo = new ComboBox { ItemsSource = values.Select(value => value + "%").ToArray(), MinWidth = 110 };
            Row(label, combo);
            combo.SelectionChanged += (_, _) =>
            {
                if (syncing || combo.SelectedIndex < 0) return;
                int value = values[combo.SelectedIndex];
                Run(() => store.SetAsync(s => set(s, value)));
            };
            Refresh += () => combo.SelectedIndex = Array.IndexOf(values, get(store.Current));
        }
    }
    private void Row(string label, Control control)
    {
        var row = new Grid();
        row.Children.Add(new TextBlock { Text = label, VerticalAlignment = VerticalAlignment.Center });
        control.HorizontalAlignment = HorizontalAlignment.Right;
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(control, label);
        row.Children.Add(control);
        panel.Children.Add(row);
    }
    private void Apply()
    {
        syncing = true;
        try { Refresh?.Invoke(); }
        finally { syncing = false; }
    }
    private async void Run(Func<Task> change)
    {
        try { await change(); }
        catch (Exception error) { Apply(); NoticeOutlet.Post(this, FilmPlaybackError.Message(error, "播放设置保存失败")); }
    }
}
