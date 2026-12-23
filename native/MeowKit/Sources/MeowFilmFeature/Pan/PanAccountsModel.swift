import Foundation
import Combine
import MeowDebug

public struct PanAccountRow: Identifiable, Equatable {
    public let provider: PanProvider
    public let account: PanAccount?
    public let busy: Bool
    public let isVerifying: Bool
    public let isRefreshing: Bool
    public let isLoggingOut: Bool
    public var id: PanProviderID { provider.id }
    public var actions: [PanAccountAction] { account?.status?.actions ?? [] }
    public var statusTitle: String {
        if account?.errorCode == .corruptStorage { return "账号数据损坏" }
        return account?.status?.title ?? "不可用"
    }
}

@MainActor
public final class PanAccountsModel: ObservableObject {
    @Published public private(set) var rows: [PanAccountRow] = []
    @Published private(set) var notice: PanAccountNotice?
    public private(set) var login: PanLoginModel?
    private(set) var closing: Task<Void, Never>?
    private let service: PanAccountService
    private let accountOperations = PanAccountOperations()
    private var providers: [PanProvider] = []
    private var accounts: [PanProviderID: PanAccount] = [:]
    private enum Operation { case refresh, logout }
    private var pending: [PanProviderID: Operation] = [:]
    private var operations: [PanProviderID: Task<Void, Never>] = [:]
    private var verifyingProviders: Set<PanProviderID> = []
    private struct VerificationKey: Hashable {
        let provider: PanProviderID
        let accountRevision: Int64
    }
    private var attemptedVerifications: Set<VerificationKey> = []
    private var loadID: UUID?
    private var active = false
    private var loading: Task<Void, Never>?
    private var syncing: Task<Void, Never>?
    private var loaded = false

    public init(service: PanAccountService) { self.service = service }

    private var refreshingProviders: Set<PanProviderID> {
        Set(pending.compactMap { $0.value == .refresh ? $0.key : nil })
    }
    private var loggingOutProviders: Set<PanProviderID> {
        Set(pending.compactMap { $0.value == .logout ? $0.key : nil })
    }

    public func preloadLocal() async {
        providers = service.providers()
        do {
            let current = try await service.accounts()
            loadAccounts(current)
        } catch {
            if !panCancelled(error) { notice = PanAccountNotice(error) }
        }
        publish()
    }

    private func loadAccounts(_ current: [PanAccount]) {
        accounts = Dictionary(uniqueKeysWithValues: current.map { ($0.provider, $0) })
        loaded = true
    }

    /// Entry and foreground read the native owner off the main thread. They neither
    /// wait for retired online operations nor validate credentials upstream.
    public func start() {
        active = true
        notice = nil
        providers = service.providers()
        guard !loaded, loading == nil else {
            publish()
            if loaded { syncRuntimeStatusesAndVerify() }
            return
        }
        beginLoad()
    }

    public func reload() {
        active = true
        notice = nil
        providers = service.providers()
        loaded = false
        beginLoad()
    }

    private func beginLoad() {
        let id = UUID()
        loadID = id
        loading = Task { [weak self, service] in
            do {
                let current = try await service.accounts()
                guard let self, self.loadID == id, active && !Task.isCancelled else { return }
                loadAccounts(current)
            } catch {
                guard let self, self.loadID == id, active && !Task.isCancelled else { return }
                accounts.removeAll()
                if !panCancelled(error) { notice = PanAccountNotice(error) }
            }
            guard let self, self.loadID == id, active && !Task.isCancelled else { return }
            self.loading = nil
            self.loadID = nil
            self.publish()
            self.syncRuntimeStatusesAndVerify()
        }
    }

    /// Entering the page mirrors runtime-detected expiry (`pan.settings.get`) before any
    /// local `pan.refresh` verification. Offline runtime failures keep the loaded rows.
    private func syncRuntimeStatusesAndVerify() {
        guard active, syncing == nil else { return }
        var task: Task<Void, Never>?
        task = Task { [weak self, service] in
            let synced: [PanAccount]?
            do { synced = try await service.syncRuntimeStatuses() }
            catch {
                if !panCancelled(error) {
                    DebugRuntime.logError(.storage, sub: "pan.accounts", event: "runtime.status.sync.error", error: error)
                }
                synced = nil
            }
            guard let self, self.active, self.syncing == task, !Task.isCancelled else { return }
            if let synced {
                for account in synced { self.accept(account) }
                self.publish()
            }
            self.syncing = nil
            self.verifyUnverifiedAccounts()
        }
        syncing = task
    }

    public func close() async {
        active = false
        loaded = false
        loading?.cancel()
        syncing?.cancel()
        syncing = nil
        for (provider, operation) in pending where operation == .refresh { operations[provider]?.cancel() }
        closeLogin()
        let load = loading
        loading = nil
        let drain = accountOperations.drainAll()
        await load?.value
        await drain?.value
        await closing?.value
        publish()
    }

    deinit {
        loading?.cancel()
        syncing?.cancel()
        for (provider, operation) in pending where operation == .refresh { operations[provider]?.cancel() }
    }

    @discardableResult
    public func refresh(_ provider: PanProviderID) -> Task<Void, Never>? {
        guard active, pending[provider] == nil, accounts[provider]?.configured == true else { return nil }
        begin(provider, .refresh)
        let drain = accountOperations.drain(provider)
        let task = Task { [weak self, service] in
            await drain?.value
            guard self?.pending[provider] == .refresh else { return }
            do {
                let account = try await service.refresh(provider)
                guard let self, pending[provider] == .refresh else { return }
                accept(account)
            } catch {
                guard let self, pending[provider] == .refresh else { return }
                // Only a real authentication failure changes validity. Local
                // projection also observes a newer native edit after a late RPC.
                do {
                    if let account = try await service.accounts().first(where: { $0.provider == provider }) {
                        guard pending[provider] == .refresh else { return }
                        accounts[provider] = account
                    }
                } catch let reloadError {
                    DebugRuntime.logError(.storage, sub: "pan.accounts", event: "refresh.reload.error", error: reloadError,
                                          data: .object(["provider": .string(provider.rawValue)]))
                }
                if !panCancelled(error) { notice = PanAccountNotice(error) }
            }
            self?.finish(provider, .refresh)
        }
        operations[provider] = task
        return task
    }

    public func logout(_ provider: PanProviderID) {
        guard active, accounts[provider] != nil, pending[provider] != .logout else { return }
        if login?.provider.id == provider { closeLogin() }
        let previous = operations[provider]
        let drain = accountOperations.drain(provider)
        begin(provider, .logout)
        let task = Task { [weak self, service] in
            await previous?.value
            await drain?.value
            do {
                let account = try await service.clear(provider)
                self?.accept(account)
            } catch {
                if !panCancelled(error) { self?.notice = PanAccountNotice(error) }
            }
            self?.finish(provider, .logout)
        }
        operations[provider] = task
    }

    public func openLogin(_ provider: PanProviderID, manual: Bool = false) -> PanLoginModel? {
        guard active, login == nil, pending[provider] == nil,
              accounts[provider]?.status != nil,
              let definition = providers.first(where: { $0.id == provider }) else { return nil }
        notice = nil
        let model = PanLoginModel(provider: definition, service: service, operations: accountOperations, manual: manual) { [weak self] account in
            guard let self else { return }
            accept(account)
            publish()
        }
        login = model
        return model
    }

    public func closeLogin() {
        guard let login else { return }
        let notice = login.saved ? login.notice : nil
        login.close(); self.login = nil
        closing = accountOperations.drainAll()
        if let notice { self.notice = notice }
        publish()
    }

    private func begin(_ provider: PanProviderID, _ operation: Operation) {
        notice = nil; pending[provider] = operation; publish()
    }
    private func finish(_ provider: PanProviderID, _ operation: Operation) {
        guard pending[provider] == operation else { return }
        operations[provider] = nil; pending[provider] = nil; publish()
    }
    private func accept(_ account: PanAccount) {
        if let old = accounts[account.provider]?.revision, let revision = account.revision, old > revision { return }
        accounts[account.provider] = account
    }
    private func publish() {
        rows = providers.map { provider in
            .init(provider: provider,
                  account: accounts[provider.id],
                  busy: pending[provider.id] != nil,
                  isVerifying: verifyingProviders.contains(provider.id),
                  isRefreshing: refreshingProviders.contains(provider.id),
                  isLoggingOut: loggingOutProviders.contains(provider.id))
        }
    }

    private func verifyUnverifiedAccounts() {
        guard active else { return }
        for provider in providers {
            guard let account = accounts[provider.id], account.configured == true,
                  account.status == .unverified, pending[provider.id] == nil else { continue }
            verify(provider.id, account: account)
        }
    }

    /// Unverified local credentials are validated in the background once per
    /// `(provider, accountRevision)`; the row shows `验证中` while it runs.
    private func verify(_ provider: PanProviderID, account: PanAccount) {
        guard active, let revision = account.revision,
              attemptedVerifications.insert(.init(provider: provider, accountRevision: revision)).inserted else { return }
        verifyingProviders.insert(provider)
        publish()
        let drain = accountOperations.drain(provider)
        Task { [weak self, service] in
            await drain?.value
            do {
                let verified = try await service.refresh(provider)
                if let self, self.active { self.accept(verified) }
            } catch {
                if let self, self.active, !panCancelled(error) {
                    do {
                        if let current = try await service.accounts().first(where: { $0.provider == provider }),
                           self.active {
                            self.accept(current)
                        }
                    } catch let reloadError {
                        DebugRuntime.logError(.storage, sub: "pan.accounts", event: "verify.reload.error", error: reloadError,
                                              data: .object(["provider": .string(provider.rawValue)]))
                    }
                }
            }
            guard let self else { return }
            self.verifyingProviders.remove(provider)
            self.publish()
        }
    }
}

/// The App-owned account model retains real online start/cancel receipts across
/// page lifetimes. Admission is synchronous; presentation tasks never cancel it.
@MainActor
final class PanAccountOperations {
    private struct Key: Hashable {
        let provider: PanProviderID
        let local: Bool
    }
    private struct Pending {
        let id: UUID
        let drain: Task<Void, Never>
    }
    private var pending: [Key: Pending] = [:]

    func perform<Value: Sendable>(_ provider: PanProviderID,
                                 operation: @escaping @MainActor @Sendable () async throws -> Value) -> Task<Value, Error> {
        enqueue(Key(provider: provider, local: false), operation: operation)
    }

    /// A local credential edit must not wait for a retired network start/cancel.
    /// Both lanes remain retained until their actual execution has finished.
    func performLocal<Value: Sendable>(_ provider: PanProviderID,
                                      operation: @escaping @MainActor @Sendable () async throws -> Value) -> Task<Value, Error> {
        enqueue(Key(provider: provider, local: true), operation: operation)
    }

    private func enqueue<Value: Sendable>(_ key: Key,
                                         operation: @escaping @MainActor @Sendable () async throws -> Value) -> Task<Value, Error> {
        let prior = pending[key]?.drain
        let id = UUID()
        // Admission happens synchronously with the user's action, before any
        // page can close or enqueue a successor. This task is never UI-cancelled.
        let work = Task {
            await prior?.value
            return try await operation()
        }
        let drain = Task { [weak self] in
            _ = await work.result
            if self?.pending[key]?.id == id { self?.pending[key] = nil }
        }
        pending[key] = Pending(id: id, drain: drain)
        return work
    }

    func drain(_ provider: PanProviderID) -> Task<Void, Never>? {
        let drains = pending.filter { $0.key.provider == provider }.map { $0.value.drain }
        guard !drains.isEmpty else { return nil }
        return Task { for drain in drains { await drain.value } }
    }
    func drainAll() -> Task<Void, Never>? {
        let drains = pending.values.map(\.drain)
        guard !drains.isEmpty else { return nil }
        return Task { for drain in drains { await drain.value } }
    }
}
