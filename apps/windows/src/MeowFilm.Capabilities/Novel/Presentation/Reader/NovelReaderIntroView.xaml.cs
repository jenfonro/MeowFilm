using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using MeowFilm.Desktop;
using Windows.Foundation;
using Windows.UI.ViewManagement;

namespace MeowFilm.Capabilities;

public sealed partial class NovelReaderIntroView : UserControl
{
    private readonly NovelCapability module;
    private readonly bool isModalCard;
    private NovelBookSession? boundSession;
    private NovelBook? displayed;
    private string? displayedLatest;
    private string[] displayedTags = [];
    private string[] displayedCoverCandidates = [];
    private int displayedChapterCount;
    private bool subscribedLibrary;
    private bool detached;
    private Point? pressed;

    internal Action? DismissRequested { get; set; }
    internal Action? ControlsRequested { get; set; }

    internal NovelReaderIntroView(NovelCapability module, bool isModalCard = false)
    {
        this.module = module;
        this.isModalCard = isModalCard;
        InitializeComponent();
        ConfigureChrome();
        Loaded += OnLoaded;
        Unloaded += OnUnloaded;
    }

    private void ConfigureChrome()
    {
        if (isModalCard)
        {
            CardBorder.Width = 500;
            CardBorder.CornerRadius = new CornerRadius(28);
            CardBorder.Padding = new Thickness(24, 28, 24, 24);
            CardBorder.BorderThickness = new Thickness(1);
            CardBorder.Translation = new System.Numerics.Vector3(0, 0, 28);
            CardBorder.Shadow = new ThemeShadow();
            ContentPaddingGrid.Padding = new Thickness(4, 16, 4, 8);
            ContentPaddingGrid.MinHeight = 0;
            StartReadPillButton.Visibility = Visibility.Collapsed;
            CloseButton.Visibility = Visibility.Visible;
        }
        else
        {
            CardBorder.Width = double.NaN;
            CardBorder.CornerRadius = new CornerRadius(0);
            CardBorder.Padding = new Thickness(0);
            CardBorder.BorderThickness = new Thickness(0);
            CardBorder.Background = DesktopVisual.TransparentBrush;
            CardBorder.Shadow = null;
            ContentPaddingGrid.Padding = new Thickness(28, 48, 28, 32);
            ContentPaddingGrid.MinHeight = IntroScroll.ActualHeight;
            StartReadPillButton.Visibility = Visibility.Visible;
            CloseButton.Visibility = Visibility.Collapsed;
        }
    }

    private void IntroScroll_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        if (!isModalCard)
            ContentPaddingGrid.MinHeight = IntroScroll.ActualHeight;
    }

    internal void Detach()
    {
        detached = true;
        if (subscribedLibrary)
        {
            module.Library.Changed -= OnLibraryChanged;
            subscribedLibrary = false;
        }
        if (boundSession is not null)
        {
            boundSession.Changed -= OnSessionChanged;
            boundSession = null;
        }
    }

    private void OnLoaded(object sender, RoutedEventArgs e)
    {
        if (detached) return;
        if (!subscribedLibrary)
        {
            module.Library.Changed += OnLibraryChanged;
            subscribedLibrary = true;
        }
        if (boundSession is not null)
        {
            boundSession.Changed -= OnSessionChanged;
            boundSession.Changed += OnSessionChanged;
            Present(boundSession);
        }
        else if (module.Session is { } current)
        {
            Present(current);
        }
    }

    private void OnUnloaded(object sender, RoutedEventArgs e)
    {
        if (IsLoaded) return;
        if (subscribedLibrary)
        {
            module.Library.Changed -= OnLibraryChanged;
            subscribedLibrary = false;
        }
        if (boundSession is not null)
        {
            boundSession.Changed -= OnSessionChanged;
        }
    }

    private void OnLibraryChanged(object? sender, EventArgs e)
    {
        if (detached) return;
        void Apply()
        {
            if (detached || !IsLoaded) return;
            if (boundSession is not null) Present(boundSession);
            else ApplyTheme();
        }
        if (DispatcherQueue.HasThreadAccess) Apply();
        else _ = DispatcherQueue.TryEnqueue(Apply);
    }

    private void OnSessionChanged(object? sender, EventArgs e)
    {
        if (detached) return;
        void Apply()
        {
            if (detached || !IsLoaded) return;
            if (ReferenceEquals(sender, boundSession)) Present(boundSession!);
        }
        if (DispatcherQueue.HasThreadAccess) Apply();
        else _ = DispatcherQueue.TryEnqueue(Apply);
    }

    internal void Present(NovelBookSession session)
    {
        if (detached) return;
        if (!ReferenceEquals(boundSession, session))
        {
            if (boundSession is not null) boundSession.Changed -= OnSessionChanged;
            boundSession = session;
            if (IsLoaded) boundSession.Changed += OnSessionChanged;
        }

        var book = session.Book;
        string latest = !string.IsNullOrWhiteSpace(book.LatestChapterTitle)
            ? book.LatestChapterTitle
            : session.Chapters.LastOrDefault(c => !c.IsVolume)?.Name ?? "";
        string[] tags = book.ExtractTags();

        var coverCandidates = new[] { book, session.OpenRequest.FallbackCoverBook }
            .OfType<NovelBook>()
            .Select(candidate => NovelSourceService.BuildCoverAddress(candidate.InstallationId, candidate.Revision, candidate.CoverUrl, candidate.BookUrl))
            .Where(address => address.Length > 0).Distinct(StringComparer.Ordinal).ToArray();
        bool contentChanged = displayed is null
            || !displayed.ContentEquals(book)
            || !displayedCoverCandidates.SequenceEqual(coverCandidates, StringComparer.Ordinal)
            || displayedLatest != latest
            || displayedChapterCount != session.Chapters.Count
            || !displayedTags.SequenceEqual(tags, StringComparer.Ordinal);

        if (contentChanged)
        {
            displayed = book;
            displayedCoverCandidates = coverCandidates;
            displayedLatest = latest;
            displayedTags = tags;
            displayedChapterCount = session.Chapters.Count;
            Cover.DisplayIdentity = book.SourceIdentity;
            Cover.Address = NovelSourceService.BuildCoverAddress(book.InstallationId, book.Revision, book.CoverUrl, book.BookUrl);
            Cover.PosterCandidates = coverCandidates;
            NameText.Text = book.Name;
            AuthorText.Text = string.IsNullOrWhiteSpace(book.Author) ? "未知作者" : book.Author;
            LatestText.Text = latest;
            LatestText.Visibility = latest.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
            RenderTags(tags);
        }

        bool isLoading = session.Loading;
        string intro = book.Intro;
        if (string.IsNullOrWhiteSpace(intro) && !isLoading)
        {
            IntroText.Text = "暂无简介";
            IntroText.Visibility = Visibility.Visible;
        }
        else if (string.IsNullOrWhiteSpace(intro))
        {
            IntroText.Text = "";
            IntroText.Visibility = Visibility.Collapsed;
        }
        else
        {
            IntroText.Text = intro;
            IntroText.Visibility = Visibility.Visible;
        }


        bool onShelf = session.Entry.OnShelf;
        ShelfPillButton.Content = onShelf ? "移出书架" : "加入书架";
        AutomationProperties.SetName(ShelfPillButton, onShelf ? "移出书架" : "加入书架");
        ShelfPillButton.IsEnabled = !isLoading;

        if (!isModalCard)
        {
            bool canRetry = !isLoading && session.Chapters.Count == 0 && session.LoadError is not null;
            StartReadPillButton.Content = canRetry ? "重新加载" : "开始阅读";
            AutomationProperties.SetName(StartReadPillButton, canRetry ? "重新加载" : "开始阅读");
            DesktopButton.SetIsBusy(StartReadPillButton, isLoading);
            StartReadPillButton.IsEnabled = !isLoading;
        }

        ApplyTheme();
    }

    private void RenderTags(string[] tags)
    {
        TagsPanel.Children.Clear();
        if (tags.Length == 0)
        {
            TagsPanel.Visibility = Visibility.Collapsed;
            return;
        }
        var value = module.Library.ReadingAppearance;
        var cellBrush = new SolidColorBrush(NovelTextStyle.PanelCellColor(value));
        var fgBrush = new SolidColorBrush(NovelTextStyle.PanelMutedForeground(value));
        foreach (string tag in tags)
        {
            var pill = new Border
            {
                Height = 27,
                CornerRadius = new CornerRadius(13.5),
                Padding = new Thickness(12, 0, 12, 0),
                Margin = new Thickness(4, 3, 4, 3),
                Background = cellBrush,
                Child = new TextBlock
                {
                    Text = tag,
                    FontSize = 12,
                    FontWeight = Microsoft.UI.Text.FontWeights.Normal,
                    Foreground = fgBrush,
                    VerticalAlignment = VerticalAlignment.Center
                }
            };
            TagsPanel.Children.Add(pill);
        }
        TagsPanel.Visibility = Visibility.Visible;
    }

    private void ApplyTheme()
    {
        var value = module.Library.ReadingAppearance;
        bool highContrast = DesktopTheme.GetIsHighContrast(this);
        bool dark = !highContrast && NovelTextStyle.IsDark(value);

        var fgColor = highContrast ? SystemAppearance.GetElementColor(UIElementType.WindowText) : NovelTextStyle.PanelForeground(value);
        var mutedColor = highContrast ? fgColor : NovelTextStyle.PanelMutedForeground(value);
        var cellColor = highContrast ? SystemAppearance.GetElementColor(UIElementType.ButtonFace) : NovelTextStyle.PanelCellColor(value);
        var borderColor = highContrast ? fgColor : NovelTextStyle.PanelBorderColor(value);
        var fgBrush = new SolidColorBrush(fgColor);
        var mutedBrush = new SolidColorBrush(mutedColor);
        var cellBrush = new SolidColorBrush(cellColor);

        RequestedTheme = highContrast ? ElementTheme.Default : dark ? ElementTheme.Dark : ElementTheme.Light;

        if (isModalCard)
        {
            var popupColor = highContrast ? SystemAppearance.GetElementColor(UIElementType.Window) : NovelTextStyle.PanelColor(value);
            CardBorder.Background = new SolidColorBrush(popupColor);
            CardBorder.BorderBrush = new SolidColorBrush(borderColor);
            CloseButton.Background = cellBrush;
            CloseButton.Foreground = fgBrush;
        }
        else
        {
            CardBorder.Background = DesktopVisual.TransparentBrush;
            CardBorder.BorderBrush = null;
        }

        NameText.Foreground = fgBrush;
        AuthorText.Foreground = mutedBrush;
        LatestText.Foreground = mutedBrush;
        IntroText.Foreground = fgBrush;

        foreach (var child in TagsPanel.Children)
        {
            if (child is Border pill)
            {
                pill.Background = cellBrush;
                if (pill.Child is TextBlock tb) tb.Foreground = mutedBrush;
            }
        }

        bool onShelf = boundSession?.Entry.OnShelf == true;
        var darkInk = dark
            ? Windows.UI.Color.FromArgb(255, 0xD8, 0xDC, 0xE2)
            : Windows.UI.Color.FromArgb(255, 0x26, 0x22, 0x1B);
        var darkInkFg = dark
            ? Windows.UI.Color.FromArgb(255, 0x17, 0x19, 0x1A)
            : Windows.UI.Color.FromArgb(255, 0xFF, 0xF7, 0xE7);

        if (onShelf)
        {
            ShelfPillButton.Background = new SolidColorBrush(NovelTextStyle.DangerSoftColor(value));
            ShelfPillButton.Foreground = new SolidColorBrush(NovelTextStyle.DangerColor);
        }
        else if (isModalCard)
        {
            ShelfPillButton.Background = new SolidColorBrush(darkInk);
            ShelfPillButton.Foreground = new SolidColorBrush(darkInkFg);
        }
        else
        {
            ShelfPillButton.Background = cellBrush;
            ShelfPillButton.Foreground = fgBrush;
        }

        if (!isModalCard)
        {
            StartReadPillButton.Background = new SolidColorBrush(darkInk);
            StartReadPillButton.Foreground = new SolidColorBrush(darkInkFg);
        }
    }

    internal void StartReading() => Start();

    private void Start() => module.RunUi(async ct =>
    {
        if (module.Session is not { } session || session.Loading || session.Chapters.Count == 0) return;
        DismissRequested?.Invoke();
        if (module.Route != NovelCapability.ReaderRoute) module.Request(NovelCapability.ReaderRoute);
        await session.ReadAsync(0, token: ct);
    });

    private void ShelfPill_Click(object sender, RoutedEventArgs e)
    {
        if (boundSession is not { } session || session.Loading) return;
        module.RunUi(ct => session.ShelfAsync(ct));
    }

    private void StartReadPill_Click(object sender, RoutedEventArgs e)
    {
        if (boundSession is not { } session || session.Loading) return;
        if (session.Chapters.Count == 0 && session.LoadError is not null)
        {
            module.BeginInitialOpen(session);
            return;
        }
        Start();
    }

    private void Close_Click(object sender, RoutedEventArgs e)
    {
        if (DismissRequested is { } dismiss) dismiss();
        else DesktopModalHost.CloseFor(this, this);
    }

    private void Intro_Pressed(object sender, PointerRoutedEventArgs e)
    {
        if (!isModalCard && DismissRequested is null)
            pressed = e.GetCurrentPoint(this).Position;
    }

    private void Intro_Released(object sender, PointerRoutedEventArgs e)
    {
        if (isModalCard || DismissRequested is not null) return;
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
