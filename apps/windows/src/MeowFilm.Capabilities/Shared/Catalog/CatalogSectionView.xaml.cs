using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Capabilities;

public sealed partial class CatalogSectionView : UserControl
{
    public static readonly DependencyProperty TitleProperty = DependencyProperty.Register(nameof(Title), typeof(string), typeof(CatalogSectionView), new PropertyMetadata("", Changed));
    public static readonly DependencyProperty CanOpenTitleProperty = DependencyProperty.Register(nameof(CanOpenTitle), typeof(bool), typeof(CatalogSectionView), new PropertyMetadata(false, Changed));
    public static readonly DependencyProperty ActionTextProperty = DependencyProperty.Register(nameof(ActionText), typeof(string), typeof(CatalogSectionView), new PropertyMetadata("", Changed));
    public static readonly DependencyProperty ShowActionProperty = DependencyProperty.Register(nameof(ShowAction), typeof(bool), typeof(CatalogSectionView), new PropertyMetadata(false, Changed));
    public static readonly DependencyProperty CanActionProperty = DependencyProperty.Register(nameof(CanAction), typeof(bool), typeof(CatalogSectionView), new PropertyMetadata(true, Changed));
    public static readonly DependencyProperty ShowRefreshProperty = DependencyProperty.Register(nameof(ShowRefresh), typeof(bool), typeof(CatalogSectionView), new PropertyMetadata(false, Changed));
    public static readonly DependencyProperty CanRefreshProperty = DependencyProperty.Register(nameof(CanRefresh), typeof(bool), typeof(CatalogSectionView), new PropertyMetadata(true, Changed));
    public static readonly DependencyProperty ShowLoadingProperty = DependencyProperty.Register(nameof(ShowLoading), typeof(bool), typeof(CatalogSectionView), new PropertyMetadata(false, Changed));
    public static readonly DependencyProperty SubheaderProperty = DependencyProperty.Register(nameof(Subheader), typeof(UIElement), typeof(CatalogSectionView), new PropertyMetadata(null, Changed));
    public static readonly DependencyProperty BodyProperty = DependencyProperty.Register(nameof(Body), typeof(UIElement), typeof(CatalogSectionView), new PropertyMetadata(null, Changed));

    public string Title { get => (string)GetValue(TitleProperty); set => SetValue(TitleProperty, value); }
    public bool CanOpenTitle { get => (bool)GetValue(CanOpenTitleProperty); set => SetValue(CanOpenTitleProperty, value); }
    public string ActionText { get => (string)GetValue(ActionTextProperty); set => SetValue(ActionTextProperty, value); }
    public bool ShowAction { get => (bool)GetValue(ShowActionProperty); set => SetValue(ShowActionProperty, value); }
    public bool CanAction { get => (bool)GetValue(CanActionProperty); set => SetValue(CanActionProperty, value); }
    public bool ShowRefresh { get => (bool)GetValue(ShowRefreshProperty); set => SetValue(ShowRefreshProperty, value); }
    public bool CanRefresh { get => (bool)GetValue(CanRefreshProperty); set => SetValue(CanRefreshProperty, value); }
    public bool ShowLoading { get => (bool)GetValue(ShowLoadingProperty); set => SetValue(ShowLoadingProperty, value); }
    internal UIElement? Trailing { set { TrailingSlot.Content = value; TrailingSlot.Visibility = value is null ? Visibility.Collapsed : Visibility.Visible; } }
    public UIElement? Subheader { get => (UIElement?)GetValue(SubheaderProperty); set => SetValue(SubheaderProperty, value); }
    public UIElement? Body { get => (UIElement?)GetValue(BodyProperty); set => SetValue(BodyProperty, value); }

    public event RoutedEventHandler? TitleClicked;
    public event RoutedEventHandler? ActionClicked;
    public event RoutedEventHandler? RefreshClicked;

    public CatalogSectionView() { InitializeComponent(); Refresh(); }
    private static void Changed(DependencyObject owner, DependencyPropertyChangedEventArgs args) => ((CatalogSectionView)owner).Refresh();
    private void Refresh()
    {
        HeaderRow.Visibility = Title.Length > 0 || ShowAction || ShowRefresh ? Visibility.Visible : Visibility.Collapsed;
        ButtonTitle.Text = PlainTitle.Text = Title;
        TitleButton.Visibility = CanOpenTitle ? Visibility.Visible : Visibility.Collapsed;
        PlainTitle.Visibility = CanOpenTitle ? Visibility.Collapsed : Visibility.Visible;
        AutomationProperties.SetName(TitleButton, Title + "查看更多");
        ActionButton.Content = ActionText;
        ActionButton.Visibility = ShowAction ? Visibility.Visible : Visibility.Collapsed;
        ActionButton.IsEnabled = CanAction;
        AutomationProperties.SetName(ActionButton, ActionText);
        RefreshButton.Visibility = ShowRefresh ? Visibility.Visible : Visibility.Collapsed;
        RefreshButton.IsEnabled = CanRefresh;
        AutomationProperties.SetName(RefreshButton, Title + "刷新");
        SubheaderSlot.Content = Subheader;
        SubheaderSlot.Visibility = Subheader is null ? Visibility.Collapsed : Visibility.Visible;
        LoadingRing.IsActive = ShowLoading;
        LoadingRing.Visibility = ShowLoading ? Visibility.Visible : Visibility.Collapsed;
        BodySlot.Content = Body;
    }
    private void Title_Click(object sender, RoutedEventArgs args) => TitleClicked?.Invoke(this, args);
    private void Action_Click(object sender, RoutedEventArgs args) => ActionClicked?.Invoke(this, args);
    private void Refresh_Click(object sender, RoutedEventArgs args) => RefreshClicked?.Invoke(this, args);
}
