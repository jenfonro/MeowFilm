using System.Numerics;
using MeowFilm.Core.Debug;
using Microsoft.UI.Composition;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Hosting;
using Microsoft.UI.Xaml.Media;
using Windows.Foundation;
using Windows.UI;

namespace MeowFilm.Desktop.Artwork;

/// <summary>The owning App explicitly supplies its loader; no default singleton or URL fetcher.</summary>
public static class ArtworkScope
{
    public static readonly DependencyProperty LoaderProperty = DependencyProperty.RegisterAttached("Loader",
        typeof(ArtworkService), typeof(ArtworkScope), new PropertyMetadata(null));

    public static ArtworkService? GetLoader(DependencyObject view)
    {
        for (DependencyObject? current = view; current is not null; current = VisualTreeHelper.GetParent(current))
            if (current.ReadLocalValue(LoaderProperty) != DependencyProperty.UnsetValue)
                return current.GetValue(LoaderProperty) as ArtworkService;
        return null;
    }

    public static void SetLoader(DependencyObject view, ArtworkService? value) =>
        view.SetValue(LoaderProperty, value);
}

public sealed class ArtworkImage : Grid, IDebugImageVisual
{
    public static readonly DependencyProperty LoaderProperty = DependencyProperty.Register(nameof(Loader), typeof(ArtworkService),
        typeof(ArtworkImage), new PropertyMetadata(null, (value, _) => ((ArtworkImage)value).ScopeChanged()));
    public static readonly DependencyProperty AddressProperty = DependencyProperty.Register(nameof(Address), typeof(string),
        typeof(ArtworkImage), new PropertyMetadata("", (value, _) => ((ArtworkImage)value).Restart()));
    public static readonly DependencyProperty DisplayIdentityProperty = DependencyProperty.Register(nameof(DisplayIdentity), typeof(string),
        typeof(ArtworkImage), new PropertyMetadata("", (value, _) => ((ArtworkImage)value).Restart()));
    public static readonly DependencyProperty ResourceSlotProperty = DependencyProperty.Register(nameof(ResourceSlot), typeof(string),
        typeof(ArtworkImage), new PropertyMetadata("cover", (value, _) => ((ArtworkImage)value).Restart()));
    public static readonly DependencyProperty StretchProperty = DependencyProperty.Register(nameof(Stretch), typeof(Stretch),
        typeof(ArtworkImage), new PropertyMetadata(Stretch.UniformToFill, (value, _) => ((ArtworkImage)value).UpdateSurfaceStretch()));
    public static readonly DependencyProperty ShowRetryProperty = DependencyProperty.Register(nameof(ShowRetry), typeof(bool),
        typeof(ArtworkImage), new PropertyMetadata(true, (value, _) => ((ArtworkImage)value).UpdateRetryVisibility()));
    public static readonly DependencyProperty HasImageProperty = DependencyProperty.Register(nameof(HasImage), typeof(bool),
        typeof(ArtworkImage), new PropertyMetadata(false));
    public static readonly DependencyProperty AspectRatioProperty = DependencyProperty.Register(nameof(AspectRatio), typeof(double),
        typeof(ArtworkImage), new PropertyMetadata(0d));
    public static readonly DependencyProperty RawPaletteBrushProperty = DependencyProperty.Register(nameof(RawPaletteBrush), typeof(Brush),
        typeof(ArtworkImage), new PropertyMetadata(null));
    public static readonly DependencyProperty PaletteBrushProperty = DependencyProperty.Register(nameof(PaletteBrush), typeof(Brush),
        typeof(ArtworkImage), new PropertyMetadata(null));
    public static readonly DependencyProperty TopPaletteBrushProperty = DependencyProperty.Register(nameof(TopPaletteBrush), typeof(Brush),
        typeof(ArtworkImage), new PropertyMetadata(null));
    public static readonly DependencyProperty HasTopPaletteProperty = DependencyProperty.Register(nameof(HasTopPalette), typeof(bool),
        typeof(ArtworkImage), new PropertyMetadata(false));

    public ArtworkService? Loader { get => (ArtworkService?)GetValue(LoaderProperty); set => SetValue(LoaderProperty, value); }
    public string Address { get => (string)GetValue(AddressProperty); set => SetValue(AddressProperty, value); }
    /// <summary>Only a consumer with a stable display identity retains successful pixels during a resource change.</summary>
    public string DisplayIdentity { get => (string)GetValue(DisplayIdentityProperty); set => SetValue(DisplayIdentityProperty, value); }
    public string ResourceSlot { get => (string)GetValue(ResourceSlotProperty); set => SetValue(ResourceSlotProperty, value); }
    public Stretch Stretch { get => (Stretch)GetValue(StretchProperty); set => SetValue(StretchProperty, value); }
    public bool ShowRetry { get => (bool)GetValue(ShowRetryProperty); set => SetValue(ShowRetryProperty, value); }
    public bool HasImage => (bool)GetValue(HasImageProperty);
    public double AspectRatio => (double)GetValue(AspectRatioProperty);
    public Brush RawPaletteBrush => (Brush)GetValue(RawPaletteBrushProperty);
    public Brush PaletteBrush => (Brush)GetValue(PaletteBrushProperty);
    public Brush TopPaletteBrush => (Brush)GetValue(TopPaletteBrushProperty);
    public bool HasTopPalette => (bool)GetValue(HasTopPaletteProperty);

    private readonly Border surfaceHost = new() { IsHitTestVisible = false };
    private Button? retry;
    [ThreadStatic] private static Brush? sharedFallback;
    private static Brush FallbackBrush => sharedFallback ??= new SolidColorBrush(Color.FromArgb(255, 105, 105, 105));
    private static Brush TransparentBrush => DesktopVisual.TransparentBrush;

    private SpriteVisual? spriteVisual;
    private CompositionSurfaceBrush? surfaceBrush;
    private Compositor? registeredCompositor;
    private IArtworkLease? lease;
    private ArtworkService? loader;
    private ArtworkItemsScope.Binding? itemsBinding;
    private readonly RectangleGeometry boundsClip = new();
    private readonly DesktopViewport viewport;
    private string displayedIdentity = "";
    private CancellationTokenSource? request;
    private Task? requestTask;
    private PresentationLease? presentation;
    private bool loaded, attempted, canRetry, nativeRecycled;
    private string debugState = "idle";
    private string? lastErrorCode;
    internal static event EventHandler? DebugStateChanged;

    private void SetDebugState(string value)
    {
        if (string.Equals(debugState, value, StringComparison.Ordinal)) return;
        debugState = value;
        DebugStateChanged?.Invoke(this, EventArgs.Empty);
    }

    public ArtworkImage()
    {
        Background = TransparentBrush;
        Clip = boundsClip;
        var fallback = FallbackBrush;
        SetValue(RawPaletteBrushProperty, fallback);
        SetValue(PaletteBrushProperty, fallback);
        SetValue(TopPaletteBrushProperty, fallback);
        Children.Add(surfaceHost);
        viewport = new DesktopViewport(this, UpdateVisibility, active: false);
        Loaded += (_, _) => MountOrRebind();
        Unloaded += (_, _) =>
        {
            if (IsLoaded) { MountOrRebind(); return; }
            loaded = false;
            itemsBinding?.Recycle();
            viewport.Reset(active: false);
            UnregisterDeviceLost();
            var prior = presentation; presentation = null; prior?.Dispose();
            Retire();
            ReleaseVisuals();
            ReplaceItemsBinding(null);
        };
        DataContextChanged += (_, _) =>
        {
            if (!loaded || itemsBinding?.Current != false) return;
            RefreshItemsBinding();
            UpdateVisibility();
        };
        SizeChanged += (_, _) =>
        {
            boundsClip.Rect = new Rect(0, 0, ActualWidth, ActualHeight);
            if (spriteVisual is not null)
            {
                spriteVisual.Size = new Vector2((float)ActualWidth, (float)ActualHeight);
                RefreshMipLevelSurface();
            }
        };
    }

    private bool WantsViewport => !nativeRecycled && loaded && !string.IsNullOrWhiteSpace(Address);

    internal ArtworkService? ResolveLoader() => Loader ?? ArtworkScope.GetLoader(this);

    private void RegisterDeviceLost()
    {
        var compositor = ElementCompositionPreview.GetElementVisual(surfaceHost).Compositor;
        if (ReferenceEquals(registeredCompositor, compositor)) return;
        UnregisterDeviceLost();
        registeredCompositor = compositor;
        CompositionGraphicsHost.RegisterMounted(compositor, this);
    }

    private void UnregisterDeviceLost()
    {
        if (registeredCompositor is null) return;
        CompositionGraphicsHost.UnregisterMounted(registeredCompositor, this);
        registeredCompositor = null;
    }

    private void ReplaceItemsBinding(ArtworkItemsScope.Binding? next)
    {
        if (ReferenceEquals(itemsBinding, next)) return;
        itemsBinding?.Detach();
        itemsBinding = next;
    }

    private void MountOrRebind()
    {
        loaded = true;
        nativeRecycled = false;
        RegisterDeviceLost();
        var currentLoader = ResolveLoader();
        if (itemsBinding is not { Current: true }) ReplaceItemsBinding(ArtworkItemsScope.Find(this));
        if (!ReferenceEquals(loader, currentLoader))
        {
            loader = currentLoader;
            viewport.Reset(active: false);
            Retire();
        }
        UpdateVisibility();
    }

    protected override AutomationPeer OnCreateAutomationPeer() => new FrameworkElementAutomationPeer(this);

    /// <summary>Prepare an imminent surface on the UI thread; its owner releases the lease when that presentation retires.</summary>
    public async Task<IDisposable> PrepareForPresentationAsync(CancellationToken cancellationToken = default)
    {
        if (!DispatcherQueue.HasThreadAccess) throw new InvalidOperationException("Artwork preparation requires its UI thread.");
        cancellationToken.ThrowIfCancellationRequested();
        ScopeChanged();
        var prior = presentation;
        var current = new PresentationLease(this);
        presentation = current;
        prior?.Dispose();
        try
        {
            UpdateVisibility();
            if (requestTask is { } pending)
                await pending.WaitAsync(cancellationToken);
            cancellationToken.ThrowIfCancellationRequested();
            if (!ReferenceEquals(presentation, current)) throw new OperationCanceledException();
            return current;
        }
        catch { current.Dispose(); throw; }
    }

    private sealed class PresentationLease(ArtworkImage image) : IDisposable
    {
        private ArtworkImage? owner = image;
        public void Dispose()
        {
            var prior = owner;
            owner = null;
            if (prior is null || !ReferenceEquals(prior.presentation, this)) return;
            prior.presentation = null;
            if (!prior.viewport.Admitted)
            {
                prior.viewport.Reset(prior.WantsViewport);
                prior.Retire();
            }
            prior.UpdateVisibility();
        }
    }

    private bool HasDemand() => presentation is not null || (loaded && viewport.Admitted && viewport.IsVisible);

    internal void ScopeChanged()
    {
        var current = ResolveLoader();
        if (ReferenceEquals(loader, current)) return;
        loader = current;
        if (loaded) ReplaceItemsBinding(ArtworkItemsScope.Find(this));
        viewport.Reset(WantsViewport);
        Retire();
        UpdateVisibility();
    }

    internal void Restart()
    {
        RefreshItemsBinding();
        bool matches = itemsBinding?.MatchesResource(Address, DisplayIdentity, ResourceSlot) != false;
        bool retain = lease is not null && (matches
            ? DisplayIdentity.Length > 0 && displayedIdentity == DisplayIdentity && Address.Length > 0
            : itemsBinding?.RetainsIdentity(displayedIdentity, ResourceSlot) == true);
        viewport.Reset(WantsViewport);
        Retire(retain);
        UpdateVisibility();
    }

    internal void NativeItemChanged(bool recycled)
    {
        nativeRecycled = recycled;
        if (recycled)
        {
            itemsBinding?.Recycle();
            viewport.Reset(active: false);
            Retire();
            return;
        }
        RefreshItemsBinding();
        UpdateVisibility();
    }

    private void RefreshItemsBinding()
    {
        if (!loaded || itemsBinding?.Current != false) return;
        var prior = itemsBinding;
        var current = ArtworkItemsScope.Find(this);
        bool retainImage = lease is not null && current is not null && prior.SameItem(current) &&
            current.RetainsIdentity(displayedIdentity, ResourceSlot);
        prior.Recycle();
        Retire(retainImage);
        ReplaceItemsBinding(current);
    }

    private void Retire(bool retainImage = false)
    {
        var priorRequest = request;
        request = null;
        requestTask = null;
        attempted = canRetry = false;
        lastErrorCode = null;
        var priorLease = retainImage ? null : lease;
        if (!retainImage)
        {
            lease = null;
            displayedIdentity = "";
            SetDebugState("idle");
            var fallback = FallbackBrush;
            if (surfaceBrush is not null) surfaceBrush.Surface = null;
            SetValue(HasImageProperty, false);
            SetValue(AspectRatioProperty, 0d);
            SetValue(RawPaletteBrushProperty, fallback);
            SetValue(PaletteBrushProperty, fallback);
            SetValue(TopPaletteBrushProperty, fallback);
            SetValue(HasTopPaletteProperty, false);
        }
        else if (lease is not null)
        {
            SetDebugState("loaded");
        }
        ClearValue(AutomationProperties.HelpTextProperty);
        UpdateRetryVisibility();
        priorLease?.Dispose();
        priorRequest?.Cancel();
    }

    private void UpdateVisibility()
    {
        if (nativeRecycled) return;
        if (!loaded && IsLoaded)
        {
            loaded = true;
            RegisterDeviceLost();
            ReplaceItemsBinding(ArtworkItemsScope.Find(this));
            loader ??= ResolveLoader();
        }
        RefreshItemsBinding();
        viewport.Sync(WantsViewport);
        if (!HasDemand())
        {
            // Keep mounted lease/image across hiding and scrolling; only cancel local wait.
            if (request is not null)
            {
                var priorRequest = request;
                request = null;
                requestTask = null;
                attempted = false;
                if (lease is null) SetDebugState("idle");
                priorRequest.Cancel();
            }
            return;
        }
        if (attempted || string.IsNullOrWhiteSpace(Address) || loader is not { } currentLoaderOwner ||
            itemsBinding?.MatchesResource(Address, DisplayIdentity, ResourceSlot) == false)
            return;

        string address = Address;
        if (currentLoaderOwner.TryAcquireCached(address) is { } cachedLease)
        {
            attempted = true;
            Present(cachedLease);
            return;
        }

        attempted = true;
        lastErrorCode = null;
        if (lease is null) SetDebugState("loading");
        var current = new CancellationTokenSource();
        request = current;
        var work = ReadAsync();
        if (ReferenceEquals(request, current)) requestTask = work;

        async Task ReadAsync()
        {
            IArtworkLease? acquired = null;
            try
            {
                acquired = itemsBinding is { } binding
                    ? await binding.AcquireAsync(currentLoaderOwner, address, DisplayIdentity, ResourceSlot, current.Token)
                    : await currentLoaderOwner.AcquireAsync(address, current.Token);
                if (!ReferenceEquals(request, current) || current.IsCancellationRequested || !HasDemand()) return;
                Present(acquired);
                acquired = null;
            }
            catch (OperationCanceledException)
            {
                if (ReferenceEquals(request, current) && lease is null) SetDebugState("idle");
            }
            catch (Exception error)
            {
                if (ReferenceEquals(request, current) && !current.IsCancellationRequested && HasDemand())
                {
                    SetDebugState("failed");
                    lastErrorCode = (error as ArtworkException)?.Code ?? error.GetType().Name;
                    string message;
                    (canRetry, message) = (error as ArtworkException)?.Code switch
                    {
                        "ARTWORK_FORMAT" => (false, "图片格式不支持或已损坏"),
                        "ARTWORK_LIMIT" => (false, "图片超出资源限制"),
                        "ARTWORK_ADDRESS" => (false, "图片地址不可用"),
                        "ARTWORK_REDIRECT" => (false, "图片重定向不可用"),
                        "ARTWORK_DENIED" => (false, "图片访问被拒绝"),
                        "ARTWORK_CLOSED" => (false, "图片服务已关闭"),
                        "ARTWORK_NETWORK" => (true, "图片网络加载失败"),
                        "ARTWORK_TIMEOUT" => (true, "图片加载超时"),
                        _ => (true, "图片加载失败")
                    };
                    AutomationProperties.SetHelpText(this, message);
                    UpdateRetryVisibility();
                }
            }
            finally
            {
                acquired?.Dispose();
                if (ReferenceEquals(request, current))
                {
                    request = null;
                    requestTask = null;
                }
                current.Dispose();
            }
        }
    }

    private void Present(IArtworkLease acquired)
    {
        var visual = ElementCompositionPreview.GetElementVisual(surfaceHost);
        var compositor = visual.Compositor;
        var levelSurface = acquired.Image.GetMipLevelSurface(
            compositor,
            DispatcherQueue,
            ActualWidth,
            ActualHeight,
            XamlRoot?.RasterizationScale ?? 1d);

        if (surfaceBrush is null)
        {
            surfaceBrush = compositor.CreateSurfaceBrush(levelSurface);
            surfaceBrush.BitmapInterpolationMode = CompositionBitmapInterpolationMode.Linear;
            UpdateSurfaceStretch();
        }
        else
        {
            surfaceBrush.Surface = levelSurface;
        }

        if (spriteVisual is null)
        {
            spriteVisual = compositor.CreateSpriteVisual();
            spriteVisual.Brush = surfaceBrush;
            spriteVisual.Size = new Vector2((float)ActualWidth, (float)ActualHeight);
            ElementCompositionPreview.SetElementChildVisual(surfaceHost, spriteVisual);
        }

        var palettes = acquired.Image.Palettes;
        var prior = lease;
        lease = acquired;
        displayedIdentity = DisplayIdentity;
        SetDebugState("loaded");
        lastErrorCode = null;
        SetValue(HasImageProperty, true);
        prior?.Dispose();
        SetValue(AspectRatioProperty, (double)lease.Image.PixelWidth / lease.Image.PixelHeight);
        var brushes = lease.Image.GetPaletteBrushes(DispatcherQueue);
        SetValue(RawPaletteBrushProperty, brushes.Raw);
        SetValue(PaletteBrushProperty, brushes.Palette);
        SetValue(TopPaletteBrushProperty, brushes.Top);
        SetValue(HasTopPaletteProperty, palettes.HasTopPalette);
    }

    private void RefreshMipLevelSurface()
    {
        if (lease is null || surfaceBrush is null || spriteVisual is null) return;
        var next = lease.Image.GetMipLevelSurface(
            spriteVisual.Compositor,
            DispatcherQueue,
            ActualWidth,
            ActualHeight,
            XamlRoot?.RasterizationScale ?? 1d);
        if (!ReferenceEquals(surfaceBrush.Surface, next))
            surfaceBrush.Surface = next;
    }

    private void UpdateSurfaceStretch()
    {
        if (surfaceBrush is null) return;
        surfaceBrush.Stretch = Stretch switch
        {
            Stretch.None => CompositionStretch.None,
            Stretch.Fill => CompositionStretch.Fill,
            Stretch.Uniform => CompositionStretch.Uniform,
            _ => CompositionStretch.UniformToFill
        };
    }

    private void ReleaseVisuals()
    {
        if (spriteVisual is not null)
        {
            ElementCompositionPreview.SetElementChildVisual(surfaceHost, null);
            spriteVisual.Dispose();
            spriteVisual = null;
        }
        surfaceBrush?.Dispose();
        surfaceBrush = null;
    }

    public DebugImageSnapshot DescribeDebugImage()
    {
        bool hasImage = HasImage;
        int pixelWidth = lease?.Image.PixelWidth ?? 0;
        int pixelHeight = lease?.Image.PixelHeight ?? 0;
        string state = debugState;
        if (hasImage && pixelWidth > 0 && pixelHeight > 0 && state == "idle")
            state = "loaded";
        else if (request is not null && !hasImage && state == "idle")
            state = "loading";
        return new DebugImageSnapshot(
            State: state,
            Address: Address ?? "",
            Slot: string.IsNullOrWhiteSpace(ResourceSlot) ? null : ResourceSlot,
            Admitted: viewport.Admitted,
            HasSource: hasImage,
            PixelWidth: pixelWidth,
            PixelHeight: pixelHeight,
            CanRetry: canRetry,
            ErrorCode: lastErrorCode);
    }

    private void UpdateRetryVisibility()
    {
        bool show = canRetry && ShowRetry;
        if (!show)
        {
            if (retry is not null) retry.Visibility = Visibility.Collapsed;
            return;
        }
        if (retry is null)
        {
            retry = new Button
            {
                Content = "重试",
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
                Padding = new Thickness(4),
                FontWeight = Microsoft.UI.Text.FontWeights.Normal
            };
            if (Application.Current?.Resources.TryGetValue("MeowFilm.Font.Size.Caption", out var fontSize) == true && fontSize is double size)
                retry.FontSize = size;
            AutomationProperties.SetName(retry, "重试图片");
            retry.Click += (_, _) => Restart();
            Children.Add(retry);
        }
        retry.Visibility = Visibility.Visible;
    }
}
