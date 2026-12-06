namespace MeowFilm.Core.Media;

public interface ICancellableMediaReadStream
{
    int Read(Span<byte> destination, CancellationToken cancellationToken);
}
