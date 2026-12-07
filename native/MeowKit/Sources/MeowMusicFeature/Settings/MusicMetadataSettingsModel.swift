import MeowMusicPlatform
import MeowMusicNativeService
import MeowContracts
#if os(iOS)
import MeowUI
#endif
import Foundation
import Combine

@MainActor
final class MusicMetadataSettingsModel: ObservableObject {
    @Published private(set) var value: MusicMetadataPreferences?
    @Published private(set) var error: String?
    @Published private(set) var busy = false
    private let service: MusicSourceResolutionService
    private let onChanged: @MainActor (MusicMetadataPreferences) -> Void
    private var active = false
    var visible = false
    #if os(iOS)
    weak var noticeHost: (any PageNoticeHost)?
    #endif
    private var work: Task<Void, Never>?
    private var reloadRequested = false

    init(service: MusicSourceResolutionService,
         onChanged: @escaping @MainActor (MusicMetadataPreferences) -> Void = { _ in }) {
        self.service = service; self.onChanged = onChanged
    }

    func setActive(_ active: Bool) {
        guard self.active != active else { return }
        cancel()
        self.active = active
    }

    func cancel() {
        reloadRequested = false
        value = nil; error = nil; busy = false
    }

    func reload() {
        guard active else { return }
        value = nil; error = nil
        if work != nil { reloadRequested = true; busy = true }
        else { start(nil) }
    }

    func setEnabled(_ platform: MusicPublicBrowsePlatform, _ enabled: Bool) {
        guard active, !busy, work == nil, let value, value.platforms.contains(platform),
              value.enabledPlatforms.contains(platform) != enabled else { return }
        var platforms = value.enabledPlatforms
        if enabled { platforms.insert(platform) } else { platforms.remove(platform) }
        start(.init(ifRevision: value.revision, enabledPlatforms: platforms))
    }

    func reorder(_ platforms: [MusicPublicBrowsePlatform]) {
        guard active, !busy, work == nil, let value, platforms != value.platforms,
              platforms.count == value.platforms.count, Set(platforms) == Set(value.platforms) else { return }
        start(.init(ifRevision: value.revision, platforms: platforms))
    }

    private func start(_ change: MusicMetadataPreferencesChange?) {
        guard active, work == nil else { return }
        busy = true; error = nil
        let isWrite = change != nil
        work = Task { [self, service] in
            var fresh: MusicMetadataPreferences?
            var failure: MusicServiceError?
            do {
                try Task.checkCancellation()
                if let change {
                    fresh = try await service.updateMetadataPreferences(change)
                } else {
                    fresh = try await service.metadataPreferences()
                }
            } catch {
                let problem = MusicServiceError.sanitized(error)
                failure = problem
                if isWrite, [MusicServiceError.staleRevision, .storageConflict].contains(problem) {
                    fresh = try? await service.metadataPreferences()
                }
            }
            if isWrite, let fresh { self.onChanged(fresh) }
            self.finish(fresh, failure: failure, isWrite: isWrite)
        }
    }

    private func finish(_ fresh: MusicMetadataPreferences?, failure: MusicServiceError?, isWrite: Bool) {
        work = nil
        #if os(iOS)
        if isWrite {
            let key = "music.settings.metadata"
            if let failure, !visible { noticeHost?.enqueueNotice(PageNoticeItem(key: key, text: failure.localizedDescription, persistent: true)) }
            else if failure == nil { noticeHost?.clearNotice(key: key) }
        }
        #endif
        if active {
            busy = false
            let changed = fresh != nil && value != fresh
            if let fresh { value = fresh } else if !isWrite { value = nil }
            error = failure?.localizedDescription
            if !isWrite, let fresh, changed { onChanged(fresh) }
        }
        if reloadRequested, active { reloadRequested = false; start(nil) }
    }


}
