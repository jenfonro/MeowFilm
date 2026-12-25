using System.Collections;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Capabilities;

public sealed partial class CapabilitySidebarSourceList : UserControl
{
    public static readonly DependencyProperty HeaderProperty = DependencyProperty.Register(nameof(Header), typeof(string), typeof(CapabilitySidebarSourceList), new PropertyMetadata(""));
    public static readonly DependencyProperty ManageAutomationNameProperty = DependencyProperty.Register(nameof(ManageAutomationName), typeof(string), typeof(CapabilitySidebarSourceList), new PropertyMetadata(""));
    public static readonly DependencyProperty ImportTextProperty = DependencyProperty.Register(nameof(ImportText), typeof(string), typeof(CapabilitySidebarSourceList), new PropertyMetadata(""));
    public static readonly DependencyProperty ImportAutomationNameProperty = DependencyProperty.Register(nameof(ImportAutomationName), typeof(string), typeof(CapabilitySidebarSourceList), new PropertyMetadata(""));
    public static readonly DependencyProperty ItemsProperty = DependencyProperty.Register(nameof(Items), typeof(IEnumerable), typeof(CapabilitySidebarSourceList), new PropertyMetadata(null));
    public string Header { get => (string)GetValue(HeaderProperty); set => SetValue(HeaderProperty, value); }
    public string ManageAutomationName { get => (string)GetValue(ManageAutomationNameProperty); set => SetValue(ManageAutomationNameProperty, value); }
    public string ImportText { get => (string)GetValue(ImportTextProperty); set => SetValue(ImportTextProperty, value); }
    public string ImportAutomationName { get => (string)GetValue(ImportAutomationNameProperty); set => SetValue(ImportAutomationNameProperty, value); }
    public IEnumerable? Items { get => (IEnumerable?)GetValue(ItemsProperty); set => SetValue(ItemsProperty, value); }
    public event RoutedEventHandler? ManageRequested;
    public event EventHandler<CapabilitySidebarSourceItemEventArgs>? SourceInvoked;
    public event RoutedEventHandler? ImportRequested;

    public CapabilitySidebarSourceList() => InitializeComponent();
    private void Manage_Click(object sender, RoutedEventArgs e) => ManageRequested?.Invoke(this, e);
    private void Import_Click(object sender, RoutedEventArgs e) => ImportRequested?.Invoke(this, e);
    private void Source_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.DataContext is CapabilitySidebarSourceItem item)
            SourceInvoked?.Invoke(this, new(item));
    }
}

public sealed class CapabilitySidebarSourceItem(string name, bool canExplore, Visibility selectedVisibility)
{
    public string Name { get; } = name;
    public bool CanExplore { get; } = canExplore;
    public Visibility SelectedVisibility { get; } = selectedVisibility;
}

public sealed class CapabilitySidebarSourceItemEventArgs(CapabilitySidebarSourceItem item) : EventArgs
{
    public CapabilitySidebarSourceItem Item { get; } = item;
}
