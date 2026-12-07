#if os(iOS) || os(macOS)
import MeowMusicPlatform
import MeowMusicNativeService
import MeowContracts
#if os(iOS)
import MeowUI
#endif
import Foundation
import Combine

struct MusicQualitySettingsSnapshot: Equatable {
    let revision: Int
    let requestQuality: String
    let qualityOrder, qualityEnabled, spatialOrder, spatialEnabled: [String]

    init(_ state: MusicPlaybackState) {
        revision = state.settingsRevision
        requestQuality = state.requestQuality
        qualityOrder = MusicQualityTogglePolicy.ordered(state.qualityOrder, spatial: false)
        qualityEnabled = state.qualityEnabled
        spatialOrder = MusicQualityTogglePolicy.ordered(state.spatialOrder, spatial: true)
        spatialEnabled = state.spatialEnabled
    }
}

@MainActor
final class MusicQualitySettingsState: ObservableObject {
    @Published private(set) var value: MusicQualitySettingsSnapshot
    @Published private(set) var busy = false
    @Published private var movingOrder: (spatial: Bool, values: [String])?
    private let model: MusicViewModel
    #if os(iOS)
    weak var noticeHost: (any PageNoticeHost)?
    #endif
    private var active = false
    var visible = false
    private var work: Task<Void, Never>?

    var isActive: Bool { active && !model.isClosed }

    init(model: MusicViewModel) {
        self.model = model
        value = MusicQualitySettingsSnapshot(model.state)
    }

    func start() { active = true; reconcileSettings() }

    func reconcileSettings() {
        let next = MusicQualitySettingsSnapshot(model.state)
        if value != next { value = next }
    }

    func enabled(_ id: String, spatial: Bool) -> Bool {
        (spatial ? value.spatialEnabled : value.qualityEnabled).contains(id)
    }

    func order(spatial: Bool) -> [String] {
        if let movingOrder, movingOrder.spatial == spatial { return movingOrder.values }
        return spatial ? value.spatialOrder : value.qualityOrder
    }

    func setEnabled(_ id: String, _ enabled: Bool, spatial: Bool) {
        guard enabled != self.enabled(id, spatial: spatial) else { return }
        var values = spatial ? value.spatialEnabled : value.qualityEnabled
        if enabled { values.append(id) } else { values.removeAll { $0 == id } }
        save(spatial ? .init(ifRevision: value.revision, spatialEnabled: values)
                     : .init(ifRevision: value.revision, qualityEnabled: values))
    }

    func setRequestQuality(_ quality: String) {
        guard quality != value.requestQuality else { return }
        save(.init(ifRevision: value.revision, requestQuality: quality))
    }

    func reorder(_ values: [String], spatial: Bool) {
        let order = spatial ? value.spatialOrder : value.qualityOrder
        guard values != order, values.count == order.count, Set(values) == Set(order) else { return }
        save(spatial ? .init(ifRevision: value.revision, spatialOrder: values)
                     : .init(ifRevision: value.revision, qualityOrder: values),
             movingOrder: (spatial, values))
    }

    func close() {
        active = false
    }

    private func save(_ change: MusicSettingsChange, movingOrder: (spatial: Bool, values: [String])? = nil) {
        guard isActive, work == nil else { return }
        if let movingOrder { self.movingOrder = movingOrder }
        busy = true
        work = Task { [self] in
            defer {
                work = nil
                self.movingOrder = nil; busy = false
                if isActive { reconcileSettings() }
            }
            guard !Task.isCancelled, isActive else { return }
            guard let service = model.queueService else { return }
            do {
                let receipt = try await service.updateSettings(change)
                value = MusicQualitySettingsSnapshot(receipt)
                #if os(iOS)
                noticeHost?.clearNotice(key: "music.settings.quality")
                #endif
                await model.load()
            } catch {
                let message = MusicServiceError.sanitized(error).localizedDescription
                if !visible {
                    #if os(iOS)
                    noticeHost?.enqueueNotice(PageNoticeItem(key: "music.settings.quality", text: message, persistent: true))
                    #endif
                } else { model.error = message }
            }
        }
    }


}
#endif
