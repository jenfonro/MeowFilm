#if os(iOS) || os(macOS)
import Foundation
import Combine
import MeowDebug
import MeowRuntime
#if os(iOS)
import UIKit
#endif

/// A display snapshot and consumer lifetime. Node owns live sources, cursors, rules,
/// cards and search-to-playback facts.
@MainActor
public final class FilmSearchSession: ObservableObject {
    @Published public private(set) var snapshot: FilmSearchSnapshot
    @Published public private(set) var error: FilmPlaybackError?
    var displayError: FilmPlaybackError? {
        guard let error, !error.isCancellationError else { return nil }
        return error
    }
    private var transport: FilmSearchTransport
    private var sourceSignature: String?
    private weak var service: FilmSearchService?
    private var attachmentID: String?
    private var attachmentClient: RuntimeHTTPClient?
    private var allocatedID: UUID? {
        willSet {
            observation?.cancel()
            observation = nil
            if newValue == nil { attachmentID = nil; attachmentClient = nil }
        }
    }
    private var started = false, stopped = false
    private var released = false
    private var runtimeClosed = false
    private var pausedForBackgroundExpiration = false
    private var presentationVisible = false
    private(set) var invalidated = false
    private var work: Task<Void, Never>?
    private var workID: UUID?
    private var observation: Task<Void, Never>?
    private var runtimeAvailabilityTask: Task<Void, Never>?
    private var releaseTask: Task<Void, Never>?
    private var settleWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var consecutiveStaleReopens = 0
    private var singleStreamReconnectPending = false
    private static let maxConsecutiveStaleReopens = 6
    private static let staleReopenBackoff: Duration = .milliseconds(100)

    var hasActiveWork: Bool {
        !released && !invalidated && !stopped && !pausedForBackgroundExpiration && (snapshot.loading || work != nil)
    }

    private var isApplicationInBackground: Bool {
        #if os(iOS)
        UIApplication.shared.applicationState == .background
        #else
        false
        #endif
    }

    init(query: String, service: FilmSearchService, presentation: FilmSearchSnapshot? = nil) {
        let initial = FilmSearchSnapshot(sessionID: UUID(), query: query, queryKey: FilmSearchService.queryKey(query))
        snapshot = presentation.map { initial.retainingDisplay($0) } ?? initial
        transport = service.transport.renewed()
        sourceSignature = service.currentSourceSignature
        self.service = service
    }

    func display(_ query: String) {
        if !query.utf8.elementsEqual(snapshot.query.utf8) { snapshot.query = query }
    }

    func belongs(to owner: FilmSearchService) -> Bool {
        service === owner && !invalidated
    }

    func hasDifferentSources(_ signature: String) -> Bool {
        guard let sourceSignature else { self.sourceSignature = signature; return false }
        return sourceSignature != signature
    }

    func configurationChanged(signature: String?) {
        pausedForBackgroundExpiration = false
        singleStreamReconnectPending = false
        sourceSignature = signature
        consecutiveStaleReopens = 0
        observation?.cancel()
        observation = nil
        stopped = true
        enqueue { session in
            await session.releaseBinding()
            session.started = false
            session.invalidated = session.released
            if session.presentationVisible { session.startIfNeeded() }
        }
    }

    func startIfNeeded() {
        pausedForBackgroundExpiration = false
        guard service?.ownsWork(for: self) == true, !invalidated, !released, !snapshot.query.isEmpty else { return }
        if runtimeClosed {
            observation?.cancel(); observation = nil
            transport = transport.renewed()
            allocatedID = nil; runtimeClosed = false; started = false
        }
        if !started {
            started = true; stopped = false; snapshot.loading = true; clearError()
            enqueue { session in await session.open() }
        } else if stopped {
            stopped = false
            enqueue { session in
                if session.allocatedID == nil { await session.open() }
                else { await session.command("resume") }
            }
        } else if error != nil, allocatedID != nil {
            clearError()
            enqueue { session in
                do { try await session.refresh() }
                catch {
                    guard !session.stopped, !session.invalidated, !session.released,
                          !FilmPlaybackError.isCancelled(error) else { return }
                    session.error = FilmPlaybackError.from(error)
                }
            }
        } else if observation == nil, allocatedID != nil {
            observe()
        }
    }

    private var consumers = Set<ObjectIdentifier>()
    private var visibleConsumers = Set<ObjectIdentifier>()

    func setPresentationVisible(_ visible: Bool, owner: AnyObject) {
        let id = ObjectIdentifier(owner)
        consumers.insert(id)
        if visible { visibleConsumers.insert(id) } else { visibleConsumers.remove(id) }
        presentationVisible = !visibleConsumers.isEmpty
        if presentationVisible { startIfNeeded() } else { cancel() }
    }

    func detach(_ owner: AnyObject) {
        let id = ObjectIdentifier(owner)
        consumers.remove(id)
        visibleConsumers.remove(id)
        presentationVisible = !visibleConsumers.isEmpty
        if consumers.isEmpty { service?.release(self) }
        else if !presentationVisible { cancel() }
    }

    func runtimeDidBecomeAvailable() {
        guard presentationVisible, !released, !invalidated, !stopped else { return }
        if allocatedID == nil, runtimeClosed || error != nil {
            startIfNeeded()
            return
        }
        guard allocatedID != nil else { return }
        guard runtimeAvailabilityTask == nil else { return }
        runtimeAvailabilityTask = Task { [weak self] in
            guard let self else { return }
            defer { self.runtimeAvailabilityTask = nil }
            let closed = (await self.transport.borrowedProducer())?.isClosed == true
            guard !self.released, !self.invalidated, !self.stopped, self.presentationVisible,
                  closed || self.observation == nil else { return }
            self.transport = self.transport.renewed()
            self.enqueue { session in
                guard !session.stopped, !session.released, !session.invalidated,
                      session.presentationVisible, session.allocatedID != nil else { return }
                do { try await session.refresh() }
                catch {
                    guard !session.stopped, !session.invalidated, !session.released,
                          !FilmPlaybackError.isCancelled(error) else { return }
                    session.error = FilmPlaybackError.from(error)
                }
            }
        }
    }

    func pauseForBackgroundExpiration() {
        guard !released, !invalidated, !stopped else { return }
        pausedForBackgroundExpiration = true
        observation?.cancel()
        observation = nil
        finishSettlement()
    }

    func applicationWillEnterForeground() {
        guard pausedForBackgroundExpiration || (allocatedID != nil && observation == nil),
              presentationVisible, !released, !invalidated, !stopped else { return }
        pausedForBackgroundExpiration = false
        transport = transport.renewed()
        enqueue { session in
            guard !session.stopped, !session.released, !session.invalidated,
                  session.presentationVisible, session.allocatedID != nil else { return }
            do { try await session.refresh() }
            catch {
                guard !session.stopped, !session.invalidated, !session.released,
                      !FilmPlaybackError.isCancelled(error) else { return }
                session.error = FilmPlaybackError.from(error)
            }
        }
    }

    public func reconnect() {
        guard !released, !invalidated else { return }
        if runtimeClosed || allocatedID == nil {
            startIfNeeded()
            return
        }
        clearError()
        enqueue { session in
            do { try await session.refresh() }
            catch {
                guard !session.stopped, !session.invalidated, !session.released,
                      !FilmPlaybackError.isCancelled(error) else { return }
                session.error = FilmPlaybackError.from(error)
            }
        }
    }

    public func loadMore() {
        guard service?.ownsWork(for: self) == true, !invalidated, !released,
              !snapshot.loading, allocatedID != nil else { return }
        let wasStopped = stopped
        if wasStopped {
            stopped = false
            clearError()
        } else {
            guard snapshot.hasMore else { return }
        }
        snapshot.loading = true
        enqueue { session in
            await session.command(wasStopped ? "resume" : "more")
        }
    }

    /// Retains the Node session and its successful pages.
    public func cancel() {
        pausedForBackgroundExpiration = false
        guard !released, !stopped else { return }
        stopped = true
        consecutiveStaleReopens = 0
        let observer = observation
        observation = nil
        observer?.cancel()
        snapshot.loading = false
        finishSettlement()
        enqueue { session in
            await observer?.value
            if session.allocatedID != nil { await session.command("stop") }
            else { session.snapshot.loading = false; session.finishSettlement() }
        }
    }


    public func drain() async {
        guard snapshot.loading, !pausedForBackgroundExpiration, !stopped, !released, !invalidated else { return }
        await work?.value
        guard snapshot.loading, !pausedForBackgroundExpiration, !stopped, !released, !invalidated else { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { continuation.resume() }
                else { settleWaiters[id] = continuation }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.settleWaiters.removeValue(forKey: id)?.resume() }
        }
    }

    public func refresh() async throws {
        guard let id = allocatedID, !released, !invalidated else { throw FilmSearchError.closed }
        let previous = observation
        observation = nil
        previous?.cancel(); await previous?.value
        do {
            let value = try FilmSearchSnapshot(value: await transport.call("search.snapshot", ["sessionId": .string(id.uuidString.lowercased())]))
            guard !released, !invalidated, !stopped, allocatedID == id else { throw CancellationError() }
            try Task.checkCancellation()
            try accept(value)
        } catch {
            if await reopenIfStale(error, sessionID: id) { return }
            throw error
        }
        consecutiveStaleReopens = 0
        singleStreamReconnectPending = false
        clearError()
        attachmentClient = await transport.borrowedProducer()
        observe()
    }

    public func imageURL(_ path: String) -> URL? {
        guard !path.isEmpty else { return nil }
        if let url = URL(string: path), ["http", "https"].contains(url.scheme?.lowercased() ?? "") { return url }
        return RuntimeHTTPClient.metadataImageURL(path)
    }

    public func context(for card: FilmSearchCard) -> FilmSearchContext {
        FilmSearchContext(session: self, card: card)
    }

    func reference(for cardID: String) -> RuntimeValue? {
        guard let id = allocatedID, !runtimeClosed, !released, !invalidated,
              snapshot.sessionID == id, !cardID.isEmpty else { return nil }
        return .object(["sessionId": .string(id.uuidString.lowercased()), "selectionId": .string(cardID)])
    }

    func release() -> Task<Void, Never> {
        pausedForBackgroundExpiration = false
        if let releaseTask { return releaseTask }
        released = true; invalidated = true; stopped = true
        finishSettlement()
        runtimeAvailabilityTask?.cancel(); runtimeAvailabilityTask = nil
        observation?.cancel()
        let accepted = work, observer = observation
        observation = nil
        let task = Task { [self] in
            await accepted?.value
            await observer?.value
            await releaseBinding()
            work = nil
            workID = nil
        }
        releaseTask = task
        snapshot.loading = false
        finishSettlement()
        return task
    }

    private static func releaseAttachment(_ client: RuntimeHTTPClient, input: RuntimeObject) async {
        guard !client.isClosed else { return }
        do { _ = try await client.call(module: .film, operation: "search.release", parameters: .object(input)) }
        catch {
            if !isStaleOrMissing(error) {
                DebugRuntime.logError(.search, sub: "session", event: "release.error", error: error)
            }
        }
    }

    private func releaseBinding(missing: Bool = false) async {
        guard let id = allocatedID, let client = attachmentClient else { return }
        let input = fields(id)
        allocatedID = nil
        if !missing { await Self.releaseAttachment(client, input: input) }
    }

    private func open() async {
        do {
            guard !stopped, !released, allocatedID == nil else { return }
            guard let client = try await transport.producer() else { throw FilmSearchError.unavailable }
            guard !stopped, !released, !invalidated else { return }
            let response = try await client.call(module: .film, operation: "search.open", parameters: .object([
                "query": .string(snapshot.query),
            ]))
            guard let attachment = response.filmObject?["attachmentId"]?.filmText, !attachment.isEmpty,
                  let rawID = response.filmObject?["sessionId"]?.filmText, let id = UUID(uuidString: rawID) else {
                throw FilmSearchError.invalidResponse
            }
            attachmentID = attachment
            attachmentClient = client
            allocatedID = id
            guard !stopped, !released, !invalidated else { await releaseBinding(); return }
            let value = try FilmSearchSnapshot(value: response)
            DebugRuntime.log(.search, sub: "session", event: "open.ok", level: .debug, data: .object([
                "sessionId": .string(value.sessionID.uuidString.lowercased()),
            ]))
            try accept(value, opening: true)
            consecutiveStaleReopens = 0
            attachmentClient = await transport.borrowedProducer()
            observe()
        } catch {
            await releaseBinding(missing: FilmPlaybackError.from(error).code == "SESSION_NOT_FOUND")
            guard !released, !invalidated else { return }
            snapshot.loading = false
            started = false
            if Self.isStaleOrMissing(error) {
                scheduleStaleReopenIfNeeded()
            } else if !FilmPlaybackError.isCancelled(error) {
                self.error = FilmPlaybackError.from(error)
                DebugRuntime.logError(.search, sub: "session", event: "open.error", error: error)
                let disconnected = (await transport.borrowedProducer())?.isClosed == true
                guard !released, !invalidated else { return }
                self.runtimeClosed = disconnected
            }
            if !snapshot.loading { finishSettlement() }
        }
    }

    private func command(_ action: String) async {
        guard let id = allocatedID, !released else { return }
        guard action == "stop" || !stopped else { return }
        if action == "more", stopped { return }
        do {
            var input = fields(id)
            if action == "more" { input["attachmentId"] = nil }
            input["action"] = .string(action)
            let value = try FilmSearchSnapshot(value: await transport.call("search.command", input))
            guard !released, !invalidated,
                  allocatedID == id, (action == "stop" ? stopped : !stopped) else { return }
            try accept(value, stopping: action == "stop"); clearError()
            if action == "resume" || action == "more" { observe() }
        } catch {
            guard !released, !invalidated else { return }
            snapshot.loading = false
            if Self.isStaleOrMissing(error) {
                if allocatedID == id {
                    await releaseBinding(missing: FilmPlaybackError.from(error).code == "SESSION_NOT_FOUND")
                    if action != "stop" { scheduleStaleReopenIfNeeded() }
                }
            } else if !FilmPlaybackError.isCancelled(error) {
                self.error = FilmPlaybackError.from(error)
                DebugRuntime.logError(.search, sub: "session", event: "command.error", error: error,
                                      data: .object(["action": .string(action)]))
                let disconnected = (await transport.borrowedProducer())?.isClosed == true
                guard !released, !invalidated else { return }
                self.runtimeClosed = disconnected
            }
            if !snapshot.loading { finishSettlement() }
        }
    }

    private func observe() {
        guard observation == nil, !stopped, !released, !invalidated, let id = allocatedID else { return }
        let transport = transport
        observation = Task { [weak self] in
            do {
                guard let after = self?.snapshot.sequence else { return }
                try await transport.snapshots(sessionID: id, after: after) { [weak self] value in
                    try await self?.receive(value, sessionID: id)
                }
            } catch {
                guard !Task.isCancelled, let self, self.allocatedID == id,
                      !self.stopped, !self.released, !self.invalidated, !FilmPlaybackError.isCancelled(error) else { return }
                self.snapshot.loading = false
                if Self.isStaleOrMissing(error) {
                    self.observation = nil
                    self.finishSettlement()
                    let attachment = self.attachmentID
                    self.enqueue { session in
                        guard session.attachmentID == attachment else { return }
                        _ = await session.reopenIfStale(error, sessionID: id)
                    }
                    return
                } else if FilmPlaybackError.from(error).code == "RUNTIME_CONNECTION_FAILED" {
                    if self.pausedForBackgroundExpiration || self.isApplicationInBackground {
                        self.observation = nil
                        self.finishSettlement()
                        return
                    }
                    let failedClient = await transport.borrowedProducer()
                    let health = await failedClient?.verifyHealthAfterConnectionLost() ?? .unavailable
                    guard !Task.isCancelled, !self.stopped, !self.released, !self.invalidated else { return }
                    switch health {
                    case .healthy:
                        self.observation = nil
                        guard !self.singleStreamReconnectPending else {
                            self.error = FilmPlaybackError.from(error)
                            self.finishSettlement()
                            return
                        }
                        self.singleStreamReconnectPending = true
                        self.enqueue { session in
                            do { try await session.refresh() }
                            catch {
                                guard !session.stopped, !session.invalidated, !session.released,
                                      !FilmPlaybackError.isCancelled(error) else { return }
                                session.error = FilmPlaybackError.from(error)
                                session.finishSettlement()
                            }
                        }
                        return
                    case .rebound, .restarted:
                        self.observation = nil
                        self.runtimeDidBecomeAvailable()
                        return
                    case .unavailable:
                        break
                    }
                    self.error = FilmPlaybackError.from(error)
                    self.runtimeClosed = (await transport.borrowedProducer())?.isClosed == true
                    DebugRuntime.logError(.search, sub: "session", event: "observe.error", error: error)
                } else {
                    self.error = FilmPlaybackError.from(error)
                    self.runtimeClosed = (await transport.borrowedProducer())?.isClosed == true
                    DebugRuntime.logError(.search, sub: "session", event: "observe.error", error: error)
                }
                self.finishSettlement()
            }
            guard !Task.isCancelled, let self, self.allocatedID == id else { return }
            self.observation = nil
        }
    }

    private func receive(_ value: FilmSearchSnapshot, sessionID: UUID) throws {
        guard !Task.isCancelled, allocatedID == sessionID, !stopped, !released, !invalidated else { return }
        try accept(value)
        singleStreamReconnectPending = false
        clearError()
    }

    private static func isStaleOrMissing(_ error: Error) -> Bool {
        let code = FilmPlaybackError.from(error).code
        return code == "STALE_SESSION" || code == "SESSION_NOT_FOUND"
    }

    private func reopenIfStale(_ error: Error, sessionID: UUID) async -> Bool {
        guard Self.isStaleOrMissing(error), allocatedID == sessionID else { return false }
        await releaseBinding(missing: FilmPlaybackError.from(error).code == "SESSION_NOT_FOUND")
        guard presentationVisible, !stopped, !released, !invalidated else { return true }
        consecutiveStaleReopens += 1
        if consecutiveStaleReopens > Self.maxConsecutiveStaleReopens {
            snapshot.loading = false
            started = false
            self.error = FilmPlaybackError(code: "STALE_SESSION")
            finishSettlement()
            return true
        }
        started = true
        snapshot.loading = true
        try? await ContinuousClock().sleep(for: Self.staleReopenBackoff)
        guard presentationVisible, !stopped, !released, !invalidated else { return true }
        await open()
        return true
    }

    private func scheduleStaleReopenIfNeeded() {
        guard presentationVisible, !stopped, !released, !invalidated else { return }
        consecutiveStaleReopens += 1
        if consecutiveStaleReopens > Self.maxConsecutiveStaleReopens {
            snapshot.loading = false
            started = false
            self.error = FilmPlaybackError(code: "STALE_SESSION")
            finishSettlement()
            return
        }
        started = true
        snapshot.loading = true
        enqueue { session in
            try? await ContinuousClock().sleep(for: Self.staleReopenBackoff)
            guard session.presentationVisible, !session.stopped, !session.released, !session.invalidated else { return }
            await session.open()
        }
    }

    private func accept(_ value: FilmSearchSnapshot, opening: Bool = false, stopping: Bool = false) throws {
        // Only search.open binds the authoritative key; the local key is a reuse hint.
        guard value.sessionID == allocatedID, opening || value.queryKey.utf8.elementsEqual(snapshot.queryKey.utf8) else {
            throw FilmSearchError.invalidResponse
        }
        if value.invalidated { throw FilmPlaybackError(code: "STALE_SESSION") }
        var value = value
        value.query = snapshot.query
        if !opening, value.sessionID == snapshot.sessionID {
            guard value.sequence > snapshot.sequence else { return }
        }
        if stopping {
            var state = value.retainingDisplay(snapshot)
            state.sequence = value.sequence
            state.loading = false; state.hasMore = value.hasMore; state.noSources = value.noSources
            state.invalidated = value.invalidated
            snapshot = state
        } else {
            snapshot = value.retainingLoadingDisplay(snapshot)
        }
        if !value.loading { finishSettlement() }
    }

    private func enqueue(_ operation: @escaping @MainActor (FilmSearchSession) async -> Void) {
        let previous = work
        let id = UUID()
        workID = id
        work = Task { [self] in
            await previous?.value
            await operation(self)
            if workID == id { work = nil; workID = nil }
        }
    }

    private func fields(_ id: UUID) -> RuntimeObject {
        var result: RuntimeObject = ["sessionId": .string(id.uuidString.lowercased())]
        if let attachmentID { result["attachmentId"] = .string(attachmentID) }
        return result
    }
    private func clearError() {
        if error != nil { error = nil }
    }

    private func finishSettlement() {
        let pending = Array(settleWaiters.values); settleWaiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
    nonisolated deinit {
        MainActor.assumeIsolated {
            self.runtimeAvailabilityTask?.cancel()
            self.observation?.cancel()
            self.finishSettlement()
            if !self.released, let id = self.allocatedID, let client = self.attachmentClient {
                let input = self.fields(id)
                Task { await Self.releaseAttachment(client, input: input) }
            }
        }
    }
}
#endif
