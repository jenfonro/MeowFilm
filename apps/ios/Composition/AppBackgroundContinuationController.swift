#if os(iOS)
import UIKit
import MeowDebug
import MeowFilmFeature

@MainActor
final class AppBackgroundContinuationController {
    private let filmModels: () -> [FilmPlaybackModel]
    private let hasNovelPendingFlush: () -> Bool
    private let flushNovel: () async -> Void
    private let hasActiveContinuationWork: () -> Bool
    private let waitForContinuationSettlement: () async -> Void
    private let onBackgroundExpiration: () -> Void
    private let onForegroundResume: () -> Void
    private var backgroundTaskID = UIBackgroundTaskIdentifier.invalid
    private var filmBackgroundTask: Task<Void, Never>?
    private var continuationTask: Task<Void, Never>?
    private var expired = false

    init(filmModels: @escaping () -> [FilmPlaybackModel], hasNovelPendingFlush: @escaping () -> Bool,
         flushNovel: @escaping () async -> Void, hasActiveContinuationWork: @escaping () -> Bool,
         waitForContinuationSettlement: @escaping () async -> Void,
         onBackgroundExpiration: @escaping () -> Void, onForegroundResume: @escaping () -> Void) {
        self.filmModels = filmModels
        self.hasNovelPendingFlush = hasNovelPendingFlush
        self.flushNovel = flushNovel
        self.hasActiveContinuationWork = hasActiveContinuationWork
        self.waitForContinuationSettlement = waitForContinuationSettlement
        self.onBackgroundExpiration = onBackgroundExpiration
        self.onForegroundResume = onForegroundResume
    }

    func enterBackground() {
        if continuationTask != nil || backgroundTaskID != .invalid {
            continuationTask?.cancel()
            continuationTask = nil
            endBackgroundTask()
        }
        let models = filmModels()
        let needsFlush = hasNovelPendingFlush()
        let needsWork = hasActiveContinuationWork()
        guard !models.isEmpty || needsFlush || needsWork else {
            DebugRuntime.log(.lifecycle, sub: "background", event: "background.skipped_idle")
            return
        }
        expired = false
        let taskID = UIApplication.shared.beginBackgroundTask(withName: "meowfilm.background-continuation") { [weak self] in
            MainActor.assumeIsolated { self?.handleBackgroundExpiration() }
        }
        guard taskID != .invalid else {
            DebugRuntime.log(.lifecycle, sub: "background", event: "background.task.denied")
            expired = true
            onBackgroundExpiration()
            startFilmBackgroundTask(models)
            continuationTask = Task { @MainActor [weak self] in await self?.flushNovel() }
            return
        }
        backgroundTaskID = taskID
        DebugRuntime.log(.lifecycle, sub: "background", event: "background.task.begin")
        startFilmBackgroundTask(models)
        continuationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.endBackgroundTask(matching: taskID, reason: "settled") }
            await self.filmBackgroundTask?.value
            await self.flushNovel()
            while !Task.isCancelled && !self.expired && self.hasActiveContinuationWork() {
                await self.waitForContinuationSettlement()
            }
        }
    }

    private func startFilmBackgroundTask(_ models: [FilmPlaybackModel]) {
        let previous = filmBackgroundTask
        filmBackgroundTask = Task { @MainActor in
            await previous?.value
            for model in models {
                guard !Task.isCancelled else { break }
                await model.applicationDidEnterBackground()
            }
        }
    }

    func waitForFilmBackgroundDrain() async { await filmBackgroundTask?.value }

    private func handleBackgroundExpiration() {
        expired = true
        continuationTask?.cancel()
        filmBackgroundTask?.cancel()
        onBackgroundExpiration()
        DebugRuntime.log(.lifecycle, sub: "background", event: "background.task.expired")
        endBackgroundTask(reason: "expired")
    }

    func enterForeground() {
        continuationTask?.cancel()
        continuationTask = nil
        filmBackgroundTask?.cancel()
        endBackgroundTask()
    }

    func resumeAfterForegroundHealthCheck() {
        guard expired else { return }
        expired = false
        onForegroundResume()
    }

    func cancelContinuationOnly() {
        continuationTask?.cancel()
        continuationTask = nil
        endBackgroundTask()
    }

    func close() async {
        cancelContinuationOnly()
        await waitForFilmBackgroundDrain()
    }

    private func endBackgroundTask(matching expected: UIBackgroundTaskIdentifier? = nil, reason: String? = nil) {
        guard backgroundTaskID != .invalid, expected == nil || backgroundTaskID == expected else { return }
        let taskID = backgroundTaskID
        backgroundTaskID = .invalid
        UIApplication.shared.endBackgroundTask(taskID)
        if let reason { DebugRuntime.log(.lifecycle, sub: "background", event: "background.task.end", data: .object(["reason": .string(reason)])) }
    }
}
#endif
