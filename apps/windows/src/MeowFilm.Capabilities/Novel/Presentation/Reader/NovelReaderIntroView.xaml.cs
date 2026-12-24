using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.Foundation;
namespace MeowFilm.Capabilities;
public sealed partial class NovelReaderIntroView : UserControl
{
    private readonly NovelCapability module;
    private NovelBook? displayed;
    private string? displayedLatest;
    private int displayedChapterCount;
    private Point? pressed;
    internal Action? DismissRequested { get; set; }
    internal Action? ControlsRequested { get; set; }
    internal NovelReaderIntroView(NovelCapability module)
    {
        this.module = module;
        InitializeComponent();
    }
    internal void Present(NovelBookSession session)
    {
        var book = session.Book;
        string latest = !string.IsNullOrWhiteSpace(book.LatestChapterTitle) ? book.LatestChapterTitle
            : session.Chapters.LastOrDefault(c => !c.IsVolume)?.Name ?? "";
        if (displayed is null || !displayed.ContentEquals(book) || displayedLatest != latest || displayedChapterCount != session.Chapters.Count)
        {
            displayed = book;
            displayedLatest = latest;
            displayedChapterCount = session.Chapters.Count;
            Cover.DisplayIdentity = book.SourceIdentity;
            Cover.Address = NovelSourceService.BuildCoverAddress(book.InstallationId, book.CoverUrl, book.BookUrl);
            NameText.Text = book.Name;
            AuthorText.Text = book.Author;
            AuthorText.Visibility = book.Author.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
            LatestText.Text = latest.Length > 0 ? $"最新：{latest}" : "";
            LatestText.Visibility = latest.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
            IntroText.Text = book.Intro;
            IntroText.Visibility = book.Intro.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
            SourceText.Text = module.Sources.Sources.FirstOrDefault(s => s.InstallationId == book.InstallationId)?.Name ?? "";
        }
        LoadingRing.IsActive = session.Loading; LoadingRing.Visibility = session.Loading ? Visibility.Visible : Visibility.Collapsed;
    }
    internal void StartReading() => Start();
    private void Start() => module.RunUi(async ct =>
    {
        if (module.Session is not { } session || session.Loading || session.Chapters.Count == 0) return;
        DismissRequested?.Invoke();
        if (module.Route != NovelCapability.ReaderRoute) module.Request(NovelCapability.ReaderRoute);
        await session.ReadAsync(0, token: ct);
    });
    private void Intro_Pressed(object sender, PointerRoutedEventArgs e) { if (DismissRequested is null) pressed = e.GetCurrentPoint(this).Position; }
    private void Intro_Released(object sender, PointerRoutedEventArgs e)
    {
        if (DismissRequested is not null) return;
        if (pressed is { } start)
        {
            var point = e.GetCurrentPoint(this).Position;
            if (point.Y < start.Y - 45) Start();
            else if (Math.Abs(point.Y - start.Y) < 10 && Math.Abs(point.X - start.X) < 10)
                ControlsRequested?.Invoke();
        }
        pressed = null;
    }
}
