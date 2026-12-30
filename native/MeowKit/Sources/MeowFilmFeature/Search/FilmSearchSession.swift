#if os(iOS) || os(macOS)
import Foundation
import Combine
import MeowDebug
import MeowRuntime

/// A display snapshot and consumer lifetime. Node owns live sources, cursors, rules,
/// cards and search-to-playback facts.
@MainActor
public final class FilmSearchSession: ObservableObject {
    @Published public private(set) var snapshot: FilmSearchSnapshot
    @Published public private(set) var error: FilmPlaybackError?
    private var transport: FilmSearchTransport
    private let sourceSignature: String?
    private weak var service: FilmSearchService?
    private var allocatedID: UUID?
    private var started = false, stopped = false
    private var released = false
    private var runtimeClosed = false
    private var presentationVisible = false
    private(set) var invalidated = false
    private var work: Task<Void, Never>?
    private var observation: Task<Void, Never>?
    private var runtimeAvailabilityTask: Task<Void, Never>?
    private var releaseTask: Task<Void, Never>?
    private var settleWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var staleReopenAttempted = false

    init(query: String, service: FilmSearchService, presentation: FilmSearchSnapshot? = nil) {
        let initial = FilmSearchSnapshot(sessionID: UUID(), query: query)
        snapshot = presentation.map { initial.retainingDisplay($0) } ?? initial
        transport = service.transport.renewed()
        sourceSignature = service.currentSourceSignature
        self.service = service
    }

    func belongs(to owner: FilmSearchService) -> Bool {
        service === owner && !invalidated
    }

    func hasDifferentSources(_ signature: String) -> Bool {
        guard let sourceSignature else { return false }
        return sourceSignature != signature
    }

    func startIfNeeded() {
        guard service?.ownsWork(for: self) == true, !invalidated, !released, !snapshot.query.isEmpty else { return }
        if runtimeClosed {
            observation?.cancel(); observation = nil
            transport = transport.renewed()
            allocatedID = nil; runtimeClosed = false; started = false
        }
        if !started || allocatedID == nil {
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

    func setPresentationVisible(_ visible: Bool) {
        presentationVisible = visible
        if visible { startIfNeeded() }
        else { cancel() }
    }

    func runtimeDidBecomeAvailable() {
        guard presentationVisible, !released, !invalidated else { return }
        guard runtimeAvailabilityTask == nil else { return }
        runtimeAvailabilityTask = Task { [weak self] in
            guard let self else { return }
            defer { self.runtimeAvailabilityTask = nil }
            let borrowed = await self.transport.borrowedProducer()
            guard !Task.isCancelled, self.presentationVisible, !self.released, !self.invalidated else { return }
            if borrowed?.isClosed == true || self.runtimeClosed || (self.allocatedID == nil && self.error != nil) {
                DebugRuntime.log(.search, sub: "session", event: "runtime.recover", level: .info, data: .object([
                    "hadSession": .bool(self.allocatedID != nil),
                ]))
                self.runtimeClosed = true
                self.startIfNeeded()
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
        guard !released, !stopped else { return }
        stopped = true
        let observer = observation
        observation = nil
        observer?.cancel()
        snapshot.loading = false
        if [.idle, .loading].contains(snapshot.siteState) { snapshot.siteState = .cancelled }
        if [.idle, .loading].contains(snapshot.metadataState) { snapshot.metadataState = .cancelled }
        finishSettlement()
        enqueue { session in
            await observer?.value
            if session.allocatedID != nil { await session.command("stop") }
            else { session.snapshot.loading = false; session.finishSettlement() }
        }
    }


    public func drain() async {
        await work?.value
        guard snapshot.loading else { return }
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
        let value: FilmSearchSnapshot
        do { value = try FilmSearchSnapshot(value: await transport.call("search.snapshot", fields(id))) }
        catch {
            if await reopenIfStale(error, sessionID: id) { return }
            throw error
        }
        guard !released, !invalidated, !stopped, allocatedID == id else { throw CancellationError() }
        try Task.checkCancellation()
        try accept(value)
        staleReopenAttempted = false
        clearError()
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
        if let releaseTask { return releaseTask }
        released = true; invalidated = true; stopped = true
        runtimeAvailabilityTask?.cancel(); runtimeAvailabilityTask = nil
        observation?.cancel()
        let accepted = work, observer = observation
        observation = nil
        let task = Task { [self] in
            await accepted?.value
            await observer?.value
            if let id = allocatedID {
                do { _ = try await transport.call("search.release", fields(id)) }
                catch {
                    if Self.isStaleOrMissing(error) { allocatedID = nil }
                    else {
                        self.error = FilmPlaybackError.from(error)
                        DebugRuntime.logError(.search, sub: "session", event: "release.error", error: error)
                    }
                }
            }
            work = nil
        }
        releaseTask = task
        snapshot.loading = false
        if [.idle, .loading].contains(snapshot.siteState) { snapshot.siteState = .cancelled }
        if [.idle, .loading].contains(snapshot.metadataState) { snapshot.metadataState = .cancelled }
        finishSettlement()
        return task
    }

    private func open() async {
        do {
            guard !stopped, !released else { return }
            let response = try await transport.call("search.open", [
                "query": .string(snapshot.query),
            ])
            if let text = response.filmObject?["sessionId"]?.filmText { allocatedID = UUID(uuidString: text) }
            let value = try FilmSearchSnapshot(value: response)
            allocatedID = value.sessionID
            DebugRuntime.log(.search, sub: "session", event: "open.ok", level: .debug, data: .object([
                "sessionId": .string(value.sessionID.uuidString.lowercased()),
            ]))
            guard !stopped, !released, !invalidated else { return }
            try accept(value)
            staleReopenAttempted = false
            observe()
        } catch {
            guard !released, !invalidated else { return }
            snapshot.loading = false
            if Self.isStaleOrMissing(error) {
                allocatedID = nil
                scheduleStaleReopenIfNeeded()
            } else if !FilmPlaybackError.isCancelled(error) {
                self.error = FilmPlaybackError.from(error)
                DebugRuntime.logError(.search, sub: "session", event: "open.error", error: error)
                let disconnected = (await transport.borrowedProducer())?.isClosed == true
                guard !released, !invalidated else { return }
                self.runtimeClosed = disconnected
            }
            finishSettlement()
        }
    }

    private func command(_ action: String) async {
        guard let id = allocatedID, !released else { return }
        guard action == "stop" || !stopped else { return }
        if action == "more", stopped { return }
        do {
            var input = fields(id); input["action"] = .string(action)
            let value = try FilmSearchSnapshot(value: await transport.call("search.command", input))
            guard !released, !invalidated,
                  allocatedID == id, (action == "stop" ? stopped : !stopped) else { return }
            try accept(value, stopping: action == "stop"); clearError()
            if action == "resume" || action == "more" { observe() }
        } catch {
            guard !released, !invalidated else { return }
            snapshot.loading = false
            if action == "stop", Self.isStaleOrMissing(error) {
                allocatedID = nil
            } else if Self.isStaleOrMissing(error), presentationVisible, !stopped, !staleReopenAttempted {
                staleReopenAttempted = true
                observation?.cancel()
                observation = nil
                allocatedID = nil
                await open()
            } else if Self.isStaleOrMissing(error) {
                allocatedID = nil
            } else if !FilmPlaybackError.isCancelled(error) {
                self.error = FilmPlaybackError.from(error)
                DebugRuntime.logError(.search, sub: "session", event: "command.error", error: error,
                                      data: .object(["action": .string(action)]))
                let disconnected = (await transport.borrowedProducer())?.isClosed == true
                guard !released, !invalidated else { return }
                self.runtimeClosed = disconnected
            }
            finishSettlement()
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
                    self.allocatedID = nil
                    self.scheduleStaleReopenIfNeeded()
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
        clearError()
    }

    private static func isStaleOrMissing(_ error: Error) -> Bool {
        let code = FilmPlaybackError.from(error).code
        return code == "STALE_SESSION" || code == "NOT_FOUND"
    }

    private func reopenIfStale(_ error: Error, sessionID: UUID) async -> Bool {
        guard Self.isStaleOrMissing(error), allocatedID == sessionID else { return false }
        observation?.cancel()
        observation = nil
        allocatedID = nil
        guard presentationVisible, !stopped, !released, !invalidated else { return true }
        guard !staleReopenAttempted else { return true }
        staleReopenAttempted = true
        await open()
        return true
    }

    private func scheduleStaleReopenIfNeeded() {
        guard presentationVisible, !stopped, !released, !invalidated, !staleReopenAttempted else { return }
        staleReopenAttempted = true
        enqueue { session in await session.open() }
    }

    private func accept(_ value: FilmSearchSnapshot, stopping: Bool = false) throws {
        guard value.sessionID == allocatedID, value.query.utf8.elementsEqual(snapshot.query.utf8) else {
            throw FilmSearchError.invalidResponse
        }
        if value.sessionID == snapshot.sessionID {
            guard value.sequence > snapshot.sequence else { return }
        }
        if value.invalidated {
            invalidated = true
        }
        if stopping {
            var state = value.retainingDisplay(snapshot)
            state.sequence = value.sequence
            state.siteState = value.siteState; state.metadataState = value.metadataState
            state.loading = value.loading; state.hasMore = value.hasMore; state.noSources = value.noSources
            state.invalidated = value.invalidated
            snapshot = state
        } else {
            snapshot = value.retainingLoadingDisplay(snapshot)
        }
        if !value.loading { finishSettlement() }
    }

    private func enqueue(_ operation: @escaping @MainActor (FilmSearchSession) async -> Void) {
        let previous = work
        work = Task { [self] in
            await previous?.value
            await operation(self)
        }
    }

    private func fields(_ id: UUID) -> RuntimeObject { ["sessionId": .string(id.uuidString.lowercased())] }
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
            if !self.released, let id = self.allocatedID {
                let transport = self.transport
                Task {
                    do { _ = try await transport.call("search.release", ["sessionId": .string(id.uuidString.lowercased())]) }
                    catch { DebugRuntime.logError(.search, sub: "session", event: "deinit.release.error", error: error) }
                }
            }
        }
    }
}
#endif
