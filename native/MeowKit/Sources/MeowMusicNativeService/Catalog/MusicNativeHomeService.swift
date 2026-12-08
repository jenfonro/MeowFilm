import Foundation
import MeowJSON
import MeowContracts
import MeowDebug
import MeowMusicPlatform

struct MusicNativeHomeLoad {
    let id: UUID
    let source: MusicPublicBrowsePlatform
    let sourceRevision: Int
    let binding: MusicNativeHomeBinding
    var nextCursor: String?
    var sections: [MusicNativePublicBrowseSection] = []
}
struct MusicNativeHomeReadResult: Sendable {
    let id: UUID
    let result: Result<MusicPublicBrowsePage, MusicServiceError>
}

struct MusicNativeHomeFirstRead {
    let load: MusicNativeHomeLoad
    let task: Task<MusicNativeHomeReadResult, Never>
    var completed = false
    var delivered = false
    var notificationHandled = false
    /// One notification may transfer a result to a replacement page waiter.
    var handoff = false
}

extension MusicHomeCatalogService {
    /// Implemented home/channel catalogue providers, in settings order.
    static let homeSources: [MusicPublicBrowsePlatform] = [.netease, .kugou]
    public func homeSourceSelection() throws -> MusicHomeSourceSelection {
        try check()
        // Every read reports the durable value, never a remembered guess.
        return homeSourceSelection(try loadHomeSource())
    }
    private func homeSourceSelection(_ value: (platform: MusicPublicBrowsePlatform, revision: Int)) -> MusicHomeSourceSelection {
        .init(selected: value.platform, revision: value.revision,
              available: Self.homeSources.filter(enabledPlatforms.contains))
    }
    public func selectHomeSource(_ source: MusicPublicBrowsePlatform, ifRevision: Int) throws -> MusicHomeSourceSelection {
        try check(); try requireHomeSource(source)
        let current = try loadHomeSource()
        try musicRequire(current.revision == ifRevision, .staleRevision)
        guard current.platform != source else { return homeSourceSelection(current) }
        let saved: (platform: MusicPublicBrowsePlatform, revision: Int) =
            try transaction([.catalogSource]) { state in
            let revision = state.catalogSource.revision
            try musicRequire(revision == ifRevision, .staleRevision)
            try musicRequire(revision < musicMaxSafeInteger, .limit)
            state.catalogSource.revision = revision + 1
            state.catalogSource.platform = source.rawValue
            return (platform: source, revision: revision + 1)
        }
        adoptHomeSource(saved)
        return homeSourceSelection(saved)
    }
    /// Reads and adopts the durable choice. A storage failure is reported; it
    /// never becomes a request against a default platform.
    func loadHomeSource() throws -> (platform: MusicPublicBrowsePlatform, revision: Int) {
        let value = try read().catalogSource
        guard (0...musicMaxSafeInteger).contains(value.revision),
              let platform = MusicPublicBrowsePlatform(rawValue: value.platform),
              Self.homeSources.contains(platform) else {
            throw MusicServiceError.corruptStorage
        }
        let result = (platform: platform, revision: value.revision)
        adoptHomeSource(result)
        return result
    }
    private func adoptHomeSource(_ value: (platform: MusicPublicBrowsePlatform, revision: Int)) {
        let previous = homeSource
        homeSource = value
        if let previous, previous.platform != value.platform || previous.revision != value.revision { retireHomeSource() }
    }
    /// Retires request caches and cursors. The single display snapshot retains
    /// its own source identity. Never call inside access/authorization perform.
    public func clearCachedHome() {
        homeCache = nil
    }
    private func retireHomeSource() {
        homeCache = nil; homeLoad = nil
        homeFirstRead = nil
        lastHomeRefreshObservation = nil

        for observer in homeObservers.values { observer.yield(()) }
    }
    func currentHomeSource() throws -> MusicPublicBrowsePlatform {
        try check()
        let source = try homeSource?.platform ?? loadHomeSource().platform
        try requireHomeSource(source)
        return source
    }
    func requireHomeSource(_ source: MusicPublicBrowsePlatform) throws {
        try requirePlatform(source.rawValue)
        try musicRequire(Self.homeSources.contains(source), .unsupported)
    }
    /// A result publishes only for the source and revision it was requested for.
    func checkHomeSource(_ source: MusicPublicBrowsePlatform, revision: Int) throws {
        try check(); try requireHomeSource(source)
        try musicRequire(homeSource?.platform == source && (homeSource?.revision ?? 0) == revision, .staleResult)
    }
    /// Each guest source owns a revocable binding; a NetEase account change
    /// never retires or reloads KuGou content.
    private func anonymousHomeBinding(_ source: MusicPublicBrowsePlatform) -> MusicNativeHomeBinding {
        if let value = anonymousHomeBindings[source] { return value }
        let value = MusicNativeHomeBinding(scope: source == .netease ? "netease:guest" : "kugou:guest",
                                           generation: 0, loggedIn: false)
        anonymousHomeBindings[source] = value
        return value
    }
    private func currentHomeDisplayScope(source: MusicPublicBrowsePlatform = .netease) async throws -> MusicNativeCacheScope {
        try check(); try requireHomeSource(source)

        let value: MusicNativeCacheScope
        if source == .netease, let accounts {
            value = try await accounts.nativeHomeDisplayScope()
        } else {
            let guest = anonymousHomeBinding(source)
            value = .init(scope: guest.scope, authorization: guest.authorization)
        }
        try check()
        try value.authorization.check()
        if source == .netease { lastHomeScope = value.scope }
        return value
    }
    func currentHomeBinding(source: MusicPublicBrowsePlatform = .netease) async throws -> MusicNativeHomeBinding {
        try check(); try requireHomeSource(source)

        let binding: MusicNativeHomeBinding
        if source == .netease, let accounts {
            binding = try await requests.perform(label: "musicHome") { try await accounts.nativeHomeBinding() }
        } else { binding = anonymousHomeBinding(source) }
        try check(); try binding.authorization.check()
        if source == .netease { lastHomeScope = binding.scope }
        return binding
    }
    func checkHomeBinding(_ binding: MusicNativeHomeBinding) async throws {
        try check(); try binding.authorization.check()
        if !anonymousHomeBindings.values.contains(binding) {
            guard let accounts else { throw MusicServiceError.staleResult }
            try await accounts.checkNativeHomeBinding(binding)
        }
        try check(); try binding.authorization.check()
    }
    public func homeChanges() async -> AsyncStream<Void> {
        guard !closed else { return AsyncStream { $0.finish() } }
        let id = UUID(), pair = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let continuation = pair.continuation
        homeObservers[id] = continuation
        let task: Task<Void, Never>?
        if accounts != nil {
            let previousScope = lastHomeScope
            let previousObservation = lastHomeObservation
            let baseline = try? await currentHomeDisplayScope()
            let initialChange = previousScope != nil && (previousScope != baseline?.scope ||
                (previousObservation != nil && previousObservation != baseline))
            if let baseline { lastHomeObservation = baseline }
            let stream = await sessions.accountChanges()
            task = Task { [weak self] in
                var previous = baseline, pending = initialChange
                for await _ in stream {
                    guard !Task.isCancelled, let self else { break }
                    let change = await self.homeAccountChange(previous: previous, pending: pending)
                    guard !Task.isCancelled else { break }
                    previous = change.binding; pending = false
                    if change.changed { continuation.yield(()) }
                }
                continuation.finish()
            }
        } else { task = nil }
        continuation.onTermination = { [weak self] _ in
            task?.cancel()
            Task { await self?.removeHomeObserver(id) }
        }
        if closed || Task.isCancelled {
            task?.cancel(); removeHomeObserver(id); continuation.finish()
        }
        return pair.stream
    }
    private func removeHomeObserver(_ id: UUID) { homeObservers.removeValue(forKey: id) }
    /// A source not yet read is treated as NetEase-scoped (conservative reload).
    private func homeFollowsNeteaseAccount() async -> Bool { homeSource?.platform != .kugou }
    private func homeAccountChange(previous: MusicNativeCacheScope?, pending: Bool) async
        -> (binding: MusicNativeCacheScope?, changed: Bool) {
        guard !closed else { return (previous, false) }
        let knownScope = lastHomeScope
        do {
            let current = try await currentHomeDisplayScope()
            try check(); try current.authorization.check()
            // Initial acquisition may have been busy while a page succeeded.
            // Its recorded scope/revision must still participate in detecting
            // a logout coalesced into the first notification.
            let recoveredChange = previous == nil && knownScope != nil &&
                knownScope != current.scope
            let changed = pending || recoveredChange || (previous != nil && previous != current)
            lastHomeObservation = current
            // Observation can retire a revoked request cache, never display
            // data. Its local revision is not the live binding's revision.
            if let cached = homeCache, cached.source == .netease,
               cached.scope != current.scope ||
                homeLoad?.binding.authorization.isActive == false { homeCache = nil }
            guard changed, homeSource?.platform != .kugou else { return (current, false) }
            if var read = homeFirstRead, read.load.source == .netease,
               read.load.sourceRevision == (homeSource?.revision ?? 0), !read.load.binding.loggedIn,
               read.load.binding.scope == current.scope, read.load.binding.authorization.isActive {
                // A late account notification must not start another guest
                // read after success or failure was already delivered. If the
                // old page is still waiting, transfer this same task once.
                if read.delivered || read.notificationHandled { return (current, false) }
                read.handoff = true; read.notificationHandled = true; homeFirstRead = read
            }
            lastHomeRefreshObservation = current
            return (current, true)
        } catch {
            guard !closed, !Task.isCancelled else { return (previous, false) }
            let failure = MusicServiceError.sanitized(error)
            let revoked = previous?.authorization.isActive == false
            let changed = pending || revoked ||
                failure.isAuthenticationFailure || [.staleAccess, .staleResult, .accessUnavailable].contains(failure)
            if changed, homeLoad?.binding.authorization.isActive == false,
               homeCache?.source == .netease { homeCache = nil }
            if changed, homeSource?.platform != .kugou,
               var read = homeFirstRead, read.load.source == .netease,
               read.load.sourceRevision == (homeSource?.revision ?? 0), !read.load.binding.loggedIn,
               read.load.binding.authorization.isActive {
                // A transient local observation failure can retire a waiter
                // too. Hand off the active guest task before yielding.
                if read.delivered || read.notificationHandled { return (previous, false) }
                read.handoff = true; read.notificationHandled = true; homeFirstRead = read
            }
            // Busy/network failures are not guest success. Keep the baseline
            // so the next real notification can still detect its replacement.
            return (previous, changed && homeSource?.platform != .kugou)
        }
    }
    public func restoredHome() async throws -> MusicPublicBrowsePage? {
        let source = try currentHomeSource(), revision = homeSource?.revision ?? 0
        if !homeDisplayPrepared {
            if let store = homeSnapshot { homeDisplay = try store.readDisplay() }
            homeDisplayPrepared = true
        }
        guard let display = homeDisplay, display.source == source else { return nil }
        // Last-success snapshots deliberately carry no account binding. Retain
        // public albums/songs, but only a live scoped read may publish private
        // entrances, including a section's account-only navigation action.
        var page = display.page
        page.sections = page.sections.compactMap { section in
            var section = section
            section.items.removeAll { $0.requiresAccount }
            section.tabs = section.tabs.compactMap { tab in
                var tab = tab
                tab.items.removeAll { $0.requiresAccount }
                return tab.items.isEmpty ? nil : tab
            }
            if !section.tabs.contains(where: { $0.id == section.selectedTab }) {
                section.selectedTab = section.tabs.first?.id ?? ""
            }
            if let channel = section.channel,
               [.vip, .artistActivity].contains(channel.kind) { section.channel = nil }
            return section.items.isEmpty && section.tabs.isEmpty ? nil : section
        }
        let songs = try await publicSongMetadata(page)
        let sections = try publicSections(page, prefix: source.rawValue + ":home:", songs: songs)
        try checkHomeSource(source, revision: revision)
        return .init(sections: sections)
    }
    public func homePage(cursor: String?, refresh: Bool) async throws -> MusicPublicBrowsePage {
        try await scopedHomePage(.home, cursor: cursor, refresh: refresh)
    }
    func scopedHomePage(_ destination: MusicPublicBrowseDestination, cursor: String?, refresh: Bool) async throws -> MusicPublicBrowsePage {

        let selectedSource = try currentHomeSource(), sourceRevision = homeSource?.revision ?? 0
        let source: MusicPublicBrowsePlatform
        if case .channel(let channel, _) = destination {
            try requireHomeSource(channel.platform); source = channel.platform
        } else { source = selectedSource }
        let binding = try await currentHomeBinding(source: source)
        try checkHomeSource(selectedSource, revision: sourceRevision)
        if destination == .home {
            if cursor == nil {
                let read = beginHomeFirstRead(source: source, sourceRevision: sourceRevision,
                                             binding: binding, refresh: refresh)
                return try await waitForHomeFirstRead(read)
            }
            guard let load = homeLoad, load.source == source, load.sourceRevision == sourceRevision,
                  load.binding == binding, load.nextCursor == cursor else { throw MusicServiceError.staleResult }
            do { return try await readHomeBatch(load, cursor: cursor) }
            catch {
                let failure = MusicServiceError.sanitized(error)
                if failure.isAuthenticationFailure, binding.loggedIn, source == .netease {
                    // A continuation caller must never append guest page one
                    // to its old account's tail. Transfer replacement to the
                    // observed first-page refresh instead.
                    _ = try await recoverHomeFirstRead(after: load, notify: true)
                }
                throw failure
            }
        }
        let name = source.rawValue + ":" + MusicNativePublicBrowseDiscovery.key(destination)
        let key = name + ":" + String(sourceRevision) + ":" + String(binding.generation)
        let position = try MusicNativePublicBrowseCursor.read(cursor, key: key)
        let value = try await readHomeContent(destination, position: position, source: source, binding: binding)
        try await checkHomeBinding(binding)
        try checkHomeSource(selectedSource, revision: sourceRevision)
        let songs = try await publicSongMetadata(value)
        try await checkHomeBinding(binding)
        try checkHomeSource(selectedSource, revision: sourceRevision)
        return try binding.authorization.perform {
            try finishHome(value, destination: destination, position: position, key: key,
                           source: source, songs: songs)
        }
    }

    private func readHomeContent(_ destination: MusicPublicBrowseDestination, position: MusicNativePublicBrowseCursor,
                                 source: MusicPublicBrowsePlatform, binding: MusicNativeHomeBinding) async throws
        -> MusicNativePublicBrowseDiscovery {
        let port = publicPlatforms, account = accounts
        return try await requests.perform(label: "musicHome") {
            if source == .netease, case .channel(let channel, _) = destination, channel.kind == .vip {
                return try await port.browseVIP(binding: binding)
            }
            if source == .netease, let account, binding.loggedIn {
                return try await port.browseAccountHome(destination, remote: position.remote,
                    account: account, binding: binding)
            }
            if source == .netease, case .channel(let channel, _) = destination,
               channel.kind == .artistActivity { return .init() }
            return try await port.browseDiscovery(destination, source: source,
                remote: position.remote)
        }
    }

    private func beginHomeFirstRead(source: MusicPublicBrowsePlatform, sourceRevision: Int,
                                    binding: MusicNativeHomeBinding, refresh: Bool)
        -> MusicNativeHomeFirstRead {
        // Callers have fenced the source after acquiring this binding. A late
        // binding acquisition alone must never evict a newer source's cache.
        if let cached = homeCache, cached.source == source,
           cached.scope != binding.scope || cached.revision != binding.generation { homeCache = nil }
        if var read = homeFirstRead, read.load.source == source, read.load.sourceRevision == sourceRevision,
           read.load.binding == binding, !read.completed || read.handoff {
            read.handoff = false; homeFirstRead = read
            return read
        }
        let cached: MusicNativePublicBrowseDiscovery?
        if !refresh, let value = homeCache, value.source == source, value.scope == binding.scope,
           value.revision == binding.generation, value.expires > now() { cached = value.page }
        else { cached = nil }
        // Even the same account's first-page replay gets its own cursor chain.
        let load = MusicNativeHomeLoad(id: UUID(), source: source, sourceRevision: sourceRevision,
                                       binding: binding, nextCursor: nil)
        homeLoad = load
        let task = Task { await self.runHomeFirstRead(load, cached: cached) }
        let notified = !binding.loggedIn && lastHomeRefreshObservation?.scope == binding.scope &&
            lastHomeRefreshObservation?.authorization.isActive == true
        let read = MusicNativeHomeFirstRead(load: load, task: task, notificationHandled: notified)
        homeFirstRead = read
        return read
    }

    private func runHomeFirstRead(_ load: MusicNativeHomeLoad, cached: MusicNativePublicBrowseDiscovery?) async -> MusicNativeHomeReadResult {
        defer {
            if homeFirstRead?.load.id == load.id { homeFirstRead?.completed = true }
        }
        do {
            let page = try await readHomeBatch(load, cursor: nil, cached: cached)
            return .init(id: load.id, result: .success(page))
        } catch {
            let failure = MusicServiceError.sanitized(error)
            if failure.isAuthenticationFailure, load.binding.loggedIn, load.source == .netease {
                do {
                    let guest = try await recoverHomeFirstRead(after: load, notify: false)
                    return await guest.task.value
                } catch {
                    return .init(id: load.id, result: .failure(MusicServiceError.sanitized(error)))
                }
            }
            return .init(id: load.id, result: .failure(failure))
        }
    }

    private func recoverHomeFirstRead(after failed: MusicNativeHomeLoad, notify: Bool) async throws
        -> MusicNativeHomeFirstRead {
        let binding = try await currentHomeBinding(source: failed.source)
        try checkHomeSource(failed.source, revision: failed.sourceRevision)
        try musicRequire(!binding.loggedIn && binding != failed.binding, .staleResult)
        // Account observation may have already started this exact guest read
        // while binding acquisition suspended. Reuse success and failure once.
        let read: MusicNativeHomeFirstRead
        if let current = homeFirstRead, current.load.source == failed.source,
           current.load.sourceRevision == failed.sourceRevision, current.load.binding == binding {
            read = current
        } else {
            try musicRequire(homeLoad?.id == failed.id, .staleResult)
            read = beginHomeFirstRead(source: failed.source, sourceRevision: failed.sourceRevision,
                                      binding: binding, refresh: true)
        }
        if notify, !read.delivered, !read.notificationHandled, homeFirstRead?.load.id == read.load.id {
            homeFirstRead?.handoff = true; homeFirstRead?.notificationHandled = true
            for observer in homeObservers.values { observer.yield(()) }
        }
        return read
    }

    private func waitForHomeFirstRead(_ read: MusicNativeHomeFirstRead) async throws -> MusicPublicBrowsePage {
        let result = await read.task.value
        try check()
        try musicRequire(homeLoad?.id == result.id, .staleResult)
        if case .success = result.result, let load = homeLoad {
            try await checkHomeBinding(load.binding)
            try checkHomeSource(load.source, revision: load.sourceRevision)
            try musicRequire(homeLoad?.id == result.id, .staleResult)
            return try load.binding.authorization.perform {
                if homeFirstRead?.load.id == result.id { homeFirstRead?.delivered = true }
                return try result.result.get()
            }
        }
        if homeFirstRead?.load.id == result.id { homeFirstRead?.delivered = true }
        return try result.result.get()
    }

    private func readHomeBatch(_ load: MusicNativeHomeLoad, cursor: String?,
                               cached: MusicNativePublicBrowseDiscovery? = nil) async throws -> MusicPublicBrowsePage {
        try checkHomeSource(load.source, revision: load.sourceRevision)
        try musicRequire(homeLoad?.id == load.id, .staleResult)
        let key = load.source.rawValue + ":home:" + String(load.sourceRevision) + ":" +
            String(load.binding.generation) + ":" + load.id.uuidString
        let position = try MusicNativePublicBrowseCursor.read(cursor, key: key)
        let value: MusicNativePublicBrowseDiscovery
        if let cached { value = cached }
        else { value = try await readHomeContent(.home, position: position, source: load.source, binding: load.binding) }
        try await checkHomeBinding(load.binding)
        try checkHomeSource(load.source, revision: load.sourceRevision)
        let songs = try await publicSongMetadata(value)
        try await checkHomeBinding(load.binding)
        try checkHomeSource(load.source, revision: load.sourceRevision)
        guard var current = homeLoad, current.id == load.id,
              cursor == nil || current.nextCursor == cursor else { throw MusicServiceError.staleResult }
        return try load.binding.authorization.perform {
            let page = try finishHome(value, destination: .home, position: position, key: key,
                                      source: load.source, songs: songs)
            if value.sections.contains(where: { $0.error != nil }) { return page }
            current.nextCursor = page.cursor
            current.sections = cursor == nil ? value.sections : mergeHomeSections(current.sections, value.sections)
            let display = try MusicNativeHomeSnapshot.references(.init(sections: current.sections), sourceOwner: { try database.sourceOwner(key: $0) })
            homeLoad = current
            if cached != nil { return page }
            homeDisplay = (load.source, .init(sections: current.sections)); homeDisplayPrepared = true
            if cursor == nil {
                homeCache = (load.source, load.binding.scope, load.binding.generation,
                             now().addingTimeInterval(3600), value)
            }
            if let store = homeSnapshot { try store.writeDisplay(display, source: load.source) }
            return page
        }
    }

    private func mergeHomeSections(_ previous: [MusicNativePublicBrowseSection], _ next: [MusicNativePublicBrowseSection])
        -> [MusicNativePublicBrowseSection] {
        var result = previous
        for section in next {
            if let index = result.firstIndex(where: { $0.id == section.id && $0.layout == section.layout }) {
                var ids = Set(result[index].items.map(\.id))
                var merged = section
                merged.items = result[index].items + section.items.filter { ids.insert($0.id).inserted }
                result[index] = merged
            } else { result.append(section) }
        }
        return result
    }
    private func finishHome(_ value: MusicNativePublicBrowseDiscovery, destination: MusicPublicBrowseDestination,
                            position: MusicNativePublicBrowseCursor, key: String, source: MusicPublicBrowsePlatform,
                            songs: [Data: MusicSongRecord]) throws -> MusicPublicBrowsePage {
        try check()
        let prefix = source.rawValue + ":" + MusicNativePublicBrowseDiscovery.key(destination) + ":"
        let sections = try publicSections(value, prefix: prefix, songs: songs)
        let next = try value.next.map { remote in
            return try position.encode(key: key, offset: position.offset + 1, remote: remote)
        }
        return .init(sections: sections, cursor: next, filters: value.filters, selectedFilter: value.selected,
                     notice: value.notice, consumed: value.consumed)
    }
}

extension MusicHomeCatalogService {
    public func importHomeTransferField(_ raw: String?) throws {
        guard let raw, ["wy", "kg"].contains(raw), let platform = MusicPublicBrowsePlatform(rawValue: raw) else { return }
        let current = try homeSourceSelection()
        if current.selected != platform { _ = try selectHomeSource(platform, ifRevision: current.revision) }
    }
}
