using System.ComponentModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Capabilities;

public partial class CatalogCard : UserControl
{
    public event EventHandler<CatalogCardActivatedEventArgs>? CardActivated;

    private INotifyPropertyChanged? observed;
    private object? boundContext;
    public ICatalogCardDisplay? Item => DataContext as ICatalogCardDisplay;
    public string CardId => Item?.Id ?? "";
    public string CardTitle => Item?.Title ?? "";
    public string PosterAddress => Item?.Poster ?? "";
    public IReadOnlyList<string> PosterCandidates => Item?.PosterCandidates ?? [];
    public Visibility PlayMarkVisibility => Item?.ShowPlayMark == true ? Visibility.Visible : Visibility.Collapsed;
    public string CardScore => Item?.Score ?? "";
    public Visibility ScoreBadgeVisibility => Item?.HasScore == true ? Visibility.Visible : Visibility.Collapsed;
    public string CardTextBadge => Item?.TextBadge ?? "";
    public Visibility TextBadgeVisibility => Item is { HasTextBadge: true, HasScore: false } ? Visibility.Visible : Visibility.Collapsed;
    public string CardSubtitle => Item?.Subtitle ?? "";
    public Visibility SubtitleVisibility => Item?.HasSubtitle == true ? Visibility.Visible : Visibility.Collapsed;

    internal static double MeasureHeight(double cardWidth, bool includeSubtitle, double scale = 1d, bool useLayoutRounding = false)
    {
        double Round(double value) => useLayoutRounding && scale > 0 ? Math.Floor(value * scale + 0.5) / scale : value;
        double width = Math.Max(0, Round(cardWidth));
        double height = Round(width * 1.5) + Round(9) + Round(22);
        if (includeSubtitle) height += Round(3) + Round(21);
        return height;
    }

    public CatalogCard()
    {
        InitializeComponent();
        DataContextChanged += (_, _) => Observe();
        Loaded += (_, _) => Observe();
        Unloaded += (_, _) =>
        {
            if (IsLoaded) return;
            if (observed is not null) observed.PropertyChanged -= Changed;
            observed = null;
            boundContext = null;
            ToolTipService.SetToolTip(HitButton, null);
        };
    }

    private void Observe()
    {
        var current = DataContext;
        if (observed is not null) observed.PropertyChanged -= Changed;
        observed = IsLoaded ? current as INotifyPropertyChanged : null;
        if (observed is not null) observed.PropertyChanged += Changed;
        if (!ReferenceEquals(boundContext, current))
        {
            boundContext = current;
            Bindings.Update();
            UpdateTitleToolTip();
        }
    }

    private void TitleText_IsTextTrimmedChanged(TextBlock sender, IsTextTrimmedChangedEventArgs args) => UpdateTitleToolTip();

    private void UpdateTitleToolTip()
    {
        string? tip = Item is { ShowTruncatedTitleToolTip: true, Title.Length: > 0 } item && TitleText.IsTextTrimmed
            ? item.Title
            : null;
        ToolTipService.SetToolTip(HitButton, tip);
    }

    private void Changed(object? sender, PropertyChangedEventArgs e)
    {
        if (Item is not { } item) return;
        switch (e.PropertyName)
        {
            case nameof(ICatalogCardDisplay.Title):
                TitleText.Text = item.Title;
                AutomationProperties.SetName(HitButton, item.Title);
                UpdateTitleToolTip();
                break;
            case nameof(ICatalogCardDisplay.Poster):
            case nameof(ICatalogCardDisplay.PosterCandidates):
                Poster.PosterCandidates = item.PosterCandidates;
                Poster.Address = item.Poster;
                break;
            case nameof(ICatalogCardDisplay.Score):
                ScoreText.Text = item.Score;
                break;
            case nameof(ICatalogCardDisplay.HasScore):
                ScoreBadge.Visibility = ScoreBadgeVisibility;
                TextBadge.Visibility = TextBadgeVisibility;
                break;
            case nameof(ICatalogCardDisplay.TextBadge):
                TextBadgeText.Text = item.TextBadge;
                break;
            case nameof(ICatalogCardDisplay.HasTextBadge):
                TextBadge.Visibility = TextBadgeVisibility;
                break;
            case nameof(ICatalogCardDisplay.Subtitle):
                Subtitle.Text = item.Subtitle;
                break;
            case nameof(ICatalogCardDisplay.HasSubtitle):
                SiteLabel.Visibility = SubtitleVisibility;
                break;
            case null or "":
                Bindings.Update();
                break;
        }
    }

    private void Activate_Click(object sender, RoutedEventArgs e)
    {
        if (Item is not { } item) return;
        CardActivated?.Invoke(this, new(item));
    }
}
