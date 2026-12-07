#if os(iOS) || os(macOS)
import MeowUI
import MeowContracts
import MeowMusicNativeService
import MeowMusicPlatform
import Foundation
import Combine

@MainActor
final class MusicFMSettingsViewModel: ObservableObject {
    @Published private(set) var pendingChoice: String?
    @Published private(set) var error: String?
    @Published private(set) var selectionCompleted = false
    @Published private(set) var selection: MusicHomeAction?
    private let owner: MusicViewModel
    private let requireActiveFM: Bool
    private var accountSnapshot: [MusicAccountPlatform: MusicAccountSnapshot]?
    private var closed = false
    private var work: Task<Void, Never>?
    private var lastFailure: String?
    private var reloadRequested = false

    init(owner: MusicViewModel, requireActiveFM: Bool = false) {
        self.owner = owner
        self.requireActiveFM = requireActiveFM
        selection = owner.activeHomeFM
    }

    var hasAccess: Bool {
        !closed && accountSnapshot == owner.accountSnapshots && !owner.isClosed
    }

    func syncAccess() {
        guard !closed, !owner.isClosed, accountSnapshot != owner.accountSnapshots else { return }
        accountSnapshot = owner.accountSnapshots
        invalidate()
        readSelection()
    }

    func select(_ choice: MusicFMModeChoice) {
        guard hasAccess, work == nil, !requireActiveFM || owner.isFMActive,
              !owner.isFMActive || !choice.matches(selection) || lastFailure != nil else { return }
        let access = owner.accountSnapshots
        pendingChoice = choice.id
        error = nil; lastFailure = nil; selectionCompleted = false
        work = Task { [weak self] in
            guard let self else { return }
            defer { finish() }
            do {
                try await owner.playHomeAction(choice.action, title: choice.title, forceReload: true)
                guard current(access: access) else { return }
                guard choice.matches(owner.activeHomeFM), owner.isFMActive else { throw MusicServiceError.staleResult }
                selection = owner.activeHomeFM
                selectionCompleted = true
            } catch {
                guard current(access: access) else { return }
                let failure = MusicServiceError.sanitized(error)
                guard failure != .cancelled else { return }
                lastFailure = failure.localizedDescription
                self.error = failure.localizedDescription
            }
        }
    }

    private func readSelection() {
        guard hasAccess else { return }
        guard work == nil else { reloadRequested = true; return }
        guard let queueService = owner.queueService else { selection = owner.activeHomeFM; return }
        let access = owner.accountSnapshots
        work = Task { [weak self] in
            guard let self else { return }
            defer { finish() }
            do {
                let value = try await queueService.rememberedFM()
                guard hasAccess, !Task.isCancelled, accountSnapshot == access else { return }
                selection = value
            } catch {
                guard hasAccess, !Task.isCancelled, accountSnapshot == access else { return }
                let failure = MusicServiceError.sanitized(error)
                if failure != .cancelled { self.error = failure.localizedDescription }
            }
        }
    }

    private func finish() {
        pendingChoice = nil; work = nil
        if reloadRequested { reloadRequested = false; readSelection() }
    }

    func dismissError(_ value: String) { if error == value { error = nil } }
    func acknowledgeSelection() { selectionCompleted = false }
    func close() { guard !closed else { return }; closed = true; invalidate() }

    private func current(access: [MusicAccountPlatform: MusicAccountSnapshot]) -> Bool {
        hasAccess && !Task.isCancelled && owner.accountSnapshots == access && (!requireActiveFM || owner.isFMActive)
    }

    private func invalidate() {
        pendingChoice = nil; work?.cancel(); reloadRequested = false
        error = nil; lastFailure = nil; selectionCompleted = false; selection = nil
    }

    deinit { work?.cancel() }
}
#endif
