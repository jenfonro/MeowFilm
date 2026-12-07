import Combine
import Foundation
import MeowDebug
import MeowMusicFeature
import MeowMusicPlatform
import MeowContracts
import MeowMusicNativeService
import MeowPlayback

@MainActor
extension MeowfilmAssembly {
    /// Account preparation is local only; the service retains the pre-read home for the first page.
    func prepareMusic(_ resources: MeowfilmResources,
                      makeModel: () async throws -> MusicViewModel) async -> MusicViewModel? {
        guard !closed, !Task.isCancelled else { return nil }
        do {
            try await resources.accountSessions.bindPlatformSessions()
            try await resources.queueService.preparePlaybackFeedback()
            _ = try await resources.homeCatalogService.homeSourceSelection()
            _ = try await resources.homeCatalogService.restoredHome()
            guard !closed, !Task.isCancelled else { return nil }
            let model = try await makeModel()
            guard !closed, !Task.isCancelled else { await model.close(); return nil }
            systemMetadata = MusicSystemMetadataCoordinator(model: model, playback: musicPlayback, appearance: appearance)
            automaticSync = MusicAutomaticLibrarySync(service: resources.collectionService, onLibraryChanged: { [weak model] in
                await model?.load()
            })
            bindPlayback(model)
            closeMusic = { await model.close() }
            return model
        } catch {
            if !Task.isCancelled {
                DebugRuntime.logError(.lifecycle, sub: "assembly.music", event: "prepare.failed", error: error)
            }
            failedStartup()
            return nil
        }
    }

    func bindPlayback(_ model: MusicViewModel) {
        do {
            lease = try musicPlayback.bind(owner: "music", onPlayPause: { [weak model] attempt, command in
                model?.acceptPlayPause(command, attempt: attempt) ?? false
            }, onOutputUnavailable: { [weak model] in
                model?.onOutputUnavailable()
            }) { [weak self, weak model] event in
                model?.onPlayback(event)
                self?.refreshCommands()
            }
        } catch {
            DebugRuntime.logError(.lifecycle, sub: "assembly.music", event: "bindPlayback.failed", error: error)
            model.notices.error = MusicServiceError.unavailable.localizedDescription
            return
        }
        commandObservation = Publishers.Merge3(
            model.playbackState.$state.map { _ in () },
            model.playbackState.$transport.map { _ in () },
            model.playbackState.$discovery.map { _ in () }
        ).sink { [weak self] _ in
            self?.commandRefresh?.cancel()
            self?.commandRefresh = Task { @MainActor [weak self] in
                guard !Task.isCancelled else { return }
                self?.refreshCommands()
                self?.refreshAutomaticSync()
            }
        }
        refreshCommands()
    }

    func refreshCommands() {
        guard let music, let lease else { return }
        let canPrevious = music.canPrevious
        let canNext = music.canNext
        if let current = navigationCommands, current.0 == canPrevious, current.1 == canNext { return }
        navigationCommands = (canPrevious, canNext)
        let previous: (@MainActor (PlayAttempt) -> Bool)?
        if canPrevious {
            previous = { [weak music] attempt in music?.acceptPrevious(attempt) ?? false }
        } else { previous = nil }
        let next: (@MainActor (PlayAttempt) -> Bool)?
        if canNext {
            next = { [weak music] attempt in music?.acceptNext(attempt) ?? false }
        } else { next = nil }
        lease.updateCommands(.init(previous: previous, next: next))
    }

    func refreshAutomaticSync() {
        guard let music else { automaticSync?.stop(); return }
        automaticSync?.setActive(!music.isClosed && !closed && foreground)
    }
}
