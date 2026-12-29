#if os(iOS)
import UIKit
import MeowDebug
import MeowPlayback
import MeowPlaybackVideo
import MeowFilmFeature

@MainActor
final class FilmPlaybackSessionOwner {
    private(set) nonisolated(unsafe) var currentModel: FilmPlaybackModel?
    nonisolated(unsafe) var media: FilmPlaybackMedia?
    nonisolated(unsafe) var backgroundTask: Task<Void, Never>?
    var backgroundTaskID = UIBackgroundTaskIdentifier.invalid
    private var restoreUIHandler: (@MainActor (UUID) async -> Bool)? {
        didSet { media?.restoreUI = restoreUIHandler }
    }

    var restoreUI: (@MainActor (UUID) async -> Bool)? {
        get { restoreUIHandler }
        set { restoreUIHandler = newValue }
    }

    var models: [FilmPlaybackModel] {
        var identities = Set<ObjectIdentifier>()
        return ([currentModel].compactMap { $0 } + (media?.models ?? [])).filter {
            identities.insert(ObjectIdentifier($0)).inserted
        }
    }

    var activeModels: [FilmPlaybackModel] { models.filter { !$0.canLeave || $0.hasSystemOwner } }

    func model(forSessionID sessionID: UUID) -> FilmPlaybackModel? {
        if media?.currentModel?.sessionID == sessionID { return media?.currentModel }
        return models.first { $0.sessionID == sessionID }
    }

    func setMedia(_ media: FilmPlaybackMedia) {
        self.media = media
        media.restoreUI = restoreUIHandler
    }

    func clearModel(_ model: FilmPlaybackModel) {
        if currentModel === model { currentModel = nil }
    }

    func clearCurrentModel() { currentModel = nil }

    func activate(_ model: FilmPlaybackModel, isClosed: @MainActor () -> Bool,
                  onPreviousCloseError: @MainActor (String) -> Void) async throws {
        await backgroundTask?.value
        guard !isClosed() else { throw FilmPlaybackError(code: "CLOSED") }
        if let previous = currentModel, previous !== model {
            await previous.close(allowSystemOwner: true)
            if !previous.canLeave && !previous.hasSystemOwner {
                let error = previous.actionError ?? FilmPlaybackError(code: "MEDIA_UNAVAILABLE")
                DebugRuntime.logError(.filmPlayback, sub: "sessionOwner", event: "previous.close.failed", error: error)
                onPreviousCloseError(error.localizedDescription)
            }
            clearModel(previous)
        }
        try Task.checkCancellation()
        guard !isClosed() else { throw FilmPlaybackError(code: "CLOSED") }
        currentModel = model
    }
}
#endif
