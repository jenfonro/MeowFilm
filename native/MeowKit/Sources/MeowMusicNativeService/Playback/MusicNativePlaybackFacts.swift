import Foundation
import MeowMusicPlatform

extension MusicQueueService {
    public func cancel(attemptId: String?) async throws {
        try check()
        if attemptId == nil || playbackFeedbackAdmission?.retiringReason == nil ||
            playbackFeedbackAdmission?.attemptID != attemptId {
            await playbackFeedback.finishCurrent(attemptID: attemptId, reason: .interrupt)
            await playbackFeedback.invalidate(attemptID: attemptId, preservingEnds: true)
        }
        if let attemptId { discardSource(attemptID: attemptId) } else { clearPreparedSources() }
        if attemptId == nil || attempt?.id == attemptId {
            retireAudioCacheAttempt()
            attempt = nil;
        }
    }

    public func record(_ fact: MusicPlaybackFact) async throws -> Bool {
        try check()
        try musicRequire(fact.position.isFinite && (0...604_800).contains(fact.position) &&
            (fact.duration == nil || fact.duration!.isFinite && (0...604_800).contains(fact.duration!)))
        try await commitPreparedSource(fact)
        guard let current = attempt, current.ready, current.id == fact.attemptId, current.occurrence == fact.occurrenceId,
              fact.resourceId == "music:" + current.id else { throw MusicServiceError.staleResult }
        try current.authorization?.check()
        let fileAuthorization = audioCacheAttempt.flatMap {
            $0.attemptID == current.id && $0.audio == nil ? $0.authorization : nil
        }
        if current.ended { return false }
        let recordPlay = fact.kind == .playing && !current.started
        let sections: Set<MusicDomainSection> = recordPlay ? [.history, .playback] : fact.kind == .failed ? [.queue, .playback] : [.playback]
        let commit = { [self] in try transaction(sections) { d in
            try musicRequire(d.queue.currentID == current.occurrence, .staleResult)
            guard let entry = d.queue.entries.first(where: { $0.id == current.occurrence }) else { throw MusicServiceError.staleResult }
            if recordPlay {
                let date = historyDayFormatter.string(from: now())
                let atMs = Int64((now().timeIntervalSince1970 * 1000).rounded())
                let item = MusicHistoryDaySongRecord(songID: entry.songID, playedAtMs: atMs, context: entry.context)
                if let index = d.history.days.firstIndex(where: { $0.date == date }) {
                    var day = d.history.days[index]
                    day.songs = [item] + day.songs.filter { $0.songID != item.songID }
                    day.updatedAtMs = atMs
                    d.history.days[index] = day
                } else {
                    d.history.days.append(MusicHistoryDayRecord(date: date, dayID: date, updatedAtMs: atMs, songs: [item]))
                }
                d.history.days.sort { $0.date > $1.date }
            }
            d.playback.positionOccurrenceID = current.occurrence
            d.playback.positionSeconds = fact.kind == .ended ? 0 : fact.position
            if fact.kind == .failed {
                d.queue.failed = Array(Set(d.queue.failed + [current.occurrence]))
                d.queue.revision += 1
            }
            return true
        } }
        let accepted: Bool
        if let authorization = current.authorization { accepted = try authorization.perform(commit) }
        else if let fileAuthorization { accepted = try fileAuthorization.perform(commit) }
        else { accepted = try commit() }
        if recordPlay { attempt?.started = true }
        if [.ended, .failed, .stopped].contains(fact.kind) {
            attempt?.ended = true
            if playbackFeedbackAdmission?.attemptID == fact.attemptId { playbackFeedbackAdmission?.ended = true }
        }
        if accepted {
            if fact.kind == .playing { attempt?.isPlaying = true }
            else if [.paused, .ended, .failed, .stopped].contains(fact.kind) { attempt?.isPlaying = false }
            attempt?.latestFact = fact
            audioCacheAcceptedFact(fact)
            if recordPlay {
                let song = try self.song(.init(kind: .queue, id: current.occurrence), read())
                await presentationCache?.played(songID: song.songID, confirmedAt: now())
            }
        }
        return accepted
    }

}
