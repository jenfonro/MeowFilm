using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Desktop;

public sealed partial class ManagementRowView : Grid
{
    private ContentPresenter? templatePresenter;
    private ManagementList? owner;
    private ManagementRowState? state;
    private ManagementRow? renderedRow;
    private bool? detailFailed;
    private bool? roundCheck;
    private bool observing;

    public ManagementRowView()
    {
        InitializeComponent();
        DataContextChanged += (_, _) => Bind();
        Loaded += (_, _) => Bind();
        Unloaded += (_, _) => { if (IsLoaded) return; StopObserving(); if (owner is not null) owner.ColumnsChanged -= SyncColumns; owner = null; };
    }

    private void SyncColumns()
    {
        UpdateRowCheckStyle();
        if (templatePresenter is not null) ApplyTemplateColumns();
        else owner?.ApplyColumns(this);
    }

    private void ApplyTemplateColumns()
    {
        while (ColumnDefinitions.Count > 2) ColumnDefinitions.RemoveAt(ColumnDefinitions.Count - 1);
        if (ColumnDefinitions.Count == 0) ColumnDefinitions.Add(new() { Width = new(48) });
        else { ColumnDefinitions[0].Width = new(48); ColumnDefinitions[0].MinWidth = 0; ColumnDefinitions[0].MaxWidth = double.PositiveInfinity; }
        if (ColumnDefinitions.Count < 2) ColumnDefinitions.Add(new() { Width = new(1, GridUnitType.Star) });
        else { ColumnDefinitions[1].Width = new(1, GridUnitType.Star); ColumnDefinitions[1].MinWidth = 0; ColumnDefinitions[1].MaxWidth = double.PositiveInfinity; }
    }

    private void StopObserving()
    {
        if (!observing || state is null) return;
        state.RowChanged -= UpdateRow; state.SelectionChanged -= UpdateSelection; observing = false;
    }

    private void Bind()
    {
        var next = DataContext as ManagementRowState;
        if (!ReferenceEquals(state, next))
        {
            StopObserving();
            if (!ReferenceEquals(owner, next?.Owner)) { if (owner is not null) owner.ColumnsChanged -= SyncColumns; owner = null; }
            state = next;
            renderedRow = null;
            if (next is null)
            {
                ClearTemplate();
                SetDefaultVisible(false);
                detailFailed = null;
                return;
            }
        }
        if (state is null) return;
        if (IsLoaded && !observing) { state.RowChanged += UpdateRow; state.SelectionChanged += UpdateSelection; observing = true; }
        if (IsLoaded && owner is null) { owner = state.Owner; owner.ColumnsChanged += SyncColumns; }
        if (templatePresenter is not null) ApplyTemplateColumns(); else state.Owner.ApplyColumns(this);
        UpdateRow(); UpdateSelection();
    }

    private void ClearTemplate()
    {
        if (templatePresenter is not null)
        {
            Children.Remove(templatePresenter);
            templatePresenter.Content = null;
            templatePresenter = null;
        }
    }

    private void SetDefaultVisible(bool visible)
    {
        var visibility = visible ? Visibility.Visible : Visibility.Collapsed;
        DefaultText.Visibility = EnabledSwitch.Visibility = EditButton.Visibility = MoreButton.Visibility = visibility;
    }

    private void UpdateSelection()
    {
        if (state is not null) RowCheck.IsChecked = state.Selected;
    }

    private void UpdateRowCheckStyle()
    {
        if (state is null || roundCheck == state.Owner.UsesRoundCheck) return;
        roundCheck = state.Owner.UsesRoundCheck;
        RowCheck.Style = DesktopVisual.TryAppStyle(roundCheck.Value ? "MeowFilm.ManagementCheck.Round" : "MeowFilm.ManagementCheck");
    }

    private void UpdateRow()
    {
        if (state is null) return;
        var row = state.Row;
        var before = renderedRow; renderedRow = row;
        UpdateRowCheckStyle();
        if (before is null || before.Title != row.Title) AutomationProperties.SetName(RowCheck, "选择 " + row.Title);
        bool useTemplate = state.Owner.RowTemplate is not null && row.Item is not null;
        if (useTemplate)
        {
            SetDefaultVisible(false);
            if (templatePresenter is null)
            {
                templatePresenter = new ContentPresenter
                {
                    HorizontalAlignment = HorizontalAlignment.Stretch,
                    HorizontalContentAlignment = HorizontalAlignment.Stretch,
                    VerticalAlignment = VerticalAlignment.Center
                };
                SetColumn(templatePresenter, 1);
                SetColumnSpan(templatePresenter, 1);
                Children.Add(templatePresenter);
            }
            ApplyTemplateColumns();
            templatePresenter.ContentTemplate = state.Owner.RowTemplate;
            templatePresenter.Content = row.Item;
            return;
        }
        if (templatePresenter is not null)
        {
            ClearTemplate();
            before = null;
            detailFailed = null;
            state.Owner.ApplyColumns(this);
        }
        SetDefaultVisible(true);
        if (before is null || before.Title != row.Title)
        {
            TitleText.Text = row.Title;
            AutomationProperties.SetName(EnabledSwitch, "启用 " + row.Title);
            AutomationProperties.SetName(EditButton, "编辑 " + row.Title);
            AutomationProperties.SetName(MoreButton, row.Title + "更多操作");
        }
        if (before is null || before.Detail != row.Detail)
        {
            DetailText.Text = row.Detail;
            DetailText.Visibility = row.Detail.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        }
        if (detailFailed != row.Failed)
        {
            detailFailed = row.Failed;
            DetailText.Style = DesktopVisual.TryAppStyle(row.Failed ? "MeowFilm.ErrorText" : "MeowFilm.MutedText");
        }
        if (before is null || before.Enabled != row.Enabled) EnabledSwitch.IsChecked = row.Enabled;
        if (before is null || !ReferenceEquals(before.Menu, row.Menu)) MoreButton.ContextFlyout = row.Menu;
    }

    private void RowCheck_Click(object sender, RoutedEventArgs e) => state?.Select(RowCheck.IsChecked == true);
    private void EnabledSwitch_Click(object sender, RoutedEventArgs e)
    {
        if (state is null) return;
        bool next = EnabledSwitch.IsChecked == true;
        EnabledSwitch.IsChecked = state.Row.Enabled;
        state.Row.Toggle?.Invoke(next);
    }
    private void EditButton_Click(object sender, RoutedEventArgs e) => state?.Row.Edit?.Invoke();
    private void MoreButton_Click(object sender, RoutedEventArgs e) => ManagementList.OpenMenu(MoreButton);
}
