namespace MeowFilm.Capabilities;

public sealed partial class NovelReadingSurface
{
    // Layout lifecycle is intentionally kept as a separate partial surface for composition hosts.
    internal void AttachStageInput() => IsHitTestVisible = true;
}
