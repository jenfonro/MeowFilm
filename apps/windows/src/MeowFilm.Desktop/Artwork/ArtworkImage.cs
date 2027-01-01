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

public sealed class ArtworkImage : Grid, IDebugImageVisual
{
    public static readonly DependencyProperty LoaderProperty = DependencyProperty.Register(nameof(Loader), typeof(ArtworkService),
        typeof(ArtworkImage), new PropertyMetadata(null, (value, _) => ((ArtworkImage)value).ScopeChanged()));
    public static readonly DependencyProperty AddressProperty = DependencyProperty.Register(nameof(Address), typeof(string),
        typeof(ArtworkImage), new PropertyMetadata("", (value, _) => ((ArtworkImage)value).Restart()));
    public static readonly DependencyProperty DisplayIdentityProperty = DependencyProperty.Register(nameof(DisplayIdentity), typeof(string),
        typeof(ArtworkImage), new PropertyMetadata("", (value, _) => ((ArtworkImage)value).Restart()));
    public static readonly DependencyProperty PosterCandidatesProperty = DependencyProperty.Register(nameof(PosterCandidates), typeof(IReadOnlyList<string>),
        typeof(ArtworkImage), new PropertyMetadata(null, CandidatesChanged));
    private static void CandidatesChanged(DependencyObject value, DependencyPropertyChangedEventArgs args)
    {
        var before = args.OldValue as IReadOnlyList<string> ?? [];
        var after = args.NewValue as IReadOnlyList<string> ?? [];
        if (!before.SequenceEqual(after, StringComparer.Ordinal)) ((ArtworkImage)value).Restart();
    }
    public static readonly DependencyProperty ResourceSlotProperty = DependencyProperty.Register(nameof(ResourceSlot), typeof(string),
        typeof(ArtworkImage), new PropertyMetadata("cover", (value, _) => ((ArtworkImage)value).Restart()));
    public static readonly DependencyProperty StretchProperty = DependencyProperty.Register(nameof(Stretch), typeof(Stretch),
        typeof(ArtworkImage), new PropertyMetadata(Stretch.UniformToFill, (value, _) => ((ArtworkImage)value).UpdateSurfaceStretch()));
    public static readonly DependencyProperty ShowRetryProperty = DependencyProperty.Register(nameof(ShowRetry), typeof(bool),
        typeof(ArtworkImage), new PropertyMetadata(true, (value, _) => ((ArtworkImage)value).UpdateRetryVisibility()));
    public static readonly DependencyProperty HasImageProperty = DependencyProperty.Register(nameof(HasImage), typeof(bool),
        typeof(ArtworkImage), new PropertyMetadata(false, (value, _) => ((ArtworkImage)value).UpdateNoCover()));
    public static readonly DependencyProperty NoCoverTemplateProperty = DependencyProperty.Register(nameof(NoCoverTemplate), typeof(DataTemplate),
        typeof(ArtworkImage), new PropertyMetadata(null, (value, _) => ((ArtworkImage)value).UpdateNoCover()));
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
    public static readonly DependencyProperty SmartCropProperty = DependencyProperty.Register(nameof(SmartCrop), typeof(bool),
        typeof(ArtworkImage), new PropertyMetadata(false, (value, _) => ((ArtworkImage)value).UpdateSmartCrop()));
    public static readonly DependencyProperty BottomFadeProperty = DependencyProperty.Register(nameof(BottomFade), typeof(bool),
        typeof(ArtworkImage), new PropertyMetadata(false, (value, _) => ((ArtworkImage)value).UpdateBottomFade()));
    public static readonly DependencyProperty SmoothTransitionProperty = DependencyProperty.Register(nameof(SmoothTransition), typeof(bool),
        typeof(ArtworkImage), new PropertyMetadata(false));

    public ArtworkService? Loader { get => (ArtworkService?)GetValue(LoaderProperty); set => SetValue(LoaderProperty, value); }
    public string Address { get => (string)GetValue(AddressProperty); set => SetValue(AddressProperty, value); }
    public IReadOnlyList<string> PosterCandidates { get => (IReadOnlyList<string>?)GetValue(PosterCandidatesProperty) ?? []; set => SetValue(PosterCandidatesProperty, value); }
    private IReadOnlyList<string> CandidateAddresses => PosterCandidates.Count > 0 ? PosterCandidates : string.IsNullOrWhiteSpace(Address) ? [] : [Address];
    /// <summary>Only a consumer with a stable display identity retains successful pixels during a resource change.</summary>
    public string DisplayIdentity { get => (string)GetValue(DisplayIdentityProperty); set => SetValue(DisplayIdentityProperty, value); }
    public string ResourceSlot { get => (string)GetValue(ResourceSlotProperty); set => SetValue(ResourceSlotProperty, value); }
    public Stretch Stretch { get => (Stretch)GetValue(StretchProperty); set => SetValue(StretchProperty, value); }
    public bool ShowRetry { get => (bool)GetValue(ShowRetryProperty); set => SetValue(ShowRetryProperty, value); }
    public bool HasImage => (bool)GetValue(HasImageProperty);
    public DataTemplate? NoCoverTemplate { get => (DataTemplate?)GetValue(NoCoverTemplateProperty); set => SetValue(NoCoverTemplateProperty, value); }
    public double AspectRatio => (double)GetValue(AspectRatioProperty);
    public Brush RawPaletteBrush => (Brush)GetValue(RawPaletteBrushProperty);
    public Brush PaletteBrush => (Brush)GetValue(PaletteBrushProperty);
    public Brush TopPaletteBrush => (Brush)GetValue(TopPaletteBrushProperty);
    public bool HasTopPalette => (bool)GetValue(HasTopPaletteProperty);
    public bool SmartCrop { get => (bool)GetValue(SmartCropProperty); set => SetValue(SmartCropProperty, value); }
    public bool BottomFade { get => (bool)GetValue(BottomFadeProperty); set => SetValue(BottomFadeProperty, value); }
    public bool SmoothTransition { get => (bool)GetValue(SmoothTransitionProperty); set => SetValue(SmoothTransitionProperty, value); }

    private readonly Border surfaceHost = new() { IsHitTestVisible = false };
    private ContentControl? noCover;
    private Button? retry;
    [ThreadStatic] private static Brush? sharedFallback;
    private static Brush FallbackBrush => sharedFallback ??= new SolidColorBrush(Color.FromArgb(255, 105, 105, 105));

    private SpriteVisual? spriteVisual;
    private CompositionSurfaceBrush? surfaceBrush;
    private CompositionMaskBrush? maskBrush;
    private CompositionLinearGradientBrush? fadeBrush;
    private Compositor? registeredCompositor;
    private ContainerVisual? transitionHost;
    private readonly List<(SpriteVisual Visual, CompositionSurfaceBrush? Surface, CompositionMaskBrush? Mask, CompositionLinearGradientBrush? Fade, CompositionScopedBatch Batch, TypedEventHandler<object, CompositionBatchCompletedEventArgs> Handler)> outgoingVisuals = [];
    private IArtworkLease? lease;
    private ArtworkService? loader;
    private ArtworkItemsScope.Binding? itemsBinding;
    private readonly DesktopViewport viewport;
    private string displayedIdentity = "";
    private string displayedAddress = "";
    private string[] displayedPrecedingCandidates = [];
    private CancellationTokenSource? request;
    private string[] requestedCandidates = [];
    private string? requestedIdentity, requestedSlot;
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
        Background = null;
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
            if (spriteVisual is not null)
            {
                RefreshMipLevelSurface();
                UpdateSmartCrop();
            }
        };
    }

    private bool WantsViewport => !nativeRecycled && loaded && CandidateAddresses.Count > 0;

    internal ArtworkService? ResolveLoader() => Loader ?? WindowArtworkRegistry.TryResolve(XamlRoot);

    private void RegisterDeviceLost()
    {
        var hostVisual = ElementCompositionPreview.GetElementVisual(surfaceHost);
        hostVisual.Clip ??= hostVisual.Compositor.CreateInsetClip(0, 0, 0, 0);
        var compositor = hostVisual.Compositor;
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
            prior.viewport.Sync(prior.WantsViewport);
            if (!prior.viewport.Admitted)
            {
                prior.viewport.Reset(prior.WantsViewport);
                prior.Retire();
            }
            prior.UpdateVisibility();
        }
    }

    private bool HasDemand() => presentation is not null || (loaded && viewport.Admitted && viewport.IsVisible);
    private bool CanPresentCached() => presentation is not null || (!nativeRecycled && loaded && viewport.IsVisible);

    private ArtworkPixelTier ResolvePixelTier()
    {
        static double Extent(FrameworkElement element) => new[] { element.ActualWidth, element.Width, element.ActualHeight, element.Height }
            .Where(value => double.IsFinite(value) && value > 0).DefaultIfEmpty(0).Max();
        double extent = Extent(this);
        if (Parent is FrameworkElement parent) extent = Math.Max(extent, Extent(parent));
        return extent * (XamlRoot?.RasterizationScale ?? 1d) is > 0 and <= 128
            ? ArtworkPixelTier.Compact : ArtworkPixelTier.Regular;
    }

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

    internal void Restart(bool force = false)
    {
        UpdateNoCover();
        RefreshItemsBinding();
        var candidates = CandidateAddresses.ToArray();
        if (!force && lease is not null && MatchesCurrentAddress(candidates)) return;
        if (!force && request is { IsCancellationRequested: false } &&
            requestedCandidates.SequenceEqual(candidates, StringComparer.Ordinal) &&
            string.Equals(requestedIdentity, DisplayIdentity, StringComparison.Ordinal) &&
            string.Equals(requestedSlot, ResourceSlot, StringComparison.Ordinal))
            return;
        bool matches = itemsBinding?.MatchesAnyResource(candidates, DisplayIdentity, ResourceSlot) != false;
        bool retain = lease is not null && (matches
            ? DisplayIdentity.Length > 0 && displayedIdentity == DisplayIdentity
            : itemsBinding?.RetainsIdentity(displayedIdentity, ResourceSlot) == true);
        if (!retain) viewport.Reset(WantsViewport);
        Retire(force ? false : retain);
        UpdateVisibility();
    }

    private bool MatchesCurrentAddress(IReadOnlyList<string> candidates)
    {
        if (lease is null || !string.Equals(displayedIdentity, DisplayIdentity, StringComparison.Ordinal) ||
            itemsBinding?.MatchesResource(displayedAddress, DisplayIdentity, ResourceSlot) == false) return false;
        int index = -1;
        for (int i = 0; i < candidates.Count; i++)
            if (candidates[i] == displayedAddress) { index = i; break; }
        return index >= 0 && candidates.Take(index).All(address => displayedPrecedingCandidates.Contains(address, StringComparer.Ordinal));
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
        requestedCandidates = [];
        requestedIdentity = requestedSlot = null;
        requestTask = null;
        attempted = canRetry = false;
        lastErrorCode = null;
        var priorLease = retainImage ? null : lease;
        if (!retainImage)
        {
            ClearOutgoingVisuals();
            if (spriteVisual is not null)
            {
                spriteVisual.StopAnimation("Opacity");
                spriteVisual.Opacity = 1f;
            }
            lease = null;
            displayedIdentity = "";
            displayedAddress = "";
            displayedPrecedingCandidates = [];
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
        UpdateNoCover();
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
        var candidates = CandidateAddresses.ToArray();
        if (CanPresentCached() && !attempted && candidates.Length > 0 && loader is { } cachedOwner &&
            itemsBinding?.MatchesAnyResource(candidates, DisplayIdentity, ResourceSlot) != false)
        {
            var tier = ResolvePixelTier();
            IArtworkLease? retainedLease = null;
            string? retainedAddress = null;
            string[] retainedPreceding = [];
            if (itemsBinding is { } binding)
                retainedLease = binding.TryAcquireRetained(cachedOwner, candidates, DisplayIdentity, ResourceSlot, tier,
                    out retainedAddress, out retainedPreceding);
            if (retainedLease is not null)
            {
                attempted = true;
                Present(retainedLease, retainedAddress!, animateTransition: false);
                displayedPrecedingCandidates = retainedPreceding;
                return;
            }
            var cachedLease = itemsBinding?.MatchesResource(candidates[0], DisplayIdentity, ResourceSlot) != false
                ? cachedOwner.TryAcquireCached(candidates[0], tier) : null;
            if (cachedLease is not null)
            {
                attempted = true;
                Present(cachedLease, candidates[0], animateTransition: false);
                displayedPrecedingCandidates = [];
                return;
            }
        }
        if (!HasDemand())
        {
            // Keep mounted lease/image across hiding and scrolling; only cancel local wait.
            if (request is not null)
            {
                var priorRequest = request;
                request = null;
                requestedCandidates = [];
                requestedIdentity = requestedSlot = null;
                requestTask = null;
                attempted = false;
                if (lease is null) SetDebugState("idle");
                priorRequest.Cancel();
            }
            return;
        }
        if (attempted || candidates.Length == 0 || loader is not { } currentLoaderOwner ||
            itemsBinding?.MatchesAnyResource(candidates, DisplayIdentity, ResourceSlot) == false)
            return;
        attempted = true;
        lastErrorCode = null;
        if (lease is null) SetDebugState("loading");
        var current = new CancellationTokenSource();
        request = current;
        requestedCandidates = candidates;
        requestedIdentity = DisplayIdentity;
        requestedSlot = ResourceSlot;
        var work = ReadAsync();
        if (ReferenceEquals(request, current)) requestTask = work;

        async Task ReadAsync()
        {
            IArtworkLease? acquired = null;
            bool acquiredSynchronously = false;
            try
            {
                Exception? failure = null;
                string? loadedAddress = null;
                string[] precedingCandidates = [];
                for (int index = 0; index < candidates.Length; index++)
                {
                    string candidate = candidates[index];
                    try
                    {
                        if (itemsBinding is { } candidateBinding && !candidateBinding.MatchesResource(candidate, DisplayIdentity, ResourceSlot)) continue;
                        if (itemsBinding is { } binding)
                        {
                            var retained = binding.TryAcquireRetained(currentLoaderOwner, candidates.Skip(index).ToArray(),
                                DisplayIdentity, ResourceSlot, ResolvePixelTier(), out var retainedAddress, out _);
                            if (retained is not null)
                            {
                                acquired = retained;
                                acquiredSynchronously = true;
                                loadedAddress = retainedAddress;
                                int retainedIndex = Array.IndexOf(candidates, retainedAddress);
                                precedingCandidates = candidates.Take(retainedIndex).ToArray();
                                break;
                            }
                        }
                        acquired = currentLoaderOwner.TryAcquireCached(candidate, ResolvePixelTier());
                        acquiredSynchronously = acquired is not null;
                        if (!acquiredSynchronously)
                            acquired = itemsBinding is { } activeBinding
                                ? await activeBinding.AcquireAsync(currentLoaderOwner, candidate, DisplayIdentity, ResourceSlot, current.Token, ResolvePixelTier())
                                : await currentLoaderOwner.AcquireAsync(candidate, current.Token, ResolvePixelTier());
                        loadedAddress = candidate;
                        precedingCandidates = candidates.Take(index).ToArray();
                        break;
                    }
                    catch (OperationCanceledException) { throw; }
                    catch (Exception error) { failure = error; }
                }
                if (acquired is null) throw failure ?? new InvalidOperationException("No artwork candidate could be loaded.");
                if (!ReferenceEquals(request, current) || current.IsCancellationRequested || !HasDemand()) return;
                Present(acquired, loadedAddress!, animateTransition: !acquiredSynchronously);
                displayedPrecedingCandidates = precedingCandidates;
                itemsBinding?.Retain(currentLoaderOwner, acquired, loadedAddress!, precedingCandidates, DisplayIdentity, ResourceSlot, ResolvePixelTier());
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
                    requestedCandidates = [];
                    requestedIdentity = requestedSlot = null;
                    requestTask = null;
                }
                current.Dispose();
            }
        }
    }

    private void Present(IArtworkLease acquired, string address, bool animateTransition = true)
    {
        if (!animateTransition)
        {
            ClearOutgoingVisuals();
            if (spriteVisual is not null)
            {
                spriteVisual.StopAnimation("Opacity");
                spriteVisual.Opacity = 1f;
            }
        }

        var visual = ElementCompositionPreview.GetElementVisual(surfaceHost);
        var compositor = visual.Compositor;
        var levelSurface = acquired.Image.GetMipLevelSurface(
            compositor,
            DispatcherQueue,
            ActualWidth,
            ActualHeight,
            XamlRoot?.RasterizationScale ?? 1d);

        bool addressChanged = animateTransition && spriteVisual is not null && SmoothTransition &&
            !string.IsNullOrEmpty(displayedAddress) && !string.Equals(displayedAddress, address, StringComparison.Ordinal);
        if (addressChanged)
        {
            var outgoing = spriteVisual!;
            if (transitionHost is null)
            {
                transitionHost = compositor.CreateContainerVisual();
                transitionHost.RelativeSizeAdjustment = Vector2.One;
                transitionHost.Size = Vector2.Zero;
                ElementCompositionPreview.SetElementChildVisual(surfaceHost, transitionHost);
                transitionHost.Children.InsertAtTop(outgoing);
            }
            var priorSurface = surfaceBrush;
            var priorMask = maskBrush;
            var priorFade = fadeBrush;
            spriteVisual = null;
            surfaceBrush = null;
            maskBrush = null;
            fadeBrush = null;
            surfaceBrush = compositor.CreateSurfaceBrush(levelSurface);
            surfaceBrush.BitmapInterpolationMode = CompositionBitmapInterpolationMode.Linear;
            UpdateSurfaceStretch();
            var incoming = compositor.CreateSpriteVisual();
            incoming.RelativeSizeAdjustment = Vector2.One;
            incoming.Size = Vector2.Zero;
            incoming.Opacity = 0;
            spriteVisual = incoming;
            transitionHost.Children.InsertAtTop(incoming);
            var batch = compositor.CreateScopedBatch(CompositionBatchTypes.Animation);
            TypedEventHandler<object, CompositionBatchCompletedEventArgs>? completed = null;
            completed = (_, _) =>
            {
                transitionHost?.Children.Remove(outgoing);
                outgoing.Brush = null;
                outgoing.Dispose();
                priorMask?.Dispose();
                priorFade?.Dispose();
                priorSurface?.Dispose();
                batch.Completed -= completed;
                outgoingVisuals.RemoveAll(item => ReferenceEquals(item.Visual, outgoing));
                batch.Dispose();
            };
            outgoingVisuals.Add((outgoing, priorSurface, priorMask, priorFade, batch, completed));
            batch.Completed += completed;
            var fadeOut = compositor.CreateScalarKeyFrameAnimation();
            fadeOut.InsertKeyFrame(1f, 0f);
            fadeOut.Duration = TimeSpan.FromMilliseconds(240);
            outgoing.StartAnimation("Opacity", fadeOut);
            var fadeIn = compositor.CreateScalarKeyFrameAnimation();
            fadeIn.InsertKeyFrame(1f, 1f);
            fadeIn.Duration = TimeSpan.FromMilliseconds(240);
            incoming.StartAnimation("Opacity", fadeIn);
            batch.End();
        }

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
            spriteVisual.Size = Vector2.Zero;
            spriteVisual.RelativeSizeAdjustment = Vector2.One;
            if (SmoothTransition)
            {
                transitionHost ??= compositor.CreateContainerVisual();
                transitionHost.RelativeSizeAdjustment = Vector2.One;
                transitionHost.Size = Vector2.Zero;
                ElementCompositionPreview.SetElementChildVisual(surfaceHost, transitionHost);
                transitionHost.Children.InsertAtTop(spriteVisual);
            }
            else ElementCompositionPreview.SetElementChildVisual(surfaceHost, spriteVisual);
            if (animateTransition && SmoothTransition)
            {
                spriteVisual.Opacity = 0;
                var fade = compositor.CreateScalarKeyFrameAnimation();
                fade.InsertKeyFrame(1f, 1f);
                fade.Duration = TimeSpan.FromMilliseconds(240);
                spriteVisual.StartAnimation("Opacity", fade);
            }
        }

        var palettes = acquired.Image.Palettes;
        var prior = lease;
        lease = acquired;
        displayedIdentity = DisplayIdentity;
        displayedAddress = address;
        UpdateSmartCrop();
        UpdateBottomFade();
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

    private void UpdateSmartCrop()
    {
        if (surfaceBrush is null) return;
        float ratio = 0.5f;
        if (SmartCrop && lease is { Image: { } image } && ActualWidth > 0 && ActualHeight > 0 &&
            (ActualWidth / ActualHeight > image.AspectRatio * 1.1))
            ratio = image.FocalY;
        surfaceBrush.VerticalAlignmentRatio = ratio;
    }

    private void UpdateBottomFade()
    {
        if (spriteVisual is null || surfaceBrush is null) return;
        if (!BottomFade)
        {
            spriteVisual.Brush = surfaceBrush;
            return;
        }
        var compositor = spriteVisual.Compositor;
        if (fadeBrush is null)
        {
            fadeBrush = compositor.CreateLinearGradientBrush();
            fadeBrush.MappingMode = CompositionMappingMode.Relative;
            fadeBrush.StartPoint = new Vector2(0f, 0f);
            fadeBrush.EndPoint = new Vector2(0f, 1f);
            fadeBrush.ColorStops.Add(compositor.CreateColorGradientStop(0f, Color.FromArgb(255, 0, 0, 0)));
            fadeBrush.ColorStops.Add(compositor.CreateColorGradientStop(0.48f, Color.FromArgb(255, 0, 0, 0)));
            fadeBrush.ColorStops.Add(compositor.CreateColorGradientStop(1f, Color.FromArgb(0, 0, 0, 0)));
        }
        if (maskBrush is null)
        {
            maskBrush = compositor.CreateMaskBrush();
            maskBrush.Mask = fadeBrush;
        }
        maskBrush.Source = surfaceBrush;
        spriteVisual.Brush = maskBrush;
    }

    private void ReleaseVisuals()
    {
        ClearOutgoingVisuals();
        if (spriteVisual is not null)
        {
            if (transitionHost is not null)
            {
                transitionHost.Children.Remove(spriteVisual);
                ElementCompositionPreview.SetElementChildVisual(surfaceHost, null);
                transitionHost.Dispose();
                transitionHost = null;
            }
            else ElementCompositionPreview.SetElementChildVisual(surfaceHost, null);
            spriteVisual.Brush = null;
            spriteVisual.Dispose();
            spriteVisual = null;
        }
        maskBrush?.Dispose();
        maskBrush = null;
        fadeBrush?.Dispose();
        fadeBrush = null;
        surfaceBrush?.Dispose();
        surfaceBrush = null;
    }

    private void ClearOutgoingVisuals()
    {
        foreach (var item in outgoingVisuals)
        {
            item.Batch.Completed -= item.Handler;
            item.Batch.Dispose();
            transitionHost?.Children.Remove(item.Visual);
            item.Visual.Brush = null;
            item.Visual.Dispose();
            item.Mask?.Dispose();
            item.Fade?.Dispose();
            item.Surface?.Dispose();
        }
        outgoingVisuals.Clear();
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

    private void UpdateNoCover()
    {
        bool visible = !HasImage && CandidateAddresses.Count == 0 && NoCoverTemplate is not null;
        if (!visible)
        {
            if (noCover is not null)
            {
                Children.Remove(noCover);
                noCover = null;
            }
            return;
        }
        if (noCover is null)
        {
            noCover = new ContentControl
            {
                HorizontalAlignment = HorizontalAlignment.Stretch,
                VerticalAlignment = VerticalAlignment.Stretch,
                HorizontalContentAlignment = HorizontalAlignment.Stretch,
                VerticalContentAlignment = VerticalAlignment.Stretch,
                IsHitTestVisible = false
            };
            Children.Add(noCover);
        }
        noCover.ContentTemplate = NoCoverTemplate;
        noCover.Visibility = Visibility.Visible;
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
