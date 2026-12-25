using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Input;
using Windows.Foundation;
using Windows.System;

namespace MeowFilm.Desktop;

public enum DesktopDialogResult { None, Primary, Secondary }

/// <summary>Lets an active modal dismiss its own nested picker before the modal itself.</summary>
public interface IDesktopEscapeInterceptor
{
    bool TryHandleEscape();
}

/// <summary>
/// Single application-wide in-window modal channel. Perfectly centered in the window with zero
/// secondary HWND, zero WinUI ContentDialog offset, and zero nested chrome frames.
/// </summary>
public sealed class DesktopModalHost : Grid
{
    private static readonly DependencyProperty HostProperty = DependencyProperty.RegisterAttached(
        "Host", typeof(DesktopModalHost), typeof(DesktopModalHost), new PropertyMetadata(null));

    private sealed class ActiveModal
    {
        public required FrameworkElement Owner;
        public required FrameworkElement Content;
        public DesktopModalPriority Priority;
        public Action? Closed;
        public Action? CloseRequested;
        public Func<bool>? CanRestoreFocus;
        public UIElement? PriorFocus;
        public bool DismissOnOutside;
        public bool ShowScrim;
        public bool ConstrainViewport = true;
        public bool PropagatedDataContext;
        public bool OriginalIsEnabled;
        public HorizontalAlignment OriginalHorizontalAlignment;
        public VerticalAlignment OriginalVerticalAlignment;
        public object? OriginalWidth;
        public object? OriginalMinWidth;
        public object? OriginalMaxWidth;
        public object? OriginalMaxHeight;
        public double? EffectiveMaxWidth;
    }

    private readonly List<ActiveModal> modals = [];
    private ActiveModal? active => modals.Count > 0 ? modals[^1] : null;
    private uint? dismissPointer;

    public bool IsOpen => active is not null;
    public int StackDepth => modals.Count;
    public bool HasOutsidePress => dismissPointer is not null;
    public FrameworkElement? ActiveContent => active?.Content;
    public event EventHandler? OpenStateChanged;

    public DesktopModalHost()
    {
        Visibility = Visibility.Collapsed;
        TabFocusNavigation = KeyboardNavigationMode.Cycle;
        SizeChanged += (_, _) => ConstrainPanel();
        Unloaded += (_, _) => { if (!IsLoaded) CloseAll(); };
        PointerPressed += (_, args) => Outside(args, pressed: true);
        PointerReleased += (_, args) => Outside(args, pressed: false);
        PointerCaptureLost += (_, _) => dismissPointer = null;
    }

    public void Attach(DesktopWindow window)
    {
        window.Root.SetValue(HostProperty, this);
        window.Deactivated += (_, _) => CancelPress();
        // Tray hiding must preserve normal editing modals; real close is handled below.

        window.Closed += (_, _) => CloseAll(restoreFocus: false);
    }

    public bool IsPresented(FrameworkElement content) =>
        modals.Any(item => ReferenceEquals(item.Content, content));

    public static DesktopModalHost? Find(DependencyObject owner)
    {
        if (owner is FrameworkElement { XamlRoot.Content: FrameworkElement root } &&
            root.GetValue(HostProperty) is DesktopModalHost host)
            return host;
        return DesktopWindow.GetWindow(owner)?.Root.GetValue(HostProperty) as DesktopModalHost;
    }

    public void Show(
        FrameworkElement owner,
        FrameworkElement content,
        Action? onClosed = null,
        bool dismissOnOutside = true,
        Action? onCloseRequested = null,
        Func<bool>? canRestoreFocus = null,
        bool stack = false,
        bool showScrim = true,
        DesktopModalPriority priority = DesktopModalPriority.Normal,
        HorizontalAlignment horizontalAlignment = HorizontalAlignment.Center,
        VerticalAlignment verticalAlignment = VerticalAlignment.Center,
        bool constrainViewport = true)
    {
        if (!stack)
        {
            for (int i = modals.Count - 1; i >= 0; i--)
                if (modals[i].Priority == priority) CloseAt(i, restoreFocus: false);
        }
        bool propagated = false;
        if (content.ReadLocalValue(DataContextProperty) == DependencyProperty.UnsetValue && owner.DataContext is not null)
        {
            content.DataContext = owner.DataContext;
            propagated = true;
        }
        var modal = new ActiveModal
        {
            Owner = owner,
            Content = content,
            Priority = priority,
            Closed = onClosed,
            CloseRequested = onCloseRequested,
            CanRestoreFocus = canRestoreFocus,
            PriorFocus = DesktopVisual.Focused(owner) as UIElement,
            DismissOnOutside = dismissOnOutside,
            ShowScrim = showScrim,
            ConstrainViewport = constrainViewport,
            PropagatedDataContext = propagated,
            OriginalIsEnabled = content is not Control originalControl || originalControl.IsEnabled,
            OriginalHorizontalAlignment = content.HorizontalAlignment,
            OriginalVerticalAlignment = content.VerticalAlignment,
            OriginalWidth = content.ReadLocalValue(WidthProperty),
            OriginalMinWidth = content.ReadLocalValue(MinWidthProperty),
            OriginalMaxWidth = content.ReadLocalValue(MaxWidthProperty),
            OriginalMaxHeight = content.ReadLocalValue(MaxHeightProperty),
            EffectiveMaxWidth = content.ReadLocalValue(MaxWidthProperty) == DependencyProperty.UnsetValue &&
                double.IsFinite(content.MaxWidth) ? content.MaxWidth : null
        };
        int insertIndex = modals.Count;
        while (insertIndex > 0 && modals[insertIndex - 1].Priority > priority)
            insertIndex--;
        modals.Insert(insertIndex, modal);
        content.HorizontalAlignment = horizontalAlignment;
        content.VerticalAlignment = verticalAlignment;
        Children.Insert(insertIndex, content);
        for (int i = 0; i < modals.Count; i++)
        {
            bool isTop = i == modals.Count - 1;
            modals[i].Content.IsHitTestVisible = isTop;
            if (modals[i].Content is Control control)
                control.IsEnabled = isTop || modals[i].OriginalIsEnabled;
            AutomationProperties.SetAccessibilityView(modals[i].Content, isTop ? AccessibilityView.Control : AccessibilityView.Raw);
            modals[i].Content.Opacity = isTop ? 1 : 0.45;
        }
        SyncBackdrop();
        Visibility = Visibility.Visible;
        ConstrainPanel();
        if (content is FrameworkElement focusContent)
            DispatcherQueue?.TryEnqueue(() =>
            {
                if (ReferenceEquals(active?.Content, focusContent) && DesktopVisual.Focused(focusContent) is null)
                    DesktopVisual.FocusFirst(focusContent);
            });
        OpenStateChanged?.Invoke(this, EventArgs.Empty);
    }

    public static Task ShowSurfaceAsync(
        FrameworkElement owner,
        FrameworkElement content,
        bool dismissOnOutside = true,
        Action? onOpened = null,
        Func<bool>? canRestoreFocus = null,
        CancellationToken cancellationToken = default,
        bool stack = false,
        Action? onCloseRequested = null,
        DesktopModalPriority priority = DesktopModalPriority.Normal,
        bool showScrim = true,
        HorizontalAlignment horizontalAlignment = HorizontalAlignment.Center,
        VerticalAlignment verticalAlignment = VerticalAlignment.Center,
        bool constrainViewport = true)
    {
        if (Find(owner) is not { } host) return Task.CompletedTask;
        return host.PresentSurfaceAsync(owner, content, dismissOnOutside, onOpened, canRestoreFocus, cancellationToken, stack, onCloseRequested, priority, showScrim, horizontalAlignment, verticalAlignment, constrainViewport);
    }

    public Task PresentSurfaceAsync(
        FrameworkElement owner,
        FrameworkElement content,
        bool dismissOnOutside = true,
        Action? onOpened = null,
        Func<bool>? canRestoreFocus = null,
        CancellationToken cancellationToken = default,
        bool stack = false,
        Action? onCloseRequested = null,
        DesktopModalPriority priority = DesktopModalPriority.Normal,
        bool showScrim = true,
        HorizontalAlignment horizontalAlignment = HorizontalAlignment.Center,
        VerticalAlignment verticalAlignment = VerticalAlignment.Center,
        bool constrainViewport = true)
    {
        if (cancellationToken.IsCancellationRequested) return Task.CompletedTask;
        var completion = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        CancellationTokenRegistration registration = default;
        Show(owner, content, onClosed: () =>
        {
            registration.Dispose();
            completion.TrySetResult();
        }, dismissOnOutside: dismissOnOutside, onCloseRequested: onCloseRequested, canRestoreFocus: canRestoreFocus, stack: stack, showScrim: showScrim, priority: priority, horizontalAlignment: horizontalAlignment, verticalAlignment: verticalAlignment, constrainViewport: constrainViewport);
        if (cancellationToken.CanBeCanceled && !completion.Task.IsCompleted)
        {
            registration = cancellationToken.Register(() => DispatcherQueue?.TryEnqueue(() => Close(content)));
            if (completion.Task.IsCompleted) registration.Dispose();
        }
        if (onOpened is not null && !completion.Task.IsCompleted)
            DispatcherQueue?.TryEnqueue(() =>
            {
                if (ReferenceEquals(active?.Content, content)) onOpened();
            });
        return completion.Task;
    }

    public static Task<DesktopDialogResult> ShowDialogAsync(
        FrameworkElement owner,
        DesktopDialogRequest request,
        CancellationToken cancellationToken = default,
        bool stack = false)
    {
        if (Find(owner) is not { } host) return Task.FromResult(DesktopDialogResult.None);
        return host.PresentDialogAsync(owner, request, cancellationToken, stack);
    }

    public async Task<DesktopDialogResult> PresentDialogAsync(
        FrameworkElement owner,
        DesktopDialogRequest request,
        CancellationToken cancellationToken = default,
        bool stack = false)
    {
        var dialog = new DesktopModalDialogView(request, Close);
        try
        {
            await PresentSurfaceAsync(
                owner,
                dialog,
                dismissOnOutside: request.DismissOnOutside,
                onOpened: () =>
                {
                    request.OnOpened?.Invoke();
                    if (request.OnOpened is null)
                        dialog.FocusInitial();
                },
                canRestoreFocus: request.CanRestoreFocus,
                cancellationToken: cancellationToken,
                stack: stack,
                onCloseRequested: () => { if (!dialog.IsBusy) Close(dialog); },
                priority: request.Priority);
            return dialog.Result;
        }
        finally
        {
            dialog.Detach();
        }
    }

    private void ConstrainPanel()
    {
        foreach (var current in modals)
        {
            if (!current.ConstrainViewport) continue;
            var margin = current.Content.Margin;
            double availHeight = Math.Max(0, ActualHeight - Math.Max(32, margin.Top + margin.Bottom));
            double availWidth = Math.Max(0, ActualWidth - Math.Max(32, margin.Left + margin.Right));
            double maxHeight = availHeight;
            double maxWidth = availWidth;
            if (current.OriginalWidth is double targetWidth && double.IsFinite(targetWidth))
                current.Content.Width = Math.Min(targetWidth, availWidth);
            double? minWidth = null;
            if (current.OriginalMinWidth is double origMinW && !double.IsNaN(origMinW) && !double.IsPositiveInfinity(origMinW))
                minWidth = Math.Min(origMinW, availWidth);
            if (current.OriginalMaxHeight is double origH && !double.IsNaN(origH) && !double.IsPositiveInfinity(origH))
                maxHeight = Math.Min(maxHeight, origH);
            if (current.OriginalMaxWidth is double origW && !double.IsNaN(origW) && !double.IsPositiveInfinity(origW))
                maxWidth = Math.Min(maxWidth, origW);
            else if (current.EffectiveMaxWidth is { } styleMaxWidth)
                maxWidth = Math.Min(maxWidth, styleMaxWidth);
            if (minWidth is { } clampedMinWidth && Math.Abs(current.Content.MinWidth - clampedMinWidth) >= 0.5) current.Content.MinWidth = clampedMinWidth;
            if (Math.Abs(current.Content.MaxHeight - maxHeight) >= 0.5) current.Content.MaxHeight = maxHeight;
            if (Math.Abs(current.Content.MaxWidth - maxWidth) >= 0.5) current.Content.MaxWidth = maxWidth;
        }
    }

    public bool HandleEscape(KeyRoutedEventArgs args)
    {
        if (DesktopVisual.Modifiers != VirtualKeyModifiers.None) return false;
        bool handled = HandleEscape(args.Key);
        args.Handled |= handled;
        return handled;
    }

    public bool HandleEscape(VirtualKey key)
    {
        if (!IsOpen || key != VirtualKey.Escape) return false;
        if (active?.Content is IDesktopEscapeInterceptor interceptor && interceptor.TryHandleEscape()) return true;
        RequestClose();
        return true;
    }

    private void Outside(PointerRoutedEventArgs args, bool pressed)
    {
        if (active is not { Content: { } panel } ||
            (!HasOutsidePress && args.OriginalSource is DependencyObject node && DesktopVisual.Contains(panel, node)))
            return;
        HandleOutsidePointer(args, this, pressed);
    }

    public void HandleOutsidePointer(PointerRoutedEventArgs args, FrameworkElement coordinateSpace, bool pressed)
    {
        if (active is not { Content: { } panel }) return;
        var pointer = args.GetCurrentPoint(coordinateSpace);
        if (pressed)
        {
            if (!pointer.Properties.IsLeftButtonPressed || Inside(panel, coordinateSpace, pointer.Position)) return;
            dismissPointer = pointer.PointerId;
            args.Handled = true;
            return;
        }
        if (dismissPointer != pointer.PointerId) return;
        dismissPointer = null;
        args.Handled = true;
        if (active.DismissOnOutside && !Inside(panel, coordinateSpace, pointer.Position))
            RequestClose();
    }

    private static bool Inside(FrameworkElement panel, FrameworkElement coordinateSpace, Point point) =>
        panel.IsLoaded && panel.TransformToVisual(coordinateSpace)
            .TransformBounds(new(0, 0, panel.ActualWidth, panel.ActualHeight)).Contains(point);

    private void CancelPress() => dismissPointer = null;

    private void SyncBackdrop()
    {
        if (modals.Any(item => item.ShowScrim)) ClearValue(BackgroundProperty);
        else Background = DesktopVisual.TransparentBrush;
    }

    public void RequestClose()
    {
        if (active is null) return;
        if (active.CloseRequested is { } request) request();
        else Close();
    }

    public void Close(FrameworkElement content) => Close(content, restoreFocus: true);

    public void Close(FrameworkElement content, bool restoreFocus)
    {
        int index = modals.FindIndex(item => ReferenceEquals(item.Content, content));
        if (index < 0) return;
        CloseAt(index, restoreFocus);
    }

    public static void CloseFor(DependencyObject owner, FrameworkElement? content = null)
    {
        if (Find(owner) is not { } host) return;
        if (content is null)
        {
            for (int i = host.modals.Count - 1; i >= 0; i--)
                if (ReferenceEquals(host.modals[i].Owner, owner) || DesktopVisual.Contains(owner, host.modals[i].Owner)) host.CloseAt(i, restoreFocus: true);
        }
        else host.Close(content);
    }

    public static void CloseNormalFor(DependencyObject owner)
    {
        if (Find(owner) is not { } host) return;
        for (int i = host.modals.Count - 1; i >= 0; i--)
            if (host.modals[i].Priority == DesktopModalPriority.Normal && (ReferenceEquals(host.modals[i].Owner, owner) || DesktopVisual.Contains(owner, host.modals[i].Owner)))
                host.CloseAt(i, restoreFocus: true);
    }

    public void CloseAll() => CloseAll(restoreFocus: true);

    public void CloseAll(bool restoreFocus)
    {
        while (modals.Count > 0) CloseAt(modals.Count - 1, restoreFocus);
    }

    public void Close()
    {
        if (modals.Count == 0) return;
        CloseAt(modals.Count - 1, restoreFocus: true);
    }

    private void CloseAt(int index, bool restoreFocus)
    {
        dismissPointer = null;
        var current = modals[index];
        modals.RemoveAt(index);
        Children.Remove(current.Content);
        current.Content.IsHitTestVisible = true;
        if (current.Content is Control currentControl)
            currentControl.IsEnabled = current.OriginalIsEnabled;
        AutomationProperties.SetAccessibilityView(current.Content, AccessibilityView.Control);
        current.Content.Opacity = 1;
        current.Content.HorizontalAlignment = current.OriginalHorizontalAlignment;
        current.Content.VerticalAlignment = current.OriginalVerticalAlignment;
        if (current.OriginalWidth == DependencyProperty.UnsetValue)
            current.Content.ClearValue(WidthProperty);
        else if (current.OriginalWidth is double restoredWidth)
            current.Content.Width = restoredWidth;
        if (current.OriginalMinWidth == DependencyProperty.UnsetValue)
            current.Content.ClearValue(MinWidthProperty);
        else if (current.OriginalMinWidth is double restoredMinW)
            current.Content.MinWidth = restoredMinW;
        if (current.OriginalMaxWidth == DependencyProperty.UnsetValue)
            current.Content.ClearValue(MaxWidthProperty);
        else if (current.OriginalMaxWidth is double restoredW)
            current.Content.MaxWidth = restoredW;
        if (current.OriginalMaxHeight == DependencyProperty.UnsetValue)
            current.Content.ClearValue(MaxHeightProperty);
        else if (current.OriginalMaxHeight is double restoredH)
            current.Content.MaxHeight = restoredH;
        if (current.PropagatedDataContext)
            current.Content.ClearValue(DataContextProperty);
        if (modals.Count > 0)
        {
            var top = modals[^1];
            top.Content.IsHitTestVisible = true;
            if (top.Content is Control topControl)
                topControl.IsEnabled = top.OriginalIsEnabled;
            AutomationProperties.SetAccessibilityView(top.Content, AccessibilityView.Control);
            top.Content.Opacity = 1;
            SyncBackdrop();
        }
        else
        {
            ClearValue(BackgroundProperty);
            Visibility = Visibility.Collapsed;
        }
        if (restoreFocus &&
            current.PriorFocus is FrameworkElement focusTarget &&
            focusTarget.IsLoaded &&
            current.CanRestoreFocus?.Invoke() != false)
        {
            var expectedTop = active?.Content;
            DispatcherQueue?.TryEnqueue(() =>
            {
                if (ReferenceEquals(active?.Content, expectedTop) && focusTarget.IsLoaded &&
                    DesktopVisual.IsVisible(focusTarget) &&
                    (focusTarget is not Control ctrl || ctrl.IsEnabled))
                    focusTarget.Focus(FocusState.Programmatic);
            });
        }
        OpenStateChanged?.Invoke(this, EventArgs.Empty);
        current.Closed?.Invoke();
    }
}
