namespace MeowFilm.Capabilities;

public sealed partial class NovelBookSession
{
    internal bool HasAcceptedPayment(NovelBook book, NovelSource source) => AcceptedPurchase(book, source) is not null;
}
