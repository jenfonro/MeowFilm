import Foundation
import MeowDebug
import MeowRuntime

public enum FilmSearchChannelState: String, Equatable, Sendable {
    case idle, loading, completed, unavailable, failed, cancelled
}

public enum FilmSearchError: Error, LocalizedError, Equatable, Sendable {
    case unavailable, closed, observationClosed, invalidResponse

    public var errorDescription: String? {
        switch self {
        case .unavailable: return "本地运行器不可用"
        case .closed: return "本地运行器已关闭"
        case .observationClosed: return "搜索状态连接已断开"
        case .invalidResponse: return "搜索结果格式无效"
        }
    }
}

/// Normalized clean search card projected by Node `film.search`.
public struct FilmSearchCard: Equatable, Sendable {
    public let id: String
    public let entry: FilmEntry
    public let sourceKind: String
    public let textBadge: String
    public let label: String

    public init(value: RuntimeValue) throws {
        let fields = try value.filmRequiredObject()
        let rawID = fields["selectionId"]?.filmRuleDisplayText ?? ""
        guard !rawID.isEmpty else { throw FilmSearchError.invalidResponse }
        id = rawID
        entry = try FilmEntry(value: value)
        sourceKind = fields["sourceKind"]?.filmText ?? ""
        textBadge = entry.textBadge
        label = entry.siteLabel
    }

    public func filmItem(imageURL: (String) -> URL?) -> FilmItem {
        let sourceID = sourceKind == "tmdb" ? "tmdb" : (entry.siteEntry?.sourceKey ?? "search")
        let itemID = entry.tmdb.map { String($0.id) } ?? id
        return FilmItem(
            sourceID: sourceID,
            id: itemID,
            title: entry.title,
            kind: entry.kind,
            posterURL: imageURL(entry.poster),
            posterFallbackURLs: entry.posters.dropFirst().compactMap(imageURL),
            subtitle: label,
            entry: entry
        )
    }
}

public struct FilmSearchSnapshot: Equatable, Sendable {
    public let sessionID: UUID
    public var query: String
    public let queryKey: String
    public var sequence: Int64 = -1
    public var siteState: FilmSearchChannelState = .idle
    public var metadataState: FilmSearchChannelState = .idle
    public var sitesCompleted: Int? = nil
    public var sitesTotal: Int? = nil
    public var metadataError: String? = nil
    public var loading = false
    public var hasMore = false
    public var noSources = false
    public var sourcesPending = false
    public var sourcesFingerprint = ""
    public var invalidated = false
    public var cards: [FilmSearchCard] = []
    public var rawCards: [FilmSearchCard] = []

    public var failed: Bool {
        !loading && cards.isEmpty && rawCards.isEmpty &&
            [.failed, .unavailable].contains(siteState) &&
            [.completed, .failed, .unavailable].contains(metadataState)
    }
}

extension FilmSearchSnapshot {
    func retainingDisplay(_ previous: Self) -> Self {
        var value = self
        value.cards = previous.cards
        value.rawCards = previous.rawCards
        return value
    }

    func retainingLoadingDisplay(_ previous: Self) -> Self {
        guard cards.isEmpty, rawCards.isEmpty,
              loading || sourcesPending ||
              ([.idle, .loading, .failed, .unavailable].contains(siteState) &&
               [.idle, .loading, .failed, .unavailable].contains(metadataState)) else { return self }
        return retainingDisplay(previous)
    }

    public init(value: RuntimeValue) throws {
        let fields = try value.filmRequiredObject()
        guard let id = UUID(uuidString: try fields.filmString("sessionId")),
              let sequence = fields["sequence"]?.filmInteger else { throw FilmSearchError.invalidResponse }
        sessionID = id
        query = try fields.filmString("query")
        queryKey = try fields.filmString("queryKey")
        self.sequence = Int64(sequence)
        siteState = FilmSearchChannelState(rawValue: fields["siteState"]?.filmText ?? "") ?? .idle
        metadataState = FilmSearchChannelState(rawValue: fields["metadataState"]?.filmText ?? "") ?? .idle
        sitesCompleted = fields["sitesCompleted"]?.filmInteger
        sitesTotal = fields["sitesTotal"]?.filmInteger
        metadataError = fields["metadataError"]?.filmText.flatMap { $0.isEmpty ? nil : $0 }
        loading = try fields.filmBool("loading")
        hasMore = try fields.filmBool("hasMore")
        noSources = try fields.filmBool("noSources")
        sourcesPending = (fields["sourcesPending"] == .bool(true))
        sourcesFingerprint = fields["sourcesFingerprint"]?.filmText ?? ""
        invalidated = (fields["invalidated"] == .bool(true))

        let rawCardArray = try fields.filmArray("cards")
        let parsedCards = rawCardArray.compactMap { item -> FilmSearchCard? in
            do { return try FilmSearchCard(value: item) }
            catch {
                DebugRuntime.logError(.search, sub: "card", event: "decode.card.skipped", error: error)
                return nil
            }
        }
        let rawListArray = try fields.filmArray("rawCards")
        let parsedRawCards = rawListArray.compactMap { item -> FilmSearchCard? in
            do { return try FilmSearchCard(value: item) }
            catch {
                DebugRuntime.logError(.search, sub: "card", event: "decode.rawCard.skipped", error: error)
                return nil
            }
        }
        guard (rawCardArray.isEmpty || !parsedCards.isEmpty) &&
              (rawListArray.isEmpty || !parsedRawCards.isEmpty) else {
            throw FilmSearchError.invalidResponse
        }
        cards = parsedCards
        rawCards = parsedRawCards
    }
}

#if os(iOS) || os(macOS)

/// Lightweight handoff from search results to detail/playback.
/// Node resolves all matched group members, raw-card site selection, and cross-query display attachments internally.
@MainActor
public final class FilmSearchContext {
    public let session: FilmSearchSession
    public let selectedCard: FilmSearchCard

    init(session: FilmSearchSession, card: FilmSearchCard) {
        self.session = session
        self.selectedCard = card
    }

    public var snapshot: FilmSearchSnapshot { session.snapshot }
    public var selectionID: String { selectedCard.id }

    public var card: FilmSearchCard {
        (snapshot.cards + snapshot.rawCards).first {
            $0.id.utf8.elementsEqual(selectionID.utf8)
        } ?? selectedCard
    }

    public func playbackRequest() -> FilmPlaybackRequest {
        let current = card
        return FilmPlaybackRequest(
            entry: current.entry,
            searchReference: session.reference(for: selectionID)
        )
    }

    public var detail: FilmDetail {
        let current = card
        let cardItem = current.filmItem(imageURL: session.imageURL)
        return FilmDetail(
            item: cardItem,
            backdropURL: session.imageURL(current.entry.backdrop)
        )
    }
}
#endif
