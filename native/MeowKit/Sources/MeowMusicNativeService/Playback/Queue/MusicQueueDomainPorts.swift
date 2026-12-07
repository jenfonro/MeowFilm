import Foundation
import MeowMusicPlatform

extension MusicQueueService {
    func projectSession(_ state: inout MusicDomainState) {
        if let liveQueue { state.queue = liveQueue }
        if let liveHistory { state.history = liveHistory }
    }
    func didCommit(_ state: MusicDomainState, sections: Set<MusicDomainSection>, songs changed: Set<String>) {
        if sections.contains(.queue) { liveQueue = state.queue }
        if sections.contains(.history) { liveHistory = state.history }
        if sections.contains(.queue) {
            let entries = Set(state.queue.entries.map(\.id))
            queueFeedbackOrigins = queueFeedbackOrigins.filter { entries.contains($0.key) }
        }
        songs.publishChanges(changed)
        if !changed.isEmpty { emitSimilar() }
    }

    func domainSnapshot() throws -> MusicDomainState { try read() }
    func activeAttempt() -> Attempt? { attempt }
    func isCachedPlayback(attemptID: String) -> Bool {
        audioCacheAttempt?.attemptID == attemptID && audioCacheAttempt?.audio == nil
    }
    func currentHomeBinding() async throws -> MusicNativeHomeBinding { try await catalog.currentHomeBinding() }
    func checkHomeBinding(_ binding: MusicNativeHomeBinding) async throws { try await catalog.checkHomeBinding(binding) }
    public func prepareForClose() async {
        feedbackClosing = true
        await playbackFeedback.finishCurrent(reason: .interrupt)
        await playbackFeedback.invalidate(preservingEnds: true)
        await playbackFeedback.flushRegistrations()
    }
    func invalidatePlayback(reason: MusicPlaybackFeedbackReport.Reason) async {
        if let admission = playbackFeedbackAdmission, admission.retiringReason == nil,
           admission.authorization?.isActive == false {
            await playbackFeedback.invalidate(attemptID: admission.attemptID)
            playbackFeedbackAdmission = nil
        } else if let admission = playbackFeedbackAdmission, await playbackFeedback.ownsAttempt(admission.attemptID) {
            if admission.retiringReason == nil {
                playbackFeedbackAdmission?.retiringReason = reason
                playbackFeedbackAdmission?.targets = await playbackFeedback.retireCurrent(reason: reason)
            }
        } else {
            await playbackFeedback.finishCurrent(reason: reason)
            await playbackFeedback.invalidate(preservingEnds: true)
            playbackFeedbackAdmission = nil
        }
        clearPreparedSources(); retireAudioCacheAttempt(); attempt = nil
    }
    func discardExcludedSources(songID: String, provider: String, platform: String) {
        func matches(_ selection: MusicPlaybackSelection) -> Bool {
            selection.siteId == platform && MusicSourceExclusion.providerID(selection.installationId, platform: platform) == provider
        }
        for (id, value) in preparedSources where value.seed.song.songID == songID && matches(value.result.choice.selection) { discardSource(attemptID: id) }
        for (id, value) in preparedCacheSources where value.songID == songID && matches(value.playback.selection) { discardSource(attemptID: id) }
    }
    func discardRecordingSources(songID: String, sourceKey: String) {
        for (id, value) in preparedSources where value.seed.song.songID == songID && value.result.option.sourceKey == sourceKey && !value.armed { discardSource(attemptID: id) }
        for (id, value) in preparedCacheSources where value.songID == songID && value.playback.selection.sourceKey == sourceKey && !value.armed { discardSource(attemptID: id) }
    }
}
