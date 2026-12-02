import Foundation
import MeowDebug
import MeowRuntime

@MainActor
extension FilmPlaybackModel {
    /// One serial RPC worker. UI intents coalesce by operation group while each
    /// resolve is allowed to publish one complete occurrence.
    @discardableResult
    public func send(_ action: String, parameters: RuntimeObject = [:]) -> Task<Void, Never>? {
        DebugRuntime.log(.filmPlayback, sub: "session", event: "action.\(action)", level: .debug, data: .object([
            "action": .string(action),
            "sessionId": .optional(sessionID?.uuidString.lowercased()),
        ]))
        if Self.resolveActions.contains(action) || action == "block" { cancelTemporaryRate() }
        if action == "stop", closed || closingTask != nil || openingTask != nil || reopeningTask != nil {
            let admission = UUID(); commandAdmission = admission
            let generation = generation
            return Task { [weak self] in
                guard let self, self.generation == generation, self.commandAdmission == admission else { return }
                await self.close()
            }
        }
        if openingTask == nil, restorePresentation != nil {
            restorePresentation = nil
        }
        if action == "pause" || action == "resume" {
            guard let resolution = liveResolution else { return nil }
            if action == "pause" {
                if !mediaState.paused { _ = media.pause(sessionID: resolution.sessionID) }
            } else if mediaState.paused {
                media.resume(sessionID: resolution.sessionID, userInitiated: true)
            }
            return nil
        }
        let explicitPlayback = Self.resolveActions.contains(action)
        if (explicitPlayback || runtimeClosed || openingTask != nil),
           closed || openingTask != nil || reopeningTask != nil {
            commandAdmission = UUID(); awaitingIntent = commandAdmission
            let opening = open()
            let reopeningAdmission = reopeningAdmission, commandAdmission = commandAdmission
            return Task { [weak self] in
                await opening?.value
                guard let self else { return }
                defer {
                    if self.commandAdmission == commandAdmission { self.awaitingIntent = nil }
                }
                guard !Task.isCancelled, !self.closed,
                      self.reopeningAdmission == reopeningAdmission, self.commandAdmission == commandAdmission else { return }
                guard self.allocatedSessionID != nil else { return }
                await self.enqueueAction(action, parameters: parameters, ui: true)?.value
            }
        }
        guard allocatedSessionID != nil, !closed else { return nil }
        return enqueueAction(action, parameters: parameters, ui: true)
    }

    public func navigateFromSystem(forward: Bool) -> Bool {
        guard (!closed || retained), !released, let sessionID = allocatedSessionID,
              let resolution = liveResolution,
              media.isCurrent(sessionID: sessionID, occurrenceID: resolution.occurrenceID) else { return false }
        enqueueAction(forward ? "next" : "previous", parameters: [:], ui: false)
        return true
    }

    @discardableResult
    func enqueueAction(_ action: String, parameters: RuntimeObject, ui: Bool) -> Task<Void, Never>? {
        var intent: UUID?
        if Self.resolveActions.contains(action) || action == "block" || action == "stop" {
            commandAdmission = UUID(); awaitingIntent = commandAdmission
            intent = commandAdmission
            cancelPlaybackAdmission()
        }
        let browsing = action.hasPrefix("browse.")
        let key = browsing ? "browse.selection" : intent == nil ? action : "media.intent"
        enqueue(.init(action: action, parameters: parameters, key: key, intent: intent, ui: ui))
        return commandWorker
    }

    func enqueue(_ command: Command) {
        if let index = queuedCommands.firstIndex(where: { $0.key == command.key }) {
            queuedCommands[index] = command
        } else if !command.ui, let index = queuedCommands.firstIndex(where: { $0.ui }) {
            queuedCommands.insert(command, at: index)
        } else { queuedCommands.append(command) }
        if commandWorker == nil {
            commandWorker = Task { [weak self] in
                guard let self else { return }
                await self.runCommands()
            }
        }
    }

    private func runCommands() async {
        while !queuedCommands.isEmpty, let sessionID = allocatedSessionID, !released {
            let command = queuedCommands.removeFirst()
            if closed && (command.ui || !retained && command.intent != nil) { continue }
            if let intent = command.intent, command.key == "media.intent", intent != commandAdmission { continue }
            do {
                if command.action == "play.progress" {
                    try await transport.call("play.progress", parameters: .object(command.parameters))
                    continue
                }
                if command.action == "stop" {
                    try await stopMedia(sessionID: sessionID, reportProgress: true)
                    liveResolution = nil
                    mediaState = FilmMediaState()
                    nativeStatus = nil
                    mediaStopped = true
                }
                let value: FilmPlaybackSnapshot
                if command.action == "block" {
                    value = try await blockAndSwitch(parameters: command.parameters, sessionID: sessionID)
                } else if Self.resolveActions.contains(command.action) {
                    let (resolveAction, parameters) = makeResolveRequest(command.action, parameters: command.parameters)
                    value = try await resolveAndPlay(action: resolveAction, parameters: parameters, sessionID: sessionID)
                } else {
                    value = try await callCommand(command.action, fields: command.parameters, sessionID: sessionID)
                }
                if command.ui, closed { continue }
                if let intent = command.intent, intent == awaitingIntent {
                    awaitingIntent = nil
                }
                if command.action != "block" && !Self.resolveActions.contains(command.action) {
                    accept(value)
                } else {
                    accept(value, reconcileMedia: false)
                }
            } catch {
                if command.ui, closed { continue }
                if command.intent == awaitingIntent { awaitingIntent = nil }
                if !Self.cancelled(error), command.intent == nil || command.intent == commandAdmission,
                   !queuedCommands.contains(where: { $0.key == command.key }),
                   command.ui || (error as? FilmPlaybackError)?.code != "STALE_SESSION" {
                    actionError = Self.failure(error)
                }
            }
        }
        commandWorker = nil
    }

    private func makeResolveRequest(_ action: String, parameters: RuntimeObject) -> (String, RuntimeObject) {
        var request = parameters
        switch action {
        case "prepare":
            request["paused"] = .bool(true)
            return ("play", request)
        case "play":
            return ("play", request)
        case "select.item":
            return directOrEpisodeRequest(parameters)
        case "pan":
            if let provider = request["provider"] { request["pan"] = provider; request["provider"] = nil }
            return ("pan", request)
        case "quality":
            return ("quality", request)
        case "switch":
            return ("switch", request)
        case "media.retry":
            return ("retry", request)
        case "next", "previous":
            return (action, request)
        default:
            preconditionFailure("Unexpected resolve action: \(action)")
        }
    }

    private func directOrEpisodeRequest(_ parameters: RuntimeObject) -> (String, RuntimeObject) {
        if let direct = parameters["direct"]?.filmObject {
            return ("direct", ["direct": .object(direct)])
        }
        guard let itemID = parameters["itemId"]?.filmText else { return ("direct", parameters) }
        if itemID.hasPrefix("ep:") {
            let values = itemID.dropFirst(3).split(separator: ":").compactMap { Int($0) }
            guard values.count >= 2 else { return ("direct", ["itemId": .string(itemID)]) }
            var request: RuntimeObject = [
                "season": .number(Double(values[0])), "episode": .number(Double(values[1])),
            ]
            if values.count > 2 { request["globalEpisode"] = .number(Double(values[2])) }
            return ("play", request)
        }
        if itemID.hasPrefix("smart:") {
            let values = itemID.dropFirst(6).split(separator: ":").compactMap { Int($0) }
            guard values.count == 2 else { return ("direct", ["itemId": .string(itemID)]) }
            return ("play", [
                "season": .number(Double(values[0])), "episode": .number(Double(values[1])),
            ])
        }
        return ("direct", ["itemId": .string(itemID)])
    }

    private func blockAndSwitch(parameters: RuntimeObject, sessionID: UUID) async throws -> FilmPlaybackSnapshot {
        guard let resolution = liveResolution else { throw FilmPlaybackError(code: "MEDIA_UNAVAILABLE") }
        let occurrenceID = parameters["occurrenceId"]?.filmText ?? resolution.occurrenceID
        let wholeItem = parameters["wholeItem"] == .bool(true)
        let paused = mediaState.paused
        do {
            let blocked = try await transport.call("play.block", parameters: .object([
                "sessionId": .string(sessionID.uuidString.lowercased()),
                "occurrenceId": .string(occurrenceID),
                "wholeItem": .bool(wholeItem),
            ]))
            try await stopMedia(sessionID: sessionID, reportProgress: false)
            guard let rawSnapshot = blocked.filmObject?["snapshot"] else { throw FilmPlaybackError.invalidResponse }
            let blockedSnapshot = try FilmPlaybackSnapshot(value: rawSnapshot)
            guard blockedSnapshot.sessionID == sessionID else { throw FilmPlaybackError.invalidResponse }
            accept(blockedSnapshot, reconcileMedia: false)
            return try await resolveAndPlay(action: "switch", parameters: [
                "failedCandidateId": .string(resolution.candidateID),
                "paused": .bool(paused),
            ], sessionID: sessionID)
        } catch {
            if mediaStopped, !Self.cancelled(error) { actionError = Self.failure(error); nativeStatus = .failed }
            throw error
        }
    }

    private func callCommand(_ action: String, fields: RuntimeObject, sessionID: UUID) async throws -> FilmPlaybackSnapshot {
        var fields = fields
        fields["sessionId"] = .string(sessionID.uuidString.lowercased()); fields["action"] = .string(action)
        let value = try FilmPlaybackSnapshot(value: await transport.call("session.command", parameters: .object(fields)))
        guard value.sessionID == sessionID else { throw FilmPlaybackError.invalidResponse }
        return value
    }

    @discardableResult
    public func selectItem(_ itemID: String) -> Task<Void, Never>? {
        var fields: RuntimeObject = ["itemId": .string(itemID)]
        if let direct = (snapshot?.directoryItems ?? []).first(where: { $0.id == itemID })?.direct
            ?? (snapshot?.directoryRawItems ?? []).first(where: { $0.id == itemID })?.direct {
            fields["direct"] = .object(direct)
        }
        return send("select.item", parameters: fields)
    }

    public func browseSource(_ sourceID: String) {
        actionError = nil
        send("browse.source", parameters: ["sourceId": .string(sourceID)])
    }

    public func browseLine(_ lineID: String) {
        actionError = nil
        send("browse.line", parameters: ["lineId": .string(lineID)])
    }

    public func browseSeason(_ number: Int) {
        actionError = nil
        send("browse.season", parameters: ["season": .number(Double(number))])
    }

    @discardableResult
    public func loadMoreEpisodes() -> Task<Void, Never>? {
        actionError = nil
        return send("episodes.more")
    }

    @discardableResult
    public func loadMoreSources() -> Task<Void, Never>? {
        actionError = nil
        return send("search.more")
    }

    @discardableResult
    public func refreshBrowsing() -> Task<Void, Never>? {
        actionError = nil
        return send("browse.refresh")
    }

    @discardableResult
    public func retryMedia() -> Task<Void, Never>? {
        guard snapshot?.canRetry == true else { return nil }
        actionError = nil
        return send("media.retry")
    }

    public func selectPan(_ provider: FilmPanProvider) {
        send("pan", parameters: ["provider": .string(provider.rawValue)])
    }

    public func selectQuality(_ quality: FilmResourceQuality) {
        send("quality", parameters: ["quality": .string(quality.rawValue)])
    }

    public func setPreview(_ enabled: Bool) {
        send("preview", parameters: ["enabled": .bool(enabled)])
    }

    public func setShortVideo(_ enabled: Bool) {
        send("shortvideo", parameters: ["enabled": .bool(enabled)])
    }

    private static let resolveActions: Set<String> = [
        "prepare", "play", "select.item", "pan", "quality", "switch", "next", "previous", "media.retry",
    ]
}
