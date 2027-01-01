using MeowFilm.Desktop;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.System;

namespace MeowFilm.Capabilities;

public sealed class NovelSourceFieldItem
{
    private readonly NovelSourceDraft draft;
    private NovelSourceField Field { get; }
    public string Label => Field.Label;
    public string AutomationId => "novel.source.field." + Field.Path;
    public Visibility RequiredVisibility => Field.IsRequired ? Visibility.Visible : Visibility.Collapsed;
    public bool IsBool => Field.Kind == NovelSourceFieldKind.Bool;
    public Visibility BoolVisibility => IsBool ? Visibility.Visible : Visibility.Collapsed;
    public Visibility TextVisibility => IsBool ? Visibility.Collapsed : Visibility.Visible;
    public bool IsMultiline => Field.Rows > 1;
    public TextWrapping Wrapping => IsMultiline ? TextWrapping.Wrap : TextWrapping.NoWrap;
    public double InputHeight => Field.Rows > 1 ? Math.Max(76, Field.Rows * 24) : 34;
    public VerticalAlignment ContentAlignment => Field.Rows > 1 ? VerticalAlignment.Top : VerticalAlignment.Center;
    public ScrollBarVisibility ScrollVisibility => Field.Rows > 1 ? ScrollBarVisibility.Auto : ScrollBarVisibility.Hidden;
    public Visibility DividerVisibility { get; }
    public bool? BoolValue
    {
        get => draft.Text(Field) == "true";
        set => draft.Set(Field, value == true ? "true" : "false");
    }
    public string TextValue
    {
        get => draft.Text(Field);
        set => draft.Set(Field, value);
    }

    internal NovelSourceFieldItem(NovelSourceField field, NovelSourceDraft draft, bool last)
    {
        Field = field;
        this.draft = draft;
        DividerVisibility = last ? Visibility.Collapsed : Visibility.Visible;
    }
}

public sealed class NovelSourceTabItem
{
    public string Title { get; }
    public bool? IsSelected { get; set; }
    public NovelSourceFieldItem[] Fields { get; }

    internal NovelSourceTabItem(NovelSourceTab tab, NovelSourceDraft draft, bool selected)
    {
        Title = tab.Title;
        IsSelected = selected;
        Fields = tab.Fields.Select((field, index) => new NovelSourceFieldItem(field, draft, index == tab.Fields.Length - 1)).ToArray();
    }
}

public sealed partial class NovelSourceEditor : UserControl
{
    internal static readonly string[] Protocols = ["legado", "qysg"];
    private static readonly NovelSourceField ContentType = new("bookSourceType", "内容类型", Kind: NovelSourceFieldKind.Number);
    private bool binding;

    internal NovelSourceDraft Draft { get; private set; } = new("legado");

    public NovelSourceEditor()
    {
        InitializeComponent();
        ContentTypeBox.ItemsSource = new[] { "文本", "音频", "图片", "文件" };
    }

    internal void Load(string protocol, string? definition)
    {
        Draft = new(protocol, definition);
        binding = true;
        try
        {
            ContentTypeBox.SelectedIndex = int.TryParse(Draft.Text(ContentType), out int type) && type is >= 0 and < 4 ? type : 0;
            EnabledCheck.IsChecked = Draft.Bool("enabled");
            ExploreCheck.IsChecked = Draft.Bool("enabledExplore");
            SearchCheck.IsChecked = Draft.Bool("enabledSearch");
            CookieJarCheck.IsChecked = Draft.Bool("enabledCookieJar");
        }
        finally { binding = false; }

        IEnumerable<NovelSourceTab> tabs = Draft.Tabs;
        if (Draft.ExtensionFields is { Length: > 0 } extensions)
            tabs = tabs.Append(new("扩展字段", extensions));
        var items = tabs.Select((tab, index) => new NovelSourceTabItem(tab, Draft, index == 0)).ToArray();
        Tabs.ItemsSource = items;
        if (items.Length > 0) ShowFields(items[0]);
        else FieldsList.ItemsSource = Array.Empty<NovelSourceFieldItem>();
    }

    internal void ChangeProtocol(string protocol) => Load(protocol, null);

    internal bool ScrollFieldsToRatio(double ratio)
    {
        FieldsScroller.UpdateLayout();
        double target = Math.Clamp(ratio, 0, 1) * FieldsScroller.ScrollableHeight;
        return FieldsScroller.ChangeView(null, target, null, true);
    }

    private void ContentType_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!binding && ContentTypeBox.SelectedIndex >= 0)
            Draft.Set(ContentType, ContentTypeBox.SelectedIndex.ToString());
    }

    private void BasicCheck_Click(object sender, RoutedEventArgs e)
    {
        if (sender is CheckBox { Tag: string key } check)
            Draft.SetBool(key, check.IsChecked == true);
    }

    private void Tab_Checked(object sender, RoutedEventArgs e)
    {
        if (sender is RadioButton { Tag: NovelSourceTabItem tab }) ShowFields(tab);
    }

    private void ShowFields(NovelSourceTabItem tab)
    {
        if (ReferenceEquals(FieldsList.ItemsSource, tab.Fields)) return;
        FieldsList.ItemsSource = tab.Fields;
        FieldsScroller.ChangeView(null, 0, null, true);
    }

    private void TextField_KeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (sender is not TextBox { AcceptsReturn: true } input || e.Key != VirtualKey.Tab || DesktopVisual.Modifiers != VirtualKeyModifiers.None)
            return;
        int start = input.SelectionStart;
        input.SelectedText = "\t";
        input.SelectionStart = start + 1;
        input.SelectionLength = 0;
        e.Handled = true;
    }
}
