using System.Runtime.CompilerServices;
using Microsoft.UI.Xaml.Controls;
using MeowFilm.Desktop;

namespace MeowFilm.Capabilities;

internal static class MusicLyricScroll
{
    private sealed class Motion(double target, Action? settled)
    {
        internal double Target = target;
        internal Action? Settled = settled;
        internal bool Issued, SawChanging;
    }
    private sealed class ScrollState(ScrollViewer owner)
    {
        internal Motion? Active;
        internal ScrollState Initialize()
        {
            owner.ViewChanging += (_, _) => { if (Active is { Issued: true } active) active.SawChanging = true; };
            owner.ViewChanged += (_, args) =>
            {
                if (!args.IsIntermediate && Active is { Issued: true } active && (active.SawChanging || Math.Abs(owner.VerticalOffset - active.Target) < 1.0))
                { Active = null; active.Settled?.Invoke(); }
            };
            return this;
        }
    }
    private static readonly ConditionalWeakTable<ScrollViewer, ScrollState> States = new();
    private static ScrollState State(ScrollViewer viewer) => States.GetValue(viewer, owner => new ScrollState(owner).Initialize());
    internal static bool IsMoving(ScrollViewer viewer) => State(viewer).Active is not null;
    internal static double ManualTarget(ScrollViewer viewer) => State(viewer).Active?.Target ?? viewer.VerticalOffset;
    internal static void Cancel(ScrollViewer viewer) => State(viewer).Active = null;
    internal static void Stop(ScrollViewer viewer) { State(viewer).Active = null; viewer.ChangeView(null, viewer.VerticalOffset, null, disableAnimation: true); }
    internal static void Settle(ScrollViewer viewer, double target) { State(viewer).Active = null; viewer.ChangeView(null, Math.Clamp(target, 0, viewer.ScrollableHeight), null, disableAnimation: true); }
    internal static void Move(ScrollViewer viewer, double target, Action? settled = null)
    {
        target = Math.Clamp(target, 0, viewer.ScrollableHeight);
        var state = State(viewer);
        if (state.Active is { } previous && Math.Abs(previous.Target - target) < 0.5) { previous.Settled = settled; return; }
        var motion = new Motion(target, settled); state.Active = motion;
        if (!viewer.DispatcherQueue.TryEnqueue(() =>
        {
            if (!ReferenceEquals(state.Active, motion)) return;
            double clamped = Math.Clamp(motion.Target, 0, viewer.ScrollableHeight); motion.Target = clamped; motion.Issued = true;
            bool changed = Math.Abs(viewer.VerticalOffset - clamped) >= 0.5;
            if (changed && viewer.ChangeView(null, clamped, null, !DesktopVisual.CanAnimate(viewer))) return;
            if (ReferenceEquals(state.Active, motion)) { state.Active = null; motion.Settled?.Invoke(); }
        }) && ReferenceEquals(state.Active, motion)) state.Active = null;
    }
}
