using MeowFilm.Core.Debug;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.System;

namespace MeowFilm.Desktop;

internal sealed partial class DesktopModalDialogView : UserControl, IDesktopDebugModal
{
    private readonly DesktopDialogRequest request;
    private readonly Action<FrameworkElement> closeSurface;
    private Action<bool>? primaryEnabledHandler;
    private DesktopDialogResult outcome = DesktopDialogResult.None;
    private bool busy;

    internal DesktopDialogResult Result => outcome;
    internal bool IsBusy => busy;

    internal DesktopModalDialogView(DesktopDialogRequest request, Action<FrameworkElement> closeSurface)
    {
        this.request = request;
        this.closeSurface = closeSurface;
        InitializeComponent();

        Width = request.Width;
        MinWidth = request.MinWidth;
        MaxWidth = request.MaxWidth;

        if (!string.IsNullOrWhiteSpace(request.Title))
        {
            HeadingText.Text = request.Title;
            HeadingText.Visibility = Visibility.Visible;
            AutomationProperties.SetName(this, request.Title);
        }

        UIElement? body = request.Content;
        if (body is null && !string.IsNullOrWhiteSpace(request.Message))
            body = new TextBlock { Text = request.Message, TextWrapping = TextWrapping.Wrap };
        if (body is not null)
        {
            BodyScroller.Content = body;
            BodyScroller.Visibility = Visibility.Visible;
        }

        if (!string.IsNullOrWhiteSpace(request.CloseButtonText))
        {
            CloseButton.Content = request.CloseButtonText;
            CloseButton.Visibility = Visibility.Visible;
        }

        if (!string.IsNullOrWhiteSpace(request.SecondaryButtonText))
        {
            SecondaryButton.Content = request.SecondaryButtonText;
            SecondaryButton.Visibility = Visibility.Visible;
        }

        if (!string.IsNullOrWhiteSpace(request.PrimaryButtonText))
        {
            PrimaryButton.Content = request.PrimaryButtonText;
            PrimaryButton.IsEnabled = request.IsPrimaryEnabled;
            PrimaryButton.Visibility = Visibility.Visible;
            primaryEnabledHandler = enabled => { if (!busy) PrimaryButton.IsEnabled = enabled; };
            request.PrimaryEnabledChanged += primaryEnabledHandler;
        }
    }

    internal void FocusInitial()
    {
        Button? closeBtn = CloseButton.Visibility == Visibility.Visible ? CloseButton : null;
        Button? secondaryBtn = SecondaryButton.Visibility == Visibility.Visible ? SecondaryButton : null;
        Button? primaryBtn = PrimaryButton.Visibility == Visibility.Visible ? PrimaryButton : null;
        var target = request.DefaultButton switch
        {
            DesktopDialogDefaultButton.Primary => primaryBtn,
            DesktopDialogDefaultButton.Secondary => secondaryBtn,
            DesktopDialogDefaultButton.Close => closeBtn,
            _ => null
        } ?? primaryBtn ?? closeBtn ?? secondaryBtn;
        target?.Focus(FocusState.Programmatic);
    }

    internal void Detach()
    {
        if (primaryEnabledHandler is not null)
        {
            request.PrimaryEnabledChanged -= primaryEnabledHandler;
            primaryEnabledHandler = null;
        }
    }

    private void OnCloseClick(object sender, RoutedEventArgs e)
    {
        if (busy) return;
        outcome = DesktopDialogResult.None;
        closeSurface(this);
    }

    private void OnSecondaryClick(object sender, RoutedEventArgs e)
    {
        if (busy) return;
        outcome = DesktopDialogResult.Secondary;
        closeSurface(this);
    }

    private void OnPrimaryClick(object sender, RoutedEventArgs e) => _ = InvokePrimaryAsync();

    private async Task InvokePrimaryAsync()
    {
        if (busy || !request.IsPrimaryEnabled) return;
        if (request.OnPrimaryAsync is not null)
        {
            busy = true;
            ErrorSlot.Text = "";
            ErrorSlot.Visibility = Visibility.Collapsed;
            ErrorSlot.Margin = new Thickness(0);
            DesktopButton.SetIsBusy(PrimaryButton, true);
            SecondaryButton.IsEnabled = false;
            CloseButton.IsEnabled = false;
            DismissButton.IsEnabled = false;
            try
            {
                if (!await request.OnPrimaryAsync()) return;
            }
            catch (OperationCanceledException) { return; }
            catch (Exception)
            {
                ErrorSlot.Text = "操作失败，请重试";
                ErrorSlot.Visibility = Visibility.Visible;
                ErrorSlot.Margin = new Thickness(0, 14, 0, 0);
                return;
            }
            finally
            {
                busy = false;
                DesktopButton.SetIsBusy(PrimaryButton, false);
                PrimaryButton.IsEnabled = request.IsPrimaryEnabled;
                SecondaryButton.IsEnabled = true;
                CloseButton.IsEnabled = true;
                DismissButton.IsEnabled = true;
            }
        }
        outcome = DesktopDialogResult.Primary;
        closeSurface(this);
    }

    private void OnSurfaceKeyDown(object sender, KeyRoutedEventArgs args)
    {
        if (args.Key != VirtualKey.Enter || busy) return;
        if (args.OriginalSource is TextBox { AcceptsReturn: true }) return;
        if (args.OriginalSource is TextBox && request.DefaultButton == DesktopDialogDefaultButton.Close) return;
        if (args.OriginalSource is Button) return;
        switch (request.DefaultButton)
        {
            case DesktopDialogDefaultButton.Primary when PrimaryButton.Visibility == Visibility.Visible && PrimaryButton.IsEnabled:
                args.Handled = true;
                _ = InvokePrimaryAsync();
                break;
            case DesktopDialogDefaultButton.Secondary when SecondaryButton.Visibility == Visibility.Visible && SecondaryButton.IsEnabled:
                args.Handled = true;
                outcome = DesktopDialogResult.Secondary;
                closeSurface(this);
                break;
            case DesktopDialogDefaultButton.Close when CloseButton.Visibility == Visibility.Visible && CloseButton.IsEnabled:
                args.Handled = true;
                outcome = DesktopDialogResult.None;
                closeSurface(this);
                break;
        }
    }
    DesktopDebugDialogDescription IDesktopDebugModal.DescribeDebugDialog()
    {
        var buttons = new List<DesktopDebugButton>();
        if (!string.IsNullOrEmpty(request.CloseButtonText)) buttons.Add(new(request.CloseButtonText, "close", !busy));
        if (!string.IsNullOrEmpty(request.SecondaryButtonText)) buttons.Add(new(request.SecondaryButtonText, "secondary", !busy));
        if (!string.IsNullOrEmpty(request.PrimaryButtonText)) buttons.Add(new(request.PrimaryButtonText, "primary", !busy && request.IsPrimaryEnabled));
        var checkBoxes = FindCheckBoxes(request.Content).ToArray();
        string state = checkBoxes.Length == 0 ? request.Message ?? "" : string.Join("; ", checkBoxes.Select((box, index) => $"{index}:{(box.Content?.ToString() ?? "选项")}={(box.IsChecked == true ? "true" : "false")}"));
        return new("channel-dialog", "channel-dialog", request.Title, state, this, buttons.ToArray());
    }
    async Task<object> IDesktopDebugModal.HandleDebugActionAsync(string action)
    {
        if (busy) throw DebugApiException.InvalidState("Dialog is busy.");
        switch (action)
        {
            case "cancel": case "dismiss": case "close": outcome = DesktopDialogResult.None; closeSurface(this); break;
            case "secondary": outcome = DesktopDialogResult.Secondary; closeSurface(this); break;
            case "confirm": case "primary":
                if (!request.IsPrimaryEnabled) throw DebugApiException.InvalidState("Primary action is disabled.");
                await InvokePrimaryAsync(); break;
            default:
                if (action.StartsWith("toggle:", StringComparison.Ordinal) && int.TryParse(action.AsSpan(7), out int index))
                {
                    var boxes = FindCheckBoxes(request.Content).ToArray();
                    if ((uint)index >= (uint)boxes.Length) throw DebugApiException.InvalidArgument("Checkbox index is invalid.");
                    boxes[index].IsChecked = boxes[index].IsChecked != true;
                    break;
                }
                throw DebugApiException.InvalidArgument($"Unsupported dialog action '{action}'.");
        }
        return new { dialog = "channel-dialog", action };
    }
    private static IEnumerable<CheckBox> FindCheckBoxes(DependencyObject? root)
    {
        if (root is null) yield break;
        if (root is CheckBox checkBox) yield return checkBox;
        int count = Microsoft.UI.Xaml.Media.VisualTreeHelper.GetChildrenCount(root);
        for (int i = 0; i < count; i++)
            foreach (var child in FindCheckBoxes(Microsoft.UI.Xaml.Media.VisualTreeHelper.GetChild(root, i))) yield return child;
    }
}
