import Foundation

public struct FilmPlaybackErrorState: Equatable, Sendable {
    var observation: FilmPlaybackError?
    var action: FilmPlaybackError?
    var mediaStop: FilmPlaybackError?
    var sessionRelease: FilmPlaybackError?
}

@MainActor
extension FilmPlaybackModel {
    public internal(set) var observationError: FilmPlaybackError? {
        get { errorState.observation }
        set { errorState.observation = newValue }
    }
    public internal(set) var actionError: FilmPlaybackError? {
        get { errorState.action }
        set { errorState.action = newValue }
    }
    public internal(set) var mediaStopError: FilmPlaybackError? {
        get { errorState.mediaStop }
        set { errorState.mediaStop = newValue }
    }
    public internal(set) var sessionReleaseError: FilmPlaybackError? {
        get { errorState.sessionRelease }
        set { errorState.sessionRelease = newValue }
    }
    public var detailStatusTitle: String? {
        if snapshot?.noSources == true || presentation == nil && opening { return nil }
        let error = actionError ?? snapshot?.error.map { FilmPlaybackError(code: $0) }
        if let error, !error.isCancellationError, !FilmPlaybackError.isStaleSession(error) { return error.localizedDescription }
        if playbackStatus == .unavailable { return snapshot?.noSources == true ? nil : "未找到匹配片源" }
        return playbackStatus.title
    }

    var hasVideoOutput: Bool {
        canControlPlayback && mediaState.videoWidth > 0 && mediaState.videoHeight > 0
    }

    public var playerStatusTitle: String? {
        if hasVideoOutput || playerErrorMessage != nil { return nil }
        if isPromotingHotShortVideoTarget { return nil }
        if let nativeStatus {
            switch nativeStatus {
            case .buffering: return "正在缓冲"
            case .preparing: return "准备播放…"
            case .playing, .paused, .ended: return nil
            default: break
            }
        }
        if executionStage != nil, let title = snapshot?.loadingStageTitle { return title }
        return (playbackTask != nil || pendingOpenActionTask != nil || (snapshot?.noSources == true && snapshot?.sourcesPending == true)) ? "加载片源…" : nil
    }

    public var playerErrorMessage: String? {
        if hasVideoOutput && nativeStatus != .failed { return nil }
        if snapshot?.noSources == true && snapshot?.sourcesPending != true { return "暂无可用视频源" }
        let errors: [FilmPlaybackError?] = [actionError, observationError,
                                            snapshot?.error.map { FilmPlaybackError(code: $0) }]
        guard let error = errors.compactMap({ $0 })
            .first(where: { !$0.isCancellationError && !FilmPlaybackError.isStaleSession($0) && $0.code != "NO_VIDEO_SOURCES" }) else { return nil }
        guard liveResolution == nil || nativeStatus == .failed else { return nil }
        return error.localizedDescription
    }

    public var activeDirectoryErrorMessage: String? {
        if let code = snapshot?.directory.error {
            let error = FilmPlaybackError(code: code)
            if !error.isCancellationError, !FilmPlaybackError.isStaleSession(error) { return error.localizedDescription }
        }
        if let error = observationError, !error.isCancellationError, !FilmPlaybackError.isStaleSession(error) {
            return error.localizedDescription
        }
        if snapshot == nil, let error = actionError, !error.isCancellationError, !FilmPlaybackError.isStaleSession(error), error.code != "NO_VIDEO_SOURCES" { return error.localizedDescription }
        return nil
    }

    public var currentErrorNotice: (token: String, message: String)? {
        let active: FilmPlaybackSnapshot? = executionStage == nil ? nil : snapshot
        func visible(_ error: FilmPlaybackError?) -> FilmPlaybackError? {
            guard let error else { return nil }
            if error.isCancellationError { return nil }
            if FilmPlaybackError.isStaleSession(error) { return nil }
            if error.code == "NO_VIDEO_SOURCES" || error.code == "NOT_CONFIGURED" && snapshot?.noSources == true { return nil }
            return error
        }
        let error = visible(actionError) ?? visible(observationError) ?? visible(mediaStopError) ?? visible(sessionReleaseError)
            ?? visible(active?.reportError.map { FilmPlaybackError(code: $0) })
            ?? visible(active?.directory.error.map { FilmPlaybackError(code: $0) })
            ?? visible(active?.error.map { FilmPlaybackError(code: $0) })
        guard let error else { acknowledgedErrorTokens.removeAll(); return nil }
        let token = "\(sessionID?.uuidString ?? "none"):\(error.code)"
        guard !acknowledgedErrorTokens.contains(token) else { return nil }
        return (token, error.localizedDescription)
    }

}
