using System.ComponentModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using MeowFilm.Desktop;
using Windows.UI.ViewManagement;

namespace MeowFilm.Capabilities;

public sealed partial class MusicLyricRowView : UserControl
{
    private const int WordPoolLimit = 24;
    [ThreadStatic] private static SolidColorBrush? selectedTextBrush, unselectedTextBrush;
    [ThreadStatic] private static SolidColorBrush? selectedWordNormalBrush;
    [ThreadStatic] private static SolidColorBrush? selectedWordHighlightBrush;

    private static SolidColorBrush SelectedTextBrush => selectedTextBrush ??= DesktopVisual.Brush("#93C5FD");
    private static SolidColorBrush UnselectedTextBrush => unselectedTextBrush ??= DesktopVisual.Brush("#DCE2EE");
    private static SolidColorBrush SelectedWordNormalBrush => selectedWordNormalBrush ??= DesktopVisual.Brush("#E8EEF7");
    private static SolidColorBrush SelectedWordHighlightBrush => selectedWordHighlightBrush ??= DesktopVisual.Brush("#93C5FD");

    private readonly List<MusicLyricWordView> wordPool = [];
    private MusicLyricCoordinator? lyrics;
    private MusicLyricList? presenter;
    private FrameworkElement? rowHost;
    private IDisposable? themeObserver;
    private MusicLyricRow? row;
    private bool? lastSelected;
    private bool? lastActiveLine;
    private bool? lastShowTranslation;
    private bool? lastHighContrast;

    public MusicLyricRowView()
    {
        InitializeComponent();
        DataContextChanged += (_, _) => Reload();
        Loaded += (_, _) =>
        {
            themeObserver?.Dispose(); themeObserver = DesktopTheme.Observe(this, () => Refresh(force: true));
            AttachWordsToPresenter(); Reload();
        };
        Unloaded += (_, _) =>
        {
            if (IsLoaded) return;
            themeObserver?.Dispose(); themeObserver = null;
            foreach (var word in WordsPanel.Children.OfType<MusicLyricWordView>()) word.DetachPresenter();
        };
    }

    internal void Attach(MusicLyricList? list, FrameworkElement? host, MusicLyricCoordinator? owner)
    {
        foreach (var word in WordsPanel.Children.OfType<MusicLyricWordView>()) word.DetachPresenter();
        presenter = list; rowHost = host; lyrics = owner;
        AttachWordsToPresenter(); Refresh(force: true);
    }

    internal void RefreshPresentation(bool force = false) => Refresh(force);

    private void AttachWordsToPresenter()
    {
        if (presenter is null) return;
        var host = rowHost ?? this;
        for (int i = 0; i < WordsPanel.Children.Count; i++)
            if (WordsPanel.Children[i] is MusicLyricWordView word) word.AttachPresenter(presenter, host);
    }

    private void Reload()
    {
        if (!ReferenceEquals(row, DataContext))
        {
            row = DataContext as MusicLyricRow;
            SyncWordViews(row?.Words);
            lastSelected = null;
            lastActiveLine = null;
            lastShowTranslation = null;
            presenter?.NotifyRowBound();
        }
        PlainText.Text = row?.Text ?? "";
        PlainText.Visibility = WordsPanel.Children.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        LyricTranslation.Text = row?.Translation ?? "";
        RomanizationText.Text = row?.Romanization ?? "";
        Refresh(force: true);
    }

    internal bool HasRow(object? item) => ReferenceEquals(row, item);

    private void SyncWordViews(IReadOnlyList<MusicLyricWord>? timed)
    {
        int targetCount = timed?.Count ?? 0, currentCount = WordsPanel.Children.Count;
        for (int i = 0, reuse = Math.Min(currentCount, targetCount); i < reuse; i++)
            ((MusicLyricWordView)WordsPanel.Children[i]).Word = timed![i];
        var host = rowHost ?? this;
        for (int i = currentCount; i < targetCount; i++)
        {
            var view = wordPool.Count > 0 ? wordPool[^1] : new MusicLyricWordView();
            if (wordPool.Count > 0) wordPool.RemoveAt(wordPool.Count - 1);
            view.Word = timed![i];
            WordsPanel.Children.Add(view);
            if (presenter is not null) view.AttachPresenter(presenter, host);
        }
        for (int i = currentCount - 1; i >= targetCount; i--)
        {
            var view = (MusicLyricWordView)WordsPanel.Children[i];
            view.DetachPresenter();
            WordsPanel.Children.RemoveAt(i);
            view.StopHighlight(0);
            if (wordPool.Count < WordPoolLimit) wordPool.Add(view);
        }
    }

    private void Refresh(bool force = false)
    {
        bool selected = lyrics is { } owner && owner.LyricDisplayIndex is int displayIndex &&
            displayIndex >= 0 && displayIndex < owner.Lyrics.Count && ReferenceEquals(owner.Lyrics[displayIndex], row);
        bool activeLine = selected && lyrics?.HasLyricPreview != true;
        bool showTranslation = lyrics?.ShowLyricTranslation != false && LyricTranslation.Text.Length > 0;
        bool contrast = DesktopTheme.GetIsHighContrast(this);
        if (force || lastSelected != selected || lastActiveLine != activeLine || lastHighContrast != contrast)
        {
            lastSelected = selected;
            lastActiveLine = activeLine;
            lastHighContrast = contrast;
            var normal = contrast ? SystemAppearance.GetElementBrush(selected ? UIElementType.Highlight : UIElementType.WindowText) :
                (TryBrush(selected ? "LyricHighlight" : "LyricNormal") ?? (selected ? SelectedTextBrush : UnselectedTextBrush));
            PlainText.Foreground = LyricTranslation.Foreground = RomanizationText.Foreground = normal;
            var wordNormal = TryBrush("LyricUnsung") ?? (selected ? SelectedWordNormalBrush : UnselectedTextBrush);
            var wordHighlight = TryBrush("LyricHighlight") ?? SelectedWordHighlightBrush;
            var visual = Microsoft.UI.Xaml.Hosting.ElementCompositionPreview.GetElementVisual(this);
            visual.Scale = activeLine ? new System.Numerics.Vector3(1.08f, 1.08f, 1) : System.Numerics.Vector3.One;
            visual.Opacity = 1f;
            for (int i = 0; i < WordsPanel.Children.Count; i++)
            {
                if (WordsPanel.Children[i] is MusicLyricWordView word)
                {
                    word.SetColors(wordNormal, wordHighlight, contrast);
                    word.SetActiveLine(activeLine);
                }
            }
        }
        if (force || lastShowTranslation != showTranslation)
        {
            lastShowTranslation = showTranslation;
            LyricTranslation.Visibility = showTranslation ? Visibility.Visible : Visibility.Collapsed;
        }
        bool main = lyrics?.DisplayMain != false;
        PlainText.Visibility = main && WordsPanel.Children.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        WordsPanel.Visibility = main && WordsPanel.Children.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        LyricTranslation.FontSize = RomanizationText.FontSize = main ? 14 : 20;
        RomanizationText.Visibility = lyrics?.ShowRomanization == true && RomanizationText.Text.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    private Brush? TryBrush(string key) =>
        presenter is not null && presenter.Resources.TryGetValue(key, out object pv) && pv is Brush pb ? pb :
        Resources.TryGetValue(key, out object value) ? value as Brush : null;
}
