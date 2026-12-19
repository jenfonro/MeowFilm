using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace MeowFilm.Desktop;

public enum ManagementStatusTone { Neutral, Success, Warning, Info, Failure }

public sealed class ManagementStatus : Button
{
    public static readonly DependencyProperty ToneProperty = DependencyProperty.Register(
        nameof(Tone), typeof(ManagementStatusTone), typeof(ManagementStatus), new PropertyMetadata(ManagementStatusTone.Neutral, (owner, _) => ((ManagementStatus)owner).ApplyTone()));
    public static readonly DependencyProperty IsInteractiveProperty = DependencyProperty.Register(
        nameof(IsInteractive), typeof(bool), typeof(ManagementStatus), new PropertyMetadata(false, (owner, _) => ((ManagementStatus)owner).ApplyInteractive()));

    public ManagementStatusTone Tone { get => (ManagementStatusTone)GetValue(ToneProperty); set => SetValue(ToneProperty, value); }
    public bool IsInteractive { get => (bool)GetValue(IsInteractiveProperty); set => SetValue(IsInteractiveProperty, value); }

    public ManagementStatus()
    {
        if (DesktopVisual.TryAppStyle("MeowFilm.ManagementStatus") is { } style) Style = style;
        ApplyInteractive();
        Loaded += (_, _) => { ApplyTone(); ApplyInteractive(); };
        ActualThemeChanged += (_, _) => ApplyTone();
    }

    private void ApplyTone()
    {
        (string foreground, string background) = Tone switch
        {
            ManagementStatusTone.Success => ("StatusSuccessForeground", "StatusSuccessBackground"),
            ManagementStatusTone.Warning => ("StatusWarningForeground", "StatusWarningBackground"),
            ManagementStatusTone.Info => ("StatusInfoForeground", "StatusInfoBackground"),
            ManagementStatusTone.Failure => ("StatusFailureForeground", "StatusFailureBackground"),
            _ => ("StatusNeutralForeground", "StatusNeutralBackground")
        };
        Foreground = (Brush)DesktopVisual.Resource(this, "MeowFilm.Brush." + foreground);
        Background = (Brush)DesktopVisual.Resource(this, "MeowFilm.Brush." + background);
    }

    private void ApplyInteractive()
    {
        IsHitTestVisible = IsInteractive;
        IsTabStop = IsInteractive;
        DesktopCursor.SetShape(this, IsInteractive ? DesktopCursorShape.Hand : DesktopCursorShape.Default);
    }

    public ManagementStatus(string text, ManagementStatusTone tone = ManagementStatusTone.Neutral, Action? details = null) : this()
    {
        Content = text; Tone = tone;
        IsInteractive = details is not null;
        if (details is not null) Click += (_, _) => details();
    }
}
