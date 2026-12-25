namespace MeowFilm.Capabilities;

// Auto-read presentation is a partial surface so the reader host and its controller
// remain independently composable by the debug and pop-out hosts.
public sealed partial class NovelView
{
    internal string AutoReadToggleLabel => automatic ? "退出自动" : "自动阅读";
}
