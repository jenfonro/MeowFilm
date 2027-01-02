using System.Globalization;
using System.Numerics;
using MeowFilm.Capabilities.Film.PlaybackCache;
using Microsoft.UI.Composition;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Input;

namespace MeowFilm.Capabilities;

public partial class FilmPlaybackView
{
    private abstract record ShortVideoTransitionState
    {
        internal sealed record Idle : ShortVideoTransitionState;
        internal sealed record Dragging : ShortVideoTransitionState;
        internal sealed record Settling(int Direction) : ShortVideoTransitionState;
    }

    private ShortVideoTransitionState shortVideoTransitionState = new ShortVideoTransitionState.Idle();
    private CancellationTokenSource? shortVideoTransitionCts;
    private bool shortVideoPointerPressed;
    private bool shortVideoDragging;
    private uint shortVideoPointerId;
    private double shortVideoDragStartY;
    private bool shortVideoFloatingMenusClosed;
    private bool shortVideoInteractiveChromeHiddenDuringDrag;
    private ShortVideoSlotChromeSnapshot? shortVideoLeavingSnapshot;
    private TaskCompletionSource? shortVideoPendingFirstFrame;
    private string? shortVideoLeavingMediaIdentity;

    private bool IsShortVideoVisualTransitionActive =>
        shortVideoDragging || shortVideoTransitionState is not ShortVideoTransitionState.Idle;

    private void ClearShortVideoPendingFirstFrame()
    {
        var pending = shortVideoPendingFirstFrame;
        shortVideoPendingFirstFrame = null;
        shortVideoLeavingMediaIdentity = null;
        pending?.TrySetResult();
    }

    private void TryCompletePendingShortVideoFirstFrame(FilmPlaybackPage page)
    {
        if (shortVideoPendingFirstFrame is not { } pending) return;
        if (page.Session.HasOutput &&
            !string.Equals(page.Session.MediaIdentity, shortVideoLeavingMediaIdentity, StringComparison.Ordinal))
        {
            shortVideoPendingFirstFrame = null;
            shortVideoLeavingMediaIdentity = null;
            pending.TrySetResult();
        }
    }

    private void UpdateShortVideoPendingOffsetOnResize()
    {
        if (shortVideoTransitionState is ShortVideoTransitionState.Settling(int dir) && dir != 0 &&
            shortVideoPendingFirstFrame is not null && boundPage is { } page)
        {
            float height = (float)Math.Max(1, ShortVideoGesture.ActualHeight > 0 ? ShortVideoGesture.ActualHeight : ActualHeight);
            SetShortVideoOffset(page, -dir * height);
        }
    }

    private void ResetShortVideoTransitionState()
    {
        shortVideoTransitionCts?.Cancel();
        shortVideoTransitionCts = null;
        ClearShortVideoPendingFirstFrame();
        shortVideoPointerPressed = false;
        shortVideoDragging = false;
        shortVideoLeavingSnapshot = null;
        ShortVideoGesture.ReleasePointerCaptures();
        shortVideoTransitionState = new ShortVideoTransitionState.Idle();
        wheelDeltaAccumulator = 0;
        if (boundPage is { } page)
            page.Session.VideoStage.CompleteVisualNormalization();
    }

    private void ShortVideoStage_PointerWheelChanged(object sender, PointerRoutedEventArgs e) => ShortVideo_Wheel(sender, e);

    private ShortVideoSlotChromeSnapshot BuildCurrentSlotChromeSnapshot(FilmPlaybackPage page)
    {
        string rateLabel = page.Session.PlaybackRate.ToString("0.##", CultureInfo.InvariantCulture) + "×";
        bool controlsVisible = PlayerChrome.Opacity > 0.01;
        bool showLoading = !page.Session.HasOutput && page.PlayerStatusVisible;
        return new ShortVideoSlotChromeSnapshot(
            Title: page.ShortVideoTitle,
            TimeLabel: page.Session.ProgressLabel,
            Position: page.Session.DisplayPosition,
            Duration: page.Session.DisplayDuration,
            BufferedFraction: page.Session.BufferedFraction,
            RateLabel: rateLabel,
            Fullscreen: IsFullscreenActive,
            ControlsVisible: controlsVisible,
            ShowLoading: showLoading,
            StatusText: showLoading ? page.PlayerStatusText : "");
    }

    private ShortVideoSlotChromeSnapshot? BuildNeighborSlotChromeSnapshot(FilmPlaybackPage page, int direction)
    {
        if (!CanShortVideoStep(page, direction)) return null;
        var items = page.Episodes;
        int selectedIndex = -1;
        for (int i = 0; i < items.Count; i++)
            if (items[i].IsPlaying) { selectedIndex = i; break; }
        if (selectedIndex < 0)
            for (int i = 0; i < items.Count; i++)
                if (items[i].IsSelected) { selectedIndex = i; break; }
        int targetIndex = selectedIndex + direction;
        var neighbor = selectedIndex >= 0 && targetIndex >= 0 && targetIndex < items.Count ? items[targetIndex] : null;
        string episodeLabel;
        int neighborOrder;
        var snapshot = page.Session.SnapshotFor(page);
        if (neighbor is not null)
        {
            episodeLabel = neighbor.Number is int n && n > 0 ? $"第{n:D2}集" : neighbor.Title;
            int season = neighbor.Season ?? snapshot?.Player.ActiveSeason ?? 0;
            neighborOrder = FilmVideoDiskCache.EpisodeOrder(season, neighbor.Number ?? 0, 0, targetIndex + 1);
        }
        else
        {
            int activeEp = snapshot?.Player.ActiveEpisode ?? 0;
            int guessed = Math.Max(1, activeEp + direction);
            episodeLabel = $"第{guessed:D2}集";
            neighborOrder = guessed;
        }
        string title = !string.IsNullOrWhiteSpace(page.Title) && !string.IsNullOrWhiteSpace(episodeLabel)
            ? $"{page.Title}·{episodeLabel}"
            : !string.IsNullOrWhiteSpace(page.Title) ? page.Title : episodeLabel;
        var progress = page.Session.TryGetShortVideoSlotDisplayProgress(direction, neighborOrder);
        double pos = progress is { Position: > 0 } p ? p.Position : 0;
        double dur = progress is { Duration: > 0 } d ? d.Duration : 0;
        string timeLabel = $"{FilmJson.Time(pos)} / {FilmJson.Time(dur)}";
        string rateLabel = page.Session.PlaybackRate.ToString("0.##", CultureInfo.InvariantCulture) + "×";
        bool isPrebuffered = page.Session.PreviewSlotDirections.Contains(direction);
        bool showLoading = !isPrebuffered;
        return new ShortVideoSlotChromeSnapshot(
            Title: title,
            TimeLabel: timeLabel,
            Position: pos,
            Duration: dur,
            BufferedFraction: 0,
            RateLabel: rateLabel,
            Fullscreen: IsFullscreenActive,
            ControlsVisible: PlayerChrome.Opacity > 0.01,
            ShowLoading: showLoading,
            StatusText: showLoading ? "准备播放…" : "");
    }

    private void EnterShortVideoVisualTransition(FilmPlaybackPage page)
    {
        ClosePlayerMenus(animateSettings: false);
        SetMediaInfoVisible(false);
        directory?.Hide();
        directory = null;
        shortVideoFloatingMenusClosed = true;

        var currentSnap = BuildCurrentSlotChromeSnapshot(page);
        var prevSnap = BuildNeighborSlotChromeSnapshot(page, -1);
        var nextSnap = BuildNeighborSlotChromeSnapshot(page, 1);
        shortVideoLeavingSnapshot = currentSnap with { ShowLoading = false, StatusText = "" };
        page.Session.VideoStage.BeginVisualTransition(currentSnap, prevSnap, nextSnap);

        ShortVideoChrome.Visibility = Visibility.Collapsed;
        CenterPlayButton.Visibility = Visibility.Collapsed;
        PlayerStatusShade.Visibility = Visibility.Collapsed;
        PlayerStatusPanel.Visibility = Visibility.Collapsed;
        StatusSpinner.Visibility = Visibility.Collapsed;
        StatusSpinner.IsActive = false;
        CenterBufferRing.Visibility = Visibility.Collapsed;
        SwitchFeedbackCapsule.Visibility = Visibility.Collapsed;
        SwitchFeedbackCapsule.IsHitTestVisible = false;
        shortVideoInteractiveChromeHiddenDuringDrag = true;
    }

    private void FinishShortVideoVisualNormalization(FilmPlaybackPage page, ShortVideoSlotChromeSnapshot? retiredCurrentSnapshot = null)
    {
        ClearShortVideoPendingFirstFrame();
        page.Session.VideoStage.CompleteVisualNormalization(retiredCurrentSnapshot);
        shortVideoLeavingSnapshot = null;
        shortVideoTransitionState = new ShortVideoTransitionState.Idle();
        shortVideoDragging = false;
        UpdatePlayerState();
    }

    private void CancelShortVideoVisualTransition(FilmPlaybackPage page)
    {
        ClearShortVideoPendingFirstFrame();
        page.Session.VideoStage.CancelVisualTransition();
        shortVideoLeavingSnapshot = null;
        shortVideoTransitionState = new ShortVideoTransitionState.Idle();
        shortVideoDragging = false;
        UpdatePlayerState();
    }

    private void ShortVideo_PointerPressed(object sender, PointerRoutedEventArgs e)
    {
        if (boundPage is not { ShortVideo: true } || !shortVideoLayoutActive || playerWindow is not null ||
            shortVideoPointerPressed || shortVideoDragging || !e.GetCurrentPoint(ShortVideoGesture).IsInContact) return;
        shortVideoPointerPressed = true;
        shortVideoPointerId = e.Pointer.PointerId;
        shortVideoDragStartY = e.GetCurrentPoint(ShortVideoGesture).Position.Y;
        ShortVideoGesture.CapturePointer(e.Pointer);
        e.Handled = true;
    }

    private void ShortVideo_PointerMoved(object sender, PointerRoutedEventArgs e)
    {
        if ((!shortVideoPointerPressed && !shortVideoDragging) || e.Pointer.PointerId != shortVideoPointerId || boundPage is not { } page) return;
        double delta = e.GetCurrentPoint(ShortVideoGesture).Position.Y - shortVideoDragStartY;
        if (!shortVideoDragging)
        {
            if (Math.Abs(delta) < 6) return;
            if (shortVideoTransitionState is ShortVideoTransitionState.Settling)
            {
                shortVideoTransitionCts?.Cancel();
                shortVideoTransitionCts = null;
                FinishShortVideoVisualNormalization(page, shortVideoLeavingSnapshot);
            }
            shortVideoTransitionState = new ShortVideoTransitionState.Dragging();
            shortVideoDragging = true;
            EnterShortVideoVisualTransition(page);
        }
        if (!CanShortVideoStep(page, delta < 0 ? 1 : -1)) delta *= .25;
        SetShortVideoOffset(page, (float)delta);
        e.Handled = true;
    }

    private async void ShortVideo_PointerReleased(object sender, PointerRoutedEventArgs e)
    {
        if ((!shortVideoPointerPressed && !shortVideoDragging) || e.Pointer.PointerId != shortVideoPointerId) return;
        double delta = e.GetCurrentPoint(ShortVideoGesture).Position.Y - shortVideoDragStartY;
        bool wasDragging = shortVideoDragging;
        shortVideoPointerPressed = false;
        shortVideoDragging = false;
        ShortVideoGesture.ReleasePointerCapture(e.Pointer);
        e.Handled = true;
        if (!wasDragging) return;
        int direction = Math.Abs(delta) >= Math.Max(48, ShortVideoGesture.ActualHeight * .2) ? (delta < 0 ? 1 : -1) : 0;
        await AnimateShortVideoStepAsync(direction);
    }

    private async void ShortVideo_PointerCaptureLost(object sender, PointerRoutedEventArgs e)
    {
        if ((!shortVideoPointerPressed && !shortVideoDragging) || e.Pointer.PointerId != shortVideoPointerId) return;
        bool wasDragging = shortVideoDragging;
        shortVideoPointerPressed = false;
        shortVideoDragging = false;
        if (!wasDragging) return;
        await AnimateShortVideoStepAsync(0);
    }

    private static void SetShortVideoOffset(FilmPlaybackPage page, float offset)
    {
        var visual = page.Session.VideoStage.StageVisual;
        visual.StopAnimation("Offset");
        visual.Offset = new Vector3(0, offset, 0);
    }

    private static async Task AnimateShortVideoOffsetAsync(FilmPlaybackPage page, float offset, int durationMs, CancellationToken token)
    {
        var visual = page.Session.VideoStage.StageVisual;
        var compositor = visual.Compositor;
        using var animation = compositor.CreateVector3KeyFrameAnimation();
        animation.InsertKeyFrame(1f, new Vector3(0, offset, 0),
            compositor.CreateCubicBezierEasingFunction(new Vector2(.22f, 1f), new Vector2(.36f, 1f)));
        animation.Duration = TimeSpan.FromMilliseconds(Math.Clamp(durationMs, 110, 240));
        using var batch = compositor.CreateScopedBatch(CompositionBatchTypes.Animation);
        var finished = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        batch.Completed += Completed;
        visual.StartAnimation("Offset", animation);
        batch.End();
        try
        {
            await finished.Task.WaitAsync(token);
            token.ThrowIfCancellationRequested();
            SetShortVideoOffset(page, offset);
        }
        finally { batch.Completed -= Completed; }
        void Completed(object sender, CompositionBatchCompletedEventArgs args) => finished.TrySetResult();
    }

    private static bool CanShortVideoStep(FilmPlaybackPage page, int direction) => direction > 0 ? page.CanNext : page.CanPrevious;

    private async Task<bool> AnimateShortVideoStepAsync(int direction, CancellationToken cancellationToken = default)
    {
        if (boundPage is not { ShortVideo: true } page || !shortVideoLayoutActive || playerWindow is not null)
            return false;
        if (shortVideoTransitionState is ShortVideoTransitionState.Settling)
        {
            shortVideoTransitionCts?.Cancel();
            shortVideoTransitionCts = null;
            FinishShortVideoVisualNormalization(page, shortVideoLeavingSnapshot);
        }
        if (shortVideoTransitionState is ShortVideoTransitionState.Idle)
            EnterShortVideoVisualTransition(page);

        bool canMove = direction != 0 && CanShortVideoStep(page, direction);
        using var cts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        shortVideoTransitionCts = cts;
        var token = cts.Token;
        float height = (float)Math.Max(1, ShortVideoGesture.ActualHeight > 0 ? ShortVideoGesture.ActualHeight : ActualHeight);

        if (!canMove)
        {
            if (direction != 0 && (page.HasExecution || page.Session.HasOutput || page.Session.HasSession))
                page.NotifyNotice(direction > 0 ? "已经是最后一集" : "已经是第一集");
            shortVideoTransitionState = new ShortVideoTransitionState.Settling(0);
            try
            {
                float currentOffset = page.Session.VideoStage.StageOffsetY;
                if (Math.Abs(currentOffset) > 0.5f)
                {
                    int bounceMs = (int)Math.Clamp(Math.Round(200.0 * Math.Clamp(Math.Abs(currentOffset) / height, 0, 1)), 110, 200);
                    await AnimateShortVideoOffsetAsync(page, 0, bounceMs, token);
                }
            }
            catch (OperationCanceledException) when (token.IsCancellationRequested) { }
            finally
            {
                if (ReferenceEquals(shortVideoTransitionCts, cts))
                {
                    shortVideoTransitionCts = null;
                    if (ReferenceEquals(boundPage, page)) CancelShortVideoVisualTransition(page);
                }
            }
            return false;
        }

        // 0 ms non-blocking release: mute, record paused position, rotate logical slots, launch single animation + StepAsync in parallel.
        bool targetPrebuffered = page.Session.PreviewSlotDirections.Contains(direction);
        string? leavingMediaIdentity = page.Session.MediaIdentity;
        page.Session.MuteShortVideoOutputForSlide(leavingMediaIdentity);
        page.Session.RecordCurrentShortVideoPausedPosition(eofReached: false);
        var leavingSnap = shortVideoLeavingSnapshot ?? BuildCurrentSlotChromeSnapshot(page) with { ShowLoading = false, StatusText = "" };
        page.Session.VideoStage.BeginLogicalRotation(direction);
        shortVideoTransitionState = new ShortVideoTransitionState.Settling(direction);

        float targetOffset = -direction * height;
        double remaining = Math.Abs(targetOffset - page.Session.VideoStage.StageOffsetY);
        int durationMs = (int)Math.Clamp(Math.Round(240.0 * Math.Clamp(remaining / height, 0, 1)), 110, 240);

        TaskCompletionSource? firstFrameWait = null;
        if (!targetPrebuffered)
        {
            shortVideoLeavingMediaIdentity = leavingMediaIdentity;
            firstFrameWait = shortVideoPendingFirstFrame = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        }

        Task animTask = AnimateShortVideoOffsetAsync(page, targetOffset, durationMs, token);
        Task stepTask = ExecuteAsync(page, () => page.Session.StepAsync(page, direction > 0));

        try
        {
            await animTask;
            if (!targetPrebuffered && firstFrameWait is not null && !stepTask.IsCompleted &&
                ReferenceEquals(shortVideoTransitionCts, cts) && ReferenceEquals(boundPage, page))
            {
                TryCompletePendingShortVideoFirstFrame(page);
                if (!firstFrameWait.Task.IsCompleted)
                    await Task.WhenAny(firstFrameWait.Task, stepTask).WaitAsync(token);
            }
            if (ReferenceEquals(shortVideoTransitionCts, cts))
            {
                shortVideoTransitionCts = null;
                if (ReferenceEquals(boundPage, page)) FinishShortVideoVisualNormalization(page, leavingSnap);
            }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested)
        {
            return false;
        }
        finally
        {
            if (ReferenceEquals(shortVideoPendingFirstFrame, firstFrameWait))
            {
                shortVideoPendingFirstFrame = null;
                shortVideoLeavingMediaIdentity = null;
            }
        }

        await stepTask;
        if (ReferenceEquals(boundPage, page) && shortVideoTransitionState is ShortVideoTransitionState.Idle)
            UpdatePlayerState();
        return true;
    }

    internal object DebugShortVideoPagerSnapshot()
    {
        var stage = boundPage?.Session.VideoStage;
        return new
        {
            state = shortVideoTransitionState switch
            {
                ShortVideoTransitionState.Dragging => "dragging",
                ShortVideoTransitionState.Settling => "settling",
                _ => "idle"
            },
            previewSlotDirections = boundPage?.Session.PreviewSlotDirections ?? [],
            stageOffsetY = stage is not null ? Math.Round(stage.StageOffsetY, 2) : 0.0,
            slotTitles = stage is null ? null : new
            {
                previous = stage.PreviousSlotTitle,
                current = stage.CurrentSlotTitle,
                next = stage.NextSlotTitle
            }
        };
    }

    internal async Task<object> DebugShortVideoSwipeAsync(double deltaRatio, string phase = "full",
        string input = "drag", int? explicitDirection = null, CancellationToken token = default)
    {
        token.ThrowIfCancellationRequested();
        if (boundPage is not { ShortVideo: true } page)
            throw new InvalidOperationException("Film player is not in short-video mode.");
        string normalizedPhase = string.IsNullOrWhiteSpace(phase) ? "full" : phase.Trim().ToLowerInvariant();
        string normalizedInput = string.IsNullOrWhiteSpace(input) ? "drag" : input.Trim().ToLowerInvariant();
        if (normalizedPhase is not ("full" or "begin" or "move" or "end" or "cancel"))
            throw new ArgumentException($"Unsupported short-video swipe phase '{phase}'.");
        if (normalizedInput is not ("drag" or "wheel"))
            throw new ArgumentException($"Unsupported short-video swipe input '{input}'.");

        double height = ShortVideoGesture.ActualHeight > 0 ? ShortVideoGesture.ActualHeight : Math.Max(240, ActualHeight);
        double threshold = Math.Max(48, height * .2);
        var stage = page.Session.VideoStage;

        if (normalizedInput == "wheel")
        {
            int wheelDir = explicitDirection ?? (deltaRatio < 0 ? 1 : deltaRatio > 0 ? -1 : 1);
            bool wheelCanMove = wheelDir != 0 && CanShortVideoStep(page, wheelDir);
            bool previewBound = wheelDir != 0 && page.Session.PreviewSlotDirections.Contains(wheelDir);
            bool wheelCommitted = await AnimateShortVideoStepAsync(wheelDir, token);
            return BuildResult(wheelCanMove, wheelCommitted, wheelDir, 0, previewBound);
        }

        if (normalizedPhase == "begin")
        {
            if (shortVideoTransitionState is ShortVideoTransitionState.Settling)
            {
                shortVideoTransitionCts?.Cancel();
                shortVideoTransitionCts = null;
                FinishShortVideoVisualNormalization(page, shortVideoLeavingSnapshot);
            }
            shortVideoTransitionState = new ShortVideoTransitionState.Dragging();
            shortVideoDragging = true;
            EnterShortVideoVisualTransition(page);
            int dir = explicitDirection ?? (deltaRatio < 0 ? 1 : deltaRatio > 0 ? -1 : 0);
            bool canMove = dir != 0 && CanShortVideoStep(page, dir);
            return BuildResult(canMove, committed: false, dir, 0, dir != 0 && page.Session.PreviewSlotDirections.Contains(dir));
        }

        if (normalizedPhase == "move")
        {
            if (shortVideoTransitionState is ShortVideoTransitionState.Idle)
            {
                shortVideoTransitionState = new ShortVideoTransitionState.Dragging();
                shortVideoDragging = true;
                EnterShortVideoVisualTransition(page);
            }
            double delta = deltaRatio * height;
            int dir = delta < 0 ? 1 : delta > 0 ? -1 : 0;
            bool canMove = dir != 0 && CanShortVideoStep(page, dir);
            double applied = canMove ? delta : delta * .25;
            SetShortVideoOffset(page, (float)applied);
            return BuildResult(canMove, committed: false, dir, applied, dir != 0 && page.Session.PreviewSlotDirections.Contains(dir));
        }

        if (normalizedPhase == "cancel")
        {
            shortVideoDragging = false;
            await AnimateShortVideoStepAsync(0, token);
            return BuildResult(canMove: false, committed: false, direction: 0, delta: 0, previewBound: false);
        }

        if (normalizedPhase == "end")
        {
            double currentOffset = stage.StageOffsetY;
            shortVideoDragging = false;
            int dir = explicitDirection ?? (Math.Abs(currentOffset) >= threshold ? (currentOffset < 0 ? 1 : -1) : 0);
            bool canMove = dir != 0 && CanShortVideoStep(page, dir);
            bool previewBound = dir != 0 && page.Session.PreviewSlotDirections.Contains(dir);
            bool committed = await AnimateShortVideoStepAsync(dir, token);
            return BuildResult(canMove, committed, dir, currentOffset, previewBound);
        }

        // Default "full" swipe: begin -> move(deltaRatio) -> end
        {
            if (shortVideoTransitionState is ShortVideoTransitionState.Settling)
            {
                shortVideoTransitionCts?.Cancel();
                shortVideoTransitionCts = null;
                FinishShortVideoVisualNormalization(page, shortVideoLeavingSnapshot);
            }
            shortVideoTransitionState = new ShortVideoTransitionState.Dragging();
            shortVideoDragging = true;
            EnterShortVideoVisualTransition(page);
            double delta = deltaRatio * height;
            int dir = explicitDirection ?? (Math.Abs(delta) >= threshold ? (delta < 0 ? 1 : -1) : 0);
            int visualDir = dir != 0 ? dir : (delta < 0 ? 1 : delta > 0 ? -1 : 0);
            bool canMove = dir != 0 && CanShortVideoStep(page, dir);
            bool previewBound = dir != 0 && page.Session.PreviewSlotDirections.Contains(dir);
            SetShortVideoOffset(page, (float)(visualDir != 0 && CanShortVideoStep(page, visualDir) ? delta : delta * .25));
            shortVideoDragging = false;
            bool committed = await AnimateShortVideoStepAsync(dir, token);
            return BuildResult(canMove, committed, dir, delta, previewBound);
        }

        object BuildResult(bool canMove, bool committed, int direction, double delta, bool previewBound) => new
        {
            transitionState = shortVideoTransitionState switch
            {
                ShortVideoTransitionState.Dragging => "dragging",
                ShortVideoTransitionState.Settling => "settling",
                _ => "idle"
            },
            phase = normalizedPhase,
            input = normalizedInput,
            canMove,
            committed,
            rolledBack = !committed && normalizedPhase is "full" or "end" or "cancel",
            direction = direction > 0 ? "next" : direction < 0 ? "previous" : null,
            stageOffsetY = Math.Round(stage.StageOffsetY, 2),
            currentSlotChromeVisible = stage.IsCurrentSlotChromeVisible,
            interactiveChromeHiddenDuringDrag = shortVideoInteractiveChromeHiddenDuringDrag &&
                (shortVideoTransitionState is not ShortVideoTransitionState.Idle ? ShortVideoChrome.Visibility == Visibility.Collapsed : true),
            floatingMenusClosed = shortVideoFloatingMenusClosed,
            previewSurfaceBound = previewBound,
            currentSlotTitle = stage.CurrentSlotTitle,
            previousSlotTitle = stage.PreviousSlotTitle,
            nextSlotTitle = stage.NextSlotTitle,
            animationStages = 1,
            delta = Math.Round(delta, 2),
            threshold = Math.Round(threshold, 2),
            episode = page.SelectedEpisode?.Title,
            resumedPosition = page.Session.HasOutput ? Math.Round(page.Session.Position, 3) : (double?)null
        };
    }
}
