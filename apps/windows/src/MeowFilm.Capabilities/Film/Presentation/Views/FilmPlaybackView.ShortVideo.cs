using System.Numerics;
using Microsoft.UI.Composition;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Hosting;
using Microsoft.UI.Xaml.Input;

namespace MeowFilm.Capabilities;

public partial class FilmPlaybackView
{
    private bool shortVideoDragging;
    private uint shortVideoPointerId;
    private double shortVideoDragStartY;
    private Visual? shortVideoStageVisual;

    private Visual ShortVideoVisual => shortVideoStageVisual ??= ElementCompositionPreview.GetElementVisual(ShortVideoStage);

    private void ShortVideoStage_PointerWheelChanged(object sender, PointerRoutedEventArgs e) => ShortVideo_Wheel(sender, e);

    private void ShortVideo_PointerPressed(object sender, PointerRoutedEventArgs e)
    {
        if (boundPage is not { ShortVideo: true } || !e.GetCurrentPoint(ShortVideoGesture).IsInContact) return;
        shortVideoDragging = true;
        shortVideoPointerId = e.Pointer.PointerId;
        shortVideoDragStartY = e.GetCurrentPoint(ShortVideoGesture).Position.Y;
        ShortVideoGesture.CapturePointer(e.Pointer);
        e.Handled = true;
    }

    private void ShortVideo_PointerMoved(object sender, PointerRoutedEventArgs e)
    {
        if (!shortVideoDragging || e.Pointer.PointerId != shortVideoPointerId) return;
        var point = e.GetCurrentPoint(ShortVideoGesture);
        var delta = point.Position.Y - shortVideoDragStartY;
        ShortVideoVisual.Offset = new Vector3(0, (float)delta, 0);
        e.Handled = true;
    }

    private async void ShortVideo_PointerReleased(object sender, PointerRoutedEventArgs e)
    {
        if (!shortVideoDragging || e.Pointer.PointerId != shortVideoPointerId) return;
        var delta = e.GetCurrentPoint(ShortVideoGesture).Position.Y - shortVideoDragStartY;
        shortVideoDragging = false;
        ShortVideoGesture.ReleasePointerCapture(e.Pointer);
        e.Handled = true;
        int direction = Math.Abs(delta) >= Math.Max(48, ShortVideoGesture.ActualHeight * .2) ? (delta < 0 ? 1 : -1) : 0;
        if (direction == 0) { AnimateShortVideoOffset(0); return; }
        await AnimateShortVideoOffsetAsync((float)(direction * -ShortVideoGesture.ActualHeight));
        if (boundPage is { ShortVideo: true } page && !page.PlayerBusy && !page.Session.IsTransitioning)
            await ExecuteAsync(page, () => page.Session.StepAsync(page, direction > 0));
        ShortVideoVisual.Offset = new Vector3(0, (float)(direction * ShortVideoGesture.ActualHeight), 0);
        await AnimateShortVideoOffsetAsync(0);
    }

    private void ShortVideo_PointerCaptureLost(object sender, PointerRoutedEventArgs e)
    {
        if (!shortVideoDragging) return;
        shortVideoDragging = false;
        AnimateShortVideoOffset(0);
    }

    private void AnimateShortVideoOffset(float offset)
    {
        ShortVideoVisual.StopAnimation("Offset");
        ShortVideoVisual.Offset = new Vector3(0, offset, 0);
    }

    private Task AnimateShortVideoOffsetAsync(float offset)
    {
        var compositor = ShortVideoVisual.Compositor;
        var animation = compositor.CreateVector3KeyFrameAnimation();
        animation.InsertKeyFrame(1f, new Vector3(0, offset, 0), compositor.CreateCubicBezierEasingFunction(new Vector2(.22f, 1f), new Vector2(.36f, 1f)));
        animation.Duration = TimeSpan.FromMilliseconds(240);
        ShortVideoVisual.StartAnimation("Offset", animation);
        return Task.Delay(animation.Duration);
    }

    private async Task AnimateShortVideoStepAsync(bool next)
    {
        if (boundPage is not { ShortVideo: true } page || page.PlayerBusy || page.Session.IsTransitioning) return;
        double height = Math.Max(1, ShortVideoGesture.ActualHeight);
        await AnimateShortVideoOffsetAsync((float)(next ? -height : height));
        await ExecuteAsync(page, () => page.Session.StepAsync(page, next));
        ShortVideoVisual.Offset = new Vector3(0, (float)(next ? height : -height), 0);
        await AnimateShortVideoOffsetAsync(0);
    }

    internal async Task<object> DebugShortVideoSwipeAsync(double deltaRatio, CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (boundPage is not { ShortVideo: true } page)
            throw new InvalidOperationException("Film player is not in short-video mode.");
        double height = ShortVideoGesture.ActualHeight > 0 ? ShortVideoGesture.ActualHeight : Math.Max(240, ActualHeight);
        double delta = deltaRatio * height;
        double threshold = Math.Max(48, height * .2);
        ShortVideoVisual.Offset = new Vector3(0, (float)delta, 0);
        int direction = Math.Abs(delta) >= threshold ? (delta < 0 ? 1 : -1) : 0;
        if (direction == 0)
        {
            await AnimateShortVideoOffsetAsync(0);
            return new
            {
                committed = false,
                rolledBack = true,
                delta = Math.Round(delta, 2),
                threshold = Math.Round(threshold, 2),
                episode = page.SelectedEpisode?.Title
            };
        }
        await AnimateShortVideoOffsetAsync((float)(direction * -height));
        if (!page.PlayerBusy && !page.Session.IsTransitioning)
            await ExecuteAsync(page, () => page.Session.StepAsync(page, direction > 0));
        ShortVideoVisual.Offset = new Vector3(0, (float)(direction * height), 0);
        await AnimateShortVideoOffsetAsync(0);
        return new
        {
            committed = true,
            rolledBack = false,
            direction = direction > 0 ? "next" : "previous",
            delta = Math.Round(delta, 2),
            threshold = Math.Round(threshold, 2),
            episode = page.SelectedEpisode?.Title
        };
    }
}
