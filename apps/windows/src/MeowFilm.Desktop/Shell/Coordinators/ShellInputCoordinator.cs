using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.System;

namespace MeowFilm.Desktop;

internal sealed class ShellInputCoordinator(ShellWindow shell)
{
    public void OnGotKeyboardFocus()
    {
        if (shell.Modules.CurrentSession is { } current && DesktopVisual.ContainsFocus(current.MainHost))
            current.ContentFocus = DesktopVisual.Focused(shell.Root);
    }

    public void OnSearchKeyDown(KeyRoutedEventArgs e)
    {
        if (e.Handled) return;
        if (e.Key is VirtualKey.Down or VirtualKey.Up)
        {
            if (shell.SearchCoordinator.IsComposing) return;
            e.Handled = shell.SearchCoordinator.MoveHighlight(e.Key == VirtualKey.Down ? 1 : -1);
            return;
        }
        if (e.Key != VirtualKey.Enter || shell.SearchCoordinator.IsComposing) return;
        if (shell.SearchCoordinator.HighlightedQuery is { } highlighted && DesktopVisual.Modifiers == VirtualKeyModifiers.None)
        {
            shell.SearchCoordinator.SelectHistory(highlighted);
            e.Handled = true;
            return;
        }
        e.Handled = TrySubmitSearch(DesktopVisual.Modifiers, shell.SearchCoordinator.IsComposing);
    }

    public bool TrySubmitSearch(VirtualKeyModifiers modifiers, bool composing)
    {
        if (shell.IsClosing || composing || modifiers != VirtualKeyModifiers.None || !shell.SearchBox.IsEnabled) return false;
        shell.RunUiAction(SearchAsync);
        return true;
    }

    public Task SearchAsync()
    {
        shell.SearchCoordinator.CloseHistory();
        if (!shell.IsClosing && shell.Modules.CurrentSession is { IsSettingsOpen: false } && shell.SearchCoordinator.SearchPage is { } searchPage &&
            shell.SearchBox.IsEnabled && !string.IsNullOrWhiteSpace(shell.SearchBox.Text) &&
            shell.SearchTargetPicker.SelectedValue is string target)
        {
            string query = shell.SearchBox.Text.Trim();
            var page = shell.Modules.Pages.Single(item => ReferenceEquals(item.Page, searchPage));
            page.SearchDraft = shell.SearchBox.Text;
            shell.SearchCoordinator.RecordHistory(query);
            return shell.Modules.ActivatePageAsync(page, token => searchPage.SubmitAsync(query, target, token));
        }
        if (shell.Modules.CurrentSession is not { } current || current.IsSettingsOpen ||
            shell.SearchCoordinator.OwnerSession is not { } owner || !shell.SearchBox.IsEnabled ||
            string.IsNullOrWhiteSpace(shell.SearchBox.Text)) return Task.CompletedTask;
        string word = shell.SearchBox.Text.Trim();
        shell.SearchCoordinator.RecordHistory(word);
        owner.SearchDrafts[owner.ActiveSearchKey] = shell.SearchBox.Text;
        owner.IsSettingsOpen = false;
        shell.Modules.SettingsReturn = null;
        if (shell.Modules.CurrentPage is not null || !ReferenceEquals(current, owner))
            shell.Modules.PreparePresentation(owner, applyPresentation: false);
        return shell.Modules.RunRequestAsync(new(owner, new(word, IsSearch: true)));
    }

    public void OnPreviewKeyDown(KeyRoutedEventArgs e)
    {
        if (e.Handled || shell.MediaControls?.IsRecording == true) return;
        if (e.Key == VirtualKey.Escape && DesktopVisual.Modifiers == VirtualKeyModifiers.None)
        {
            if (shell.SearchCoordinator.IsHistoryOpen)
            {
                shell.SearchCoordinator.CloseHistory();
                e.Handled = true;
                return;
            }
            if (DropdownPlacement.ActiveComboBox is { IsDropDownOpen: true } combo)
            {
                combo.IsDropDownOpen = false;
                e.Handled = true;
                return;
            }
            if (DropdownPlacement.ActiveSearchScope is { IsDropDownOpen: true } scope)
            {
                scope.Close();
                e.Handled = true;
                return;
            }
        }
        if (shell.ActiveModalHost is { } activeModal)
        {
            if (e.Key == VirtualKey.Escape && HasOpenPopup())
            {
                ProtectModalKeyboard(activeModal, e);
                return;
            }
            if (!activeModal.HandleEscape(e)) ProtectModalKeyboard(activeModal, e);
            if (e.Key is VirtualKey.F or VirtualKey.K && DesktopVisual.Modifiers == VirtualKeyModifiers.Control ||
                e.Key is VirtualKey.Left or VirtualKey.Right && DesktopVisual.Modifiers == VirtualKeyModifiers.Menu)
                e.Handled = true;
            return;
        }
        if (shell.IsClosing) return;
        e.Handled = TryExecuteShortcut(e.Key, DesktopVisual.Modifiers);
    }

    public bool TryExecuteShortcut(VirtualKey key, VirtualKeyModifiers modifiers)
    {
        if (key == VirtualKey.Escape && modifiers == VirtualKeyModifiers.None &&
            DropdownPlacement.ActiveSearchScope is { IsDropDownOpen: true } scope)
        {
            scope.Close();
            return true;
        }
        if (shell.IsClosing || shell.IsAnyModalOpen) return false;
        if (key == VirtualKey.Escape && (DesktopVisual.Focused(shell.Root) is Slider || HasOpenPopup())) return false;
        if (key is VirtualKey.F or VirtualKey.K && modifiers == VirtualKeyModifiers.Control &&
            !shell.Surfaces.Detail.IsOpen &&
            shell.SearchInput.Visibility == Visibility.Visible && shell.SearchBox.IsEnabled)
        {
            shell.SearchBox.Focus(FocusState.Programmatic);
            shell.SearchBox.SelectAll();
            return true;
        }
        if (key == VirtualKey.Left && modifiers == VirtualKeyModifiers.Menu)
        {
            shell.RunUiAction(shell.Modules.GoBackAsync);
            return true;
        }
        if (key == VirtualKey.Right && modifiers == VirtualKeyModifiers.Menu)
        {
            shell.RunUiAction(shell.Modules.GoForwardAsync);
            return true;
        }
        if (key == VirtualKey.Escape && modifiers == VirtualKeyModifiers.None && (shell.State.IsBusy && shell.State.IsInteractive))
        {
            shell.CancelFromUi();
            return true;
        }
        if (key == VirtualKey.Escape && modifiers == VirtualKeyModifiers.None &&
            (shell.Surfaces.Queue.IsOpen || shell.Surfaces.Detail.IsOpen))
        {
            shell.RunUiAction(shell.Modules.GoBackAsync);
            return true;
        }
        return false;
    }

    public void OnPreviewKeyUp(KeyRoutedEventArgs e)
    {
        if (shell.ActiveModalHost is { } activeModal)
            ProtectModalKeyboard(activeModal, e);
    }

    private bool HasOpenPopup() => shell.Root.XamlRoot is { } xamlRoot &&
        VisualTreeHelper.GetOpenPopupsForXamlRoot(xamlRoot).Any(popup => popup.IsOpen && popup.Child is not ToolTip);

    private static void ProtectModalKeyboard(DesktopModalHost modal, KeyRoutedEventArgs e)
    {
        if (e.OriginalSource is not DependencyObject target ||
            !DesktopVisual.Contains(modal, target)) e.Handled = true;
    }
}
