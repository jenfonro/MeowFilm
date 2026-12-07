#if os(iOS) || os(macOS)
import MeowMusicPlatform
import MeowMusicNativeService
import MeowContracts
#if os(iOS)
import MeowUI
#endif
import Foundation
import Combine

@MainActor
public final class MusicHomeSourceSettingsModel: ObservableObject {
    @Published public private(set) var selection: MusicHomeSourceSelection?
    @Published public private(set) var isSaving = false
    #if os(iOS)
    public weak var noticeHost: (any PageNoticeHost)?
    #endif
    public var onError: ((String) -> Void)?
    private let model: MusicViewModel
    private var active = false
    private var work: Task<Void, Never>?

    public init(model: MusicViewModel) { self.model = model }

    public func activate() {
        guard !active else { return }
        active = true
        if work == nil { loadSelection() }
    }

    public func deactivate() { active = false }

    public func select(_ platform: MusicPublicBrowsePlatform) {
        guard active, !model.isClosed,
              let service = model.homeCatalogService, let current = selection, current.selected != platform,
              current.available.contains(platform), !isSaving else { return }
        isSaving = true
        work = Task { [self] in
            do {
                let value = try await service.selectHomeSource(platform, ifRevision: current.revision)
                #if os(iOS)
                noticeHost?.clearNotice(key: "music.settings.homeSource")
                #endif
                if !active { work = nil; isSaving = false; return }
                guard isCurrent else { return }
                work = nil; selection = value; isSaving = false
            } catch {
                if !active {
                    #if os(iOS)
                    noticeHost?.enqueueNotice(PageNoticeItem(key: "music.settings.homeSource", text: MusicServiceError.sanitized(error).localizedDescription, persistent: true))
                    #endif
                    work = nil; isSaving = false; return
                }
                let value = try? await service.homeSourceSelection()
                guard isCurrent else { return }
                work = nil; selection = value; isSaving = false
                report(error, operation: "保存数据源")
            }
        }
    }

    private func loadSelection() {
        invalidate()
        guard active, !model.isClosed, let service = model.homeCatalogService else { return }
        work = Task { [self] in
            do {
                let value = try await service.homeSourceSelection()
                guard isCurrent else { return }
                work = nil; selection = value
            } catch {
                guard isCurrent else { return }
                work = nil; selection = nil; report(error, operation: "读取数据源")
            }
        }
    }

    private var isCurrent: Bool {
        !model.isClosed && !Task.isCancelled
    }

    private func invalidate() {
        guard work == nil else { return }; selection = nil; isSaving = false
    }

    private func report(_ error: Error, operation: String) {
        let failure = MusicServiceError.sanitized(error)
        if failure != .cancelled { onError?(failure.message(operation: operation)) }
    }


}
#endif
