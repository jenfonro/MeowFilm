using System.Collections;
using System.Collections.Specialized;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using MeowFilm.Desktop;

namespace MeowFilm.Capabilities;

public sealed class SettingsPriorityMoveEventArgs(object source, object target) : EventArgs
{
    public object Source { get; } = source;
    public object Target { get; } = target;
}
public sealed class SettingsPriorityToggleEventArgs(object item, bool enabled) : EventArgs
{
    public object Item { get; } = item;
    public bool Enabled { get; } = enabled;
}

public partial class SettingsPriorityList : UserControl
{
    public static readonly DependencyProperty ItemsSourceProperty = DependencyProperty.Register(nameof(ItemsSource),
        typeof(IEnumerable), typeof(SettingsPriorityList), new PropertyMetadata(null, ItemsChanged));
    public static readonly DependencyProperty TitleProperty = DependencyProperty.Register(nameof(Title),
        typeof(string), typeof(SettingsPriorityList), new PropertyMetadata(""));
    public static readonly DependencyProperty ShowTitleProperty = DependencyProperty.Register(nameof(ShowTitle),
        typeof(bool), typeof(SettingsPriorityList), new PropertyMetadata(true));
    public static readonly DependencyProperty ShowLogosProperty = DependencyProperty.Register(nameof(ShowLogos),
        typeof(bool), typeof(SettingsPriorityList), new PropertyMetadata(false, PresentationChanged));
    public static readonly DependencyProperty ShowToggleProperty = DependencyProperty.Register(nameof(ShowToggle),
        typeof(bool), typeof(SettingsPriorityList), new PropertyMetadata(true, PresentationChanged));
    public static readonly DependencyProperty CanEditProperty = DependencyProperty.Register(nameof(CanEdit),
        typeof(bool), typeof(SettingsPriorityList), new PropertyMetadata(false));
    private readonly HashSet<Image> mountedLogos = [];
    private readonly HashSet<CheckBox> mountedToggles = [];
    private INotifyCollectionChanged? subscribed;
    private readonly HashSet<Button> mountedMoveButtons = [];
    private bool Ready => IsLoaded && DesktopVisual.IsVisible(this) && IsEnabled && CanEdit;

    public SettingsPriorityList()
    {
        InitializeComponent();
        Loaded += (_, _) =>
        {
            ObserveCollection();
            RefreshRowPresentation();
        };
        Unloaded += (_, _) =>
        {
            if (IsLoaded) return;
            Unsubscribe();
            mountedLogos.Clear(); mountedToggles.Clear(); mountedMoveButtons.Clear();
        };
    }

    public IEnumerable? ItemsSource { get => (IEnumerable?)GetValue(ItemsSourceProperty); set => SetValue(ItemsSourceProperty, value); }
    public string Title { get => (string)GetValue(TitleProperty); set => SetValue(TitleProperty, value); }
    public bool ShowTitle { get => (bool)GetValue(ShowTitleProperty); set => SetValue(ShowTitleProperty, value); }
    public bool ShowLogos { get => (bool)GetValue(ShowLogosProperty); set => SetValue(ShowLogosProperty, value); }
    public bool ShowToggle { get => (bool)GetValue(ShowToggleProperty); set => SetValue(ShowToggleProperty, value); }
    public bool CanEdit { get => (bool)GetValue(CanEditProperty); set => SetValue(CanEditProperty, value); }
    public event EventHandler<SettingsPriorityMoveEventArgs>? MoveRequested;
    public event EventHandler<SettingsPriorityToggleEventArgs>? ToggleRequested;

    private static void ItemsChanged(DependencyObject sender, DependencyPropertyChangedEventArgs e)
    {
        var view = (SettingsPriorityList)sender;
        if (view.IsLoaded) view.ObserveCollection();
        view.RefreshMoveButtons();
    }
    private static void PresentationChanged(DependencyObject sender, DependencyPropertyChangedEventArgs e) =>
        ((SettingsPriorityList)sender).RefreshRowPresentation();
    private void ItemLogo_Loaded(object sender, RoutedEventArgs e)
    {
        if (sender is not Image logo) return;
        mountedLogos.Add(logo);
        logo.Unloaded -= ItemLogo_Unloaded;
        logo.Unloaded += ItemLogo_Unloaded;
        logo.Visibility = ShowLogos ? Visibility.Visible : Visibility.Collapsed;
    }
    private void ItemLogo_Unloaded(object sender, RoutedEventArgs e)
    {
        if (sender is Image logo && !logo.IsLoaded) mountedLogos.Remove(logo);
    }
    private void ItemToggle_Loaded(object sender, RoutedEventArgs e)
    {
        if (sender is not CheckBox toggle) return;
        mountedToggles.Add(toggle);
        toggle.Unloaded -= ItemToggle_Unloaded;
        toggle.Unloaded += ItemToggle_Unloaded;
        toggle.Visibility = ShowToggle ? Visibility.Visible : Visibility.Collapsed;
    }
    private void ItemToggle_Unloaded(object sender, RoutedEventArgs e)
    {
        if (sender is CheckBox toggle && !toggle.IsLoaded) mountedToggles.Remove(toggle);
    }
    private void RefreshRowPresentation()
    {
        var logoVisibility = ShowLogos ? Visibility.Visible : Visibility.Collapsed;
        foreach (var logo in mountedLogos) logo.Visibility = logoVisibility;
        var toggleVisibility = ShowToggle ? Visibility.Visible : Visibility.Collapsed;
        foreach (var toggle in mountedToggles) toggle.Visibility = toggleVisibility;
    }
    private void ObserveCollection()
    {
        Unsubscribe();
        subscribed = ItemsSource as INotifyCollectionChanged;
        if (subscribed is not null) subscribed.CollectionChanged += CollectionChanged;
    }
    private void Unsubscribe()
    {
        if (subscribed is not null) subscribed.CollectionChanged -= CollectionChanged;
        subscribed = null;
    }
    private void CollectionChanged(object? sender, NotifyCollectionChangedEventArgs e)
    {
        if (!PriorityItems.Items.Contains(PriorityItems.SelectedItem)) PriorityItems.SelectedItem = null;
        RefreshMoveButtons();
    }
    private void MoveButton_Loaded(object sender, RoutedEventArgs e)
    {
        if (sender is not Button button) return;
        mountedMoveButtons.Add(button);
        RefreshMoveButton(button);
    }
    private void MoveButton_Unloaded(object sender, RoutedEventArgs e)
    {
        if (sender is Button button && !button.IsLoaded) mountedMoveButtons.Remove(button);
    }
    private void MoveButton_DataContextChanged(FrameworkElement sender, DataContextChangedEventArgs args)
    {
        if (sender is Button button) RefreshMoveButton(button);
    }
    private void RefreshMoveButtons()
    {
        foreach (var button in mountedMoveButtons) RefreshMoveButton(button);
    }
    private void RefreshMoveButton(Button button)
    {
        int index = PriorityItems.Items.IndexOf(button.DataContext);
        int adjacent = index + (button.Name == "MoveUpButton" ? -1 : 1);
        button.IsEnabled = index >= 0 && adjacent >= 0 && adjacent < PriorityItems.Items.Count;
    }
    private void MoveUp_Click(object sender, RoutedEventArgs e) => RequestMove(sender, -1);
    private void MoveDown_Click(object sender, RoutedEventArgs e) => RequestMove(sender, 1);
    private void RequestMove(object sender, int direction)
    {
        if (!Ready || sender is not Button { IsEnabled: true, Tag: { } row }) return;
        int index = PriorityItems.Items.IndexOf(row);
        int adjacent = index + direction;
        if (index < 0 || adjacent < 0 || adjacent >= PriorityItems.Items.Count) return;
        MoveRequested?.Invoke(this, new(row, PriorityItems.Items[adjacent]));
    }
    private void Enabled_Click(object sender, RoutedEventArgs e)
    {
        if (!Ready || sender is not CheckBox { IsLoaded: true, Visibility: Visibility.Visible, IsEnabled: true, Tag: { } item } checkbox ||
            !PriorityItems.Items.Contains(item)) return;
        ToggleRequested?.Invoke(this, new(item, checkbox.IsChecked == true));
        checkbox.IsChecked = item is ISettingsPriorityItem row && row.Enabled;
    }
}
