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
                      makeModel: () async throws -> MusicFeature) async -> MusicFeature? {
        guard !closed, !Task.isCancelled else { return nil }
        do {
            try await resources.music.prepareStartup()
            guard !closed, !Task.isCancelled else { return nil }
            let model = try await makeModel()
            guard !closed, !Task.isCancelled else { try await model.close(); return nil }
            systemMetadata = MusicSystemMetadataCoordinator(playback: model.playback, metadata: model.metadata,
                queue: model.queue, library: model.library, appearance: appearance)
            automaticSync = MusicAutomaticLibrarySync(service: resources.music.sync, onLibraryChanged: { [weak model] in
                do { try await model?.library.load() }
                catch { DebugRuntime.logError(.musicLibrary, sub: "autoSync", event: "reload.failed", error: error) }
            })
            bindPlayback(model)
            closeMusic = { try await model.close() }
            return model
        } catch {
            if !Task.isCancelled {
                DebugRuntime.logError(.lifecycle, sub: "assembly.music", event: "prepare.failed", error: error)
            }
            failedStartup()
            return nil
        }
    }

    func bindPlayback(_ model: MusicFeature) {
        do {
            lease = try musicPlayback.bind(owner: "music", onPlayPause: { [weak model] attempt, command in
                model?.playback.acceptPlayPause(command, attempt: attempt) ?? false
            }, onOutputUnavailable: { [weak model] in
                model?.playback.onOutputUnavailable()
            }) { [weak self, weak model] event in
                model?.playback.onPlayback(event)
                self?.refreshCommands()
            }
        } catch {
            DebugRuntime.logError(.lifecycle, sub: "assembly.music", event: "bindPlayback.failed", error: error)
            model.playback.lastError = MusicServiceError.unavailable.localizedDescription
            return
        }
        commandObservation = Publishers.MergeMany([
            model.playback.$phase.map { _ in () }.eraseToAnyPublisher(),
            model.queue.$queueState.map { _ in () }.eraseToAnyPublisher(),
            model.sourceSession.$isResolving.map { _ in () }.eraseToAnyPublisher(),
            model.playback.$isNavigating.map { _ in () }.eraseToAnyPublisher(),
            model.queue.$isChangingQueue.map { _ in () }.eraseToAnyPublisher()
        ]).sink { [weak self] _ in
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
        let canPrevious = music.playback.canPrevious
        let canNext = music.playback.canNext
        if let current = navigationCommands, current.0 == canPrevious, current.1 == canNext { return }
        navigationCommands = (canPrevious, canNext)
        let previous: (@MainActor (PlayAttempt) -> Bool)?
        if canPrevious {
            previous = { [weak music] attempt in music?.playback.acceptPrevious(attempt) ?? false }
        } else { previous = nil }
        let next: (@MainActor (PlayAttempt) -> Bool)?
        if canNext {
            next = { [weak music] attempt in music?.playback.acceptNext(attempt) ?? false }
        } else { next = nil }
        lease.updateCommands(.init(previous: previous, next: next))
    }

    func refreshAutomaticSync() {
        guard let music else { automaticSync?.stop(); return }
        automaticSync?.setActive(!music.playback.isClosed && !closed && foreground)
    }
}
