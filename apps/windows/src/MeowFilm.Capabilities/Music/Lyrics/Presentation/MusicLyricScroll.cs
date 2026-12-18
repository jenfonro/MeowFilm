using System.Diagnostics;
using System.Runtime.CompilerServices;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using MeowFilm.Desktop;

namespace MeowFilm.Capabilities;

internal static class MusicLyricScroll
{
    private const double DurationMilliseconds = 240;
    private sealed class Motion(double from, double target, Action? settled)
    {
        internal double From = from;
        internal double Target = target;
        internal Action? Settled = settled;
        internal long StartedAt = Stopwatch.GetTimestamp();
    }
    private sealed class ScrollState(ScrollViewer owner)
    {
        internal readonly ScrollViewer Owner = owner;
        internal Motion? Active;
        private bool renderingAttached;
        internal void AttachRendering()
        {
            if (renderingAttached) return;
            renderingAttached = true;
            CompositionTarget.Rendering += OnRendering;
        }
        internal void DetachRendering()
        {
            if (!renderingAttached) return;
            renderingAttached = false;
            CompositionTarget.Rendering -= OnRendering;
        }
        private void OnRendering(object? sender, object e) => Advance(this);
    }
    private static readonly ConditionalWeakTable<ScrollViewer, ScrollState> States = new();
    private static ScrollState State(ScrollViewer viewer) => States.GetValue(viewer, owner => new ScrollState(owner));
    internal static bool IsMoving(ScrollViewer viewer) => State(viewer).Active is not null;
    internal static double ManualTarget(ScrollViewer viewer) => State(viewer).Active?.Target ?? viewer.VerticalOffset;
    internal static void Cancel(ScrollViewer viewer)
    {
        var state = State(viewer);
        state.Active = null;
        state.DetachRendering();
    }
    internal static void Stop(ScrollViewer viewer)
    {
        var state = State(viewer);
        state.Active = null;
        state.DetachRendering();
        viewer.ChangeView(null, viewer.VerticalOffset, null, disableAnimation: true);
    }
    internal static void Settle(ScrollViewer viewer, double target)
    {
        var state = State(viewer);
        state.Active = null;
        state.DetachRendering();
        viewer.ChangeView(null, Math.Clamp(target, 0, viewer.ScrollableHeight), null, disableAnimation: true);
    }
    internal static void Move(ScrollViewer viewer, double target, Action? settled = null)
    {
        double clamped = Math.Clamp(target, 0, viewer.ScrollableHeight);
        var state = State(viewer);
        if (state.Active is { } previous && Math.Abs(previous.Target - clamped) < 0.5)
        {
            previous.Settled = settled;
            return;
        }
        state.Active = null;
        state.DetachRendering();
        double from = viewer.VerticalOffset;
        if (Math.Abs(clamped - from) < 0.5)
        {
            viewer.ChangeView(null, clamped, null, disableAnimation: true);
            if (settled is not null) viewer.DispatcherQueue.TryEnqueue(() => settled());
            return;
        }
        if (!DesktopVisual.CanAnimate(viewer) || Math.Abs(clamped - from) > Math.Max(viewer.ViewportHeight * 2, 800))
        {
            viewer.ChangeView(null, clamped, null, disableAnimation: true);
            if (settled is not null) viewer.DispatcherQueue.TryEnqueue(() => settled());
            return;
        }
        state.Active = new Motion(from, clamped, settled);
        state.AttachRendering();
    }
    internal static void RefreshTarget(ScrollViewer viewer)
    {
        if (State(viewer).Active is { } active)
            active.Target = Math.Clamp(active.Target, 0, viewer.ScrollableHeight);
    }
    private static void Advance(ScrollState state)
    {
        if (state.Active is not { } motion)
        {
            state.DetachRendering();
            return;
        }
        var viewer = state.Owner;
        double elapsed = Stopwatch.GetElapsedTime(motion.StartedAt).TotalMilliseconds;
        double t = Math.Clamp(elapsed / DurationMilliseconds, 0, 1);
        double eased = 1 - Math.Pow(1 - t, 3);
        double target = Math.Clamp(motion.From + (motion.Target - motion.From) * eased, 0, viewer.ScrollableHeight);
        viewer.ChangeView(null, target, null, disableAnimation: true);
        if (t >= 1 || Math.Abs(viewer.VerticalOffset - motion.Target) < 0.25)
        {
            state.Active = null;
            state.DetachRendering();
            viewer.ChangeView(null, Math.Clamp(motion.Target, 0, viewer.ScrollableHeight), null, disableAnimation: true);
            if (motion.Settled is { } settled) viewer.DispatcherQueue.TryEnqueue(() => settled());
        }
    }
}
