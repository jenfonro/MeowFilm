using MeowFilm.Desktop;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
namespace MeowFilm.Capabilities;
public sealed partial class NovelClickAreaEditorView : UserControl
{
    private readonly NovelCapability module;
    private string[] actions;
    private static readonly string[] Values = ["previous", "menu", "next", "none"];
    private static readonly string[] Labels = ["上一页", "菜单", "下一页", "禁用"];
    internal NovelClickAreaEditorView(NovelCapability module)
    {
        this.module = module; actions = module.Library.Appearance.ClickZonesCsv.Split(','); InitializeComponent(); Present();
    }
    private void Present()
    {
        Zones.Children.Clear();
        for (int i = 0; i < 9; i++)
        {
            int index = i;
            var button = new Button { Content = Labels[Array.IndexOf(Values, actions[i])], HorizontalAlignment = HorizontalAlignment.Stretch, VerticalAlignment = VerticalAlignment.Stretch, CornerRadius = new(12), FontWeight = Microsoft.UI.Text.FontWeights.Normal };
            button.Click += (_, _) => { actions[index] = Values[(Array.IndexOf(Values, actions[index]) + 1) % Values.Length]; Save(); Present(); };
            Grid.SetRow(button, i / 3); Grid.SetColumn(button, i % 3); Zones.Children.Add(button);
        }
    }
    private void Save() => module.RunUi(ct => module.Library.SaveAppearanceAsync(module.Library.Appearance with { ClickZonesCsv = string.Join(',', actions) }, ct));
    private void Reset_Click(object sender, RoutedEventArgs e) { actions = new NovelAppearance().ClickZonesCsv.Split(','); Save(); Present(); }
    private void Close_Click(object sender, RoutedEventArgs e) => DesktopModalHost.CloseFor(this, this);
}
