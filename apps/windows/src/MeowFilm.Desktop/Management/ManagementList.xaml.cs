using System.Collections.ObjectModel;
using System.Numerics;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Hosting;

namespace MeowFilm.Desktop;

public sealed record ManagementRow(string Id, string Title, string Detail, bool Enabled,
    Action? Edit = null, Action<bool>? Toggle = null, MenuFlyout? Menu = null, bool Failed = false,
    object? Item = null);
public sealed record ManagementColumn(string Header, GridLength Width, double MinWidth = 0,
    double MaxWidth = double.PositiveInfinity, HorizontalAlignment Alignment = HorizontalAlignment.Center);

/// <summary>Virtualized settings rows; native ListView owns drag, auto-scroll and keyboard reordering.</summary>
public sealed partial class ManagementList : UserControl
{
    public TextBox Search => SearchBox;
    public StackPanel Tools => ToolsPanel;
    public Button More => MoreButton;
    public IReadOnlySet<string> Selected => selected;
    public event Action? SelectionChanged;
    public event Action? Delete;
    public event Action<IReadOnlyList<string>>? OrderChanged;
    internal event Action? ColumnsChanged;

    private bool enableRowDrag;
    private bool isPageVisible = true;
    private bool canReorder = true;
    private DataTemplate? rowTemplate;
    private bool? useRoundCheck;
    public bool EnableRowDrag { get => enableRowDrag; set { enableRowDrag = value; UpdateDragAdmission(); } }
    public bool IsPageVisible { get => isPageVisible; set { if (isPageVisible == value) return; isPageVisible = value; UpdateDragAdmission(); } }
    public bool CanReorder { get => canReorder; set { if (canReorder == value) return; canReorder = value; UpdateDragAdmission(); } }
    public DataTemplate? RowTemplate { get => rowTemplate; set { if (ReferenceEquals(rowTemplate, value)) return; rowTemplate = value; ApplyHeaderCheckStyle(); ColumnsChanged?.Invoke(); } }
    public bool? UseRoundCheck
    {
        get => useRoundCheck;
        set
        {
            if (useRoundCheck == value) return;
            useRoundCheck = value;
            ApplyHeaderCheckStyle();
            ColumnsChanged?.Invoke();
        }
    }
    internal bool UsesRoundCheck => useRoundCheck ?? (RowTemplate is null && Header.Visibility != Visibility.Visible);
    public bool ShowToolbar { get => Toolbar.Visibility == Visibility.Visible; set => Toolbar.Visibility = value ? Visibility.Visible : Visibility.Collapsed; }
    public bool ShowBulkActions
    {
        get => FloatingBar.Visibility == Visibility.Visible;
        set { FloatingBar.Visibility = value ? Visibility.Visible : Visibility.Collapsed; Card.Padding = new(8, 8, 8, value ? 76 : 8); Count(); }
    }

    private IReadOnlyList<ManagementColumn> columns = [new("名称", new(1, GridUnitType.Star), Alignment: HorizontalAlignment.Left), new("启用", GridLength.Auto), new("", GridLength.Auto), new("", GridLength.Auto)];
    private readonly HashSet<string> selected = [];
    private readonly ObservableCollection<ManagementRowState> items = [];
    private IReadOnlyList<ManagementRow> rows = [];
    private int total;
    private string[]? draggingOrder;
    private bool narrowViewport;

    public ManagementList()
    {
        InitializeComponent();
        ApplyHeaderCheckStyle();
        List.ItemsSource = items;
        var listVisual = ElementCompositionPreview.GetElementVisual(List);
        var listClip = listVisual.Compositor.CreateRoundedRectangleGeometry();
        listClip.CornerRadius = new Vector2(14);
        listVisual.Clip = listVisual.Compositor.CreateGeometricClip(listClip);
        List.SizeChanged += (_, args) => listClip.Size = new Vector2((float)args.NewSize.Width, (float)args.NewSize.Height);
        Layout.SizeChanged += (_, _) =>
        {
            bool nextNarrow = Layout.ActualWidth > 0 && Layout.ActualWidth < 720;
            if (nextNarrow == narrowViewport) return;
            narrowViewport = nextNarrow;
            if (Header.Visibility == Visibility.Visible) ApplyColumns(Header);
            ColumnsChanged?.Invoke();
        };
        Unloaded += (_, _) =>
        {
            if (IsLoaded) return;
            draggingOrder = null; List.CanDragItems = List.CanReorderItems = false;
        };
        IsEnabledChanged += (_, _) => UpdateDragAdmission();
    }

    private bool CanDragRows => EnableRowDrag && CanReorder && IsPageVisible && IsEnabled && rows.Count == total;

    private void UpdateDragAdmission()
    {
        List.CanDragItems = List.CanReorderItems = CanDragRows;
        if (!CanDragRows) draggingOrder = null;
    }

    private void SelectAll(bool value) { selected.Clear(); if (value) selected.UnionWith(rows.Select(row => row.Id)); Changed(); }

    private void SelectAll_Click(object sender, RoutedEventArgs e) => SelectAll(SelectAllCheck.IsChecked == true);
    private void HeaderAll_Click(object sender, RoutedEventArgs e) => SelectAll(HeaderAll.IsChecked == true);
    private void Inverse_Click(object sender, RoutedEventArgs e) { selected.SymmetricExceptWith(rows.Select(row => row.Id)); Changed(); }
    private void Remove_Click(object sender, RoutedEventArgs e) => Delete?.Invoke();
    private void More_Click(object sender, RoutedEventArgs e) => OpenMenu(MoreButton);

    private void List_DragItemsStarting(object sender, DragItemsStartingEventArgs args)
    {
        if (!CanDragRows) { args.Cancel = true; return; }
        draggingOrder = rows.Select(row => row.Id).ToArray();
    }

    private void List_DragItemsCompleted(ListViewBase sender, DragItemsCompletedEventArgs args)
    {
        var before = draggingOrder; draggingOrder = null;
        if (before is null || !CanDragRows || args.DropResult != Windows.ApplicationModel.DataTransfer.DataPackageOperation.Move) { Fill(); return; }
        var after = items.Select(item => item.Row.Id).ToArray();
        if (!before.SequenceEqual(after)) OrderChanged?.Invoke(after);
    }

    public void SetColumns(IReadOnlyList<ManagementColumn> value)
    {
        if (Header.Visibility == Visibility.Visible && columns.SequenceEqual(value)) return;
        columns = value.ToArray();
        ApplyColumns(Header);
        while (Header.Children.Count > columns.Count + 1) Header.Children.RemoveAt(Header.Children.Count - 1);
        var mutedStyle = DesktopVisual.TryAppStyle("MeowFilm.MutedText");
        for (int index = 0; index < columns.Count; index++)
        {
            TextBlock title;
            if (index + 1 < Header.Children.Count) title = (TextBlock)Header.Children[index + 1];
            else
            {
                title = new TextBlock { VerticalAlignment = VerticalAlignment.Center, TextTrimming = TextTrimming.CharacterEllipsis, Margin = new(6, 0, 6, 0), Style = mutedStyle };
                Grid.SetColumn(title, index + 1); Header.Children.Add(title);
            }
            title.Text = columns[index].Header;
            title.HorizontalAlignment = columns[index].Alignment;
        }
        Header.Visibility = Visibility.Visible;
        ApplyHeaderCheckStyle();
        ColumnsChanged?.Invoke();
    }

    private void ApplyHeaderCheckStyle()
    {
        HeaderAll.Style = DesktopVisual.TryAppStyle(UsesRoundCheck ? "MeowFilm.ManagementCheck.Round" : "MeowFilm.ManagementCheck");
        HeaderAll.Padding = new Thickness(0);
    }

    internal void ApplyColumns(Grid grid) => ApplyColumnDefinitions(grid, columns, 1);

    public void ApplyRowColumns(Grid grid, IReadOnlyList<ManagementColumn> definitions) =>
        ApplyColumnDefinitions(grid, definitions, 0);

    private void ApplyColumnDefinitions(Grid grid, IReadOnlyList<ManagementColumn> definitions, int offset)
    {
        if (offset > 0 && grid.ColumnDefinitions.Count == 0) grid.ColumnDefinitions.Add(new() { Width = new(48) });
        while (grid.ColumnDefinitions.Count > definitions.Count + offset) grid.ColumnDefinitions.RemoveAt(grid.ColumnDefinitions.Count - 1);
        for (int index = 0; index < definitions.Count; index++)
        {
            var column = definitions[index];
            if (grid.ColumnDefinitions.Count <= index + offset) grid.ColumnDefinitions.Add(new());
            var definition = grid.ColumnDefinitions[index + offset];
            if (narrowViewport && column.Width.IsStar)
            {
                definition.Width = column.Width;
                definition.MinWidth = 0;
                definition.MaxWidth = column.MaxWidth;
            }
            else if (narrowViewport && column.Width.IsAbsolute)
            {
                definition.Width = new(1, GridUnitType.Star);
                definition.MinWidth = 0;
                definition.MaxWidth = Math.Min(column.MaxWidth, column.Width.Value);
            }
            else
            {
                definition.Width = column.Width;
                definition.MinWidth = column.MinWidth;
                definition.MaxWidth = column.MaxWidth;
            }
        }
    }

    public void SetRows(IReadOnlyList<ManagementRow> value, int total, IEnumerable<string> validIds, string emptyMessage)
    {
        rows = value; this.total = total; selected.IntersectWith(validIds); EmptyText.Text = emptyMessage;
        EmptyText.Visibility = rows.Count == 0 ? Visibility.Visible : Visibility.Collapsed; Fill(); Count();
    }

    private void Fill()
    {
        draggingOrder = null;
        var ids = rows.Select(row => row.Id).ToHashSet(StringComparer.Ordinal);
        for (int index = items.Count - 1; index >= 0; index--)
            if (!ids.Contains(items[index].Row.Id)) items.RemoveAt(index);
        var retained = items.ToDictionary(item => item.Row.Id, StringComparer.Ordinal);
        for (int index = 0; index < rows.Count; index++)
        {
            var row = rows[index];
            if (retained.TryGetValue(row.Id, out var state))
            {
                if (!ReferenceEquals(items[index], state)) items.Move(items.IndexOf(state), index);
                state.Update(row, selected.Contains(row.Id));
            }
            else items.Insert(index, new(this, row, selected.Contains(row.Id)));
        }
        UpdateDragAdmission();
    }

    private void Count()
    {
        HeaderAll.IsChecked = SelectAllCheck.IsChecked = rows.Count > 0 && rows.All(row => selected.Contains(row.Id));
        SelectAllCheck.Content = $"全选（{selected.Count}/{total}）";
        InverseButton.IsEnabled = rows.Count > 0;
        RemoveButton.IsEnabled = MoreButton.IsEnabled = selected.Count > 0;
    }

    internal void Select(ManagementRowState state, bool value)
    {
        if (value) selected.Add(state.Row.Id); else selected.Remove(state.Row.Id);
        state.SetSelected(value); Count(); SelectionChanged?.Invoke();
    }

    private void Changed()
    {
        foreach (var state in items) state.SetSelected(selected.Contains(state.Row.Id));
        Count(); SelectionChanged?.Invoke();
    }

    public static Button Button(string title, Action action, string styleKey = "MeowFilm.QuietButton")
    {
        var button = new Button { Content = title, Padding = new(12, 8, 12, 8), MinHeight = 36, Margin = new(4, 0, 0, 0), Style = DesktopVisual.TryAppStyle(styleKey) };
        AutomationProperties.SetName(button, title); button.Click += (_, _) => action(); return button;
    }

    public static void OpenMenu(Button button) => (button.ContextFlyout as MenuFlyout)?.ShowAt(button, new FlyoutShowOptions { Placement = FlyoutPlacementMode.Bottom });
}

internal sealed class ManagementRowState(ManagementList owner, ManagementRow row, bool selected)
{
    internal ManagementList Owner => owner;
    internal ManagementRow Row { get; private set; } = row;
    internal bool Selected { get; private set; } = selected;
    internal event Action? RowChanged;
    internal event Action? SelectionChanged;

    internal void Update(ManagementRow value, bool selected)
    {
        var before = Row; Row = value;
        if (before.Title != value.Title || before.Detail != value.Detail ||
            before.Enabled != value.Enabled || before.Failed != value.Failed || !ReferenceEquals(before.Menu, value.Menu) ||
            !ReferenceEquals(before.Item, value.Item))
            RowChanged?.Invoke();
        SetSelected(selected);
    }

    internal void SetSelected(bool value)
    {
        if (Selected == value) return;
        Selected = value; SelectionChanged?.Invoke();
    }

    internal void Select(bool value) => owner.Select(this, value);
}
