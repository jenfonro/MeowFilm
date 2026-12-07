import Foundation
import MeowMusicPlatform

protocol MusicSourceDiscoveryDomain: MusicDomainService {
    var sourceDiscovery: MusicNativePersistentSourceDiscoveryCache { get }
    var sourceDiscoveryPersistTask: Task<Void, Never>? { get set }
    var sourceDiscoveryPersistPending: Bool { get set }
    var sourceDiscoveryObservationOrder: UInt64 { get set }
    var sourceDiscoveryLatest: [String: [String: MusicSearchObservation]] { get set }
}
extension MusicSourceResolutionService: MusicSourceDiscoveryDomain {}
extension MusicCollectionService: MusicSourceDiscoveryDomain {}
extension MusicHomeCatalogService: MusicSourceDiscoveryDomain {}

extension MusicSourceDiscoveryDomain {
    func publishDiscoveryCommit(_ state: MusicDomainState, sections: Set<MusicDomainSection>, songs changed: Set<String>) {
        songs.publishChanges(changed)
        if sections.contains(.library) || !changed.isEmpty { scheduleSourceDiscoveryPersist() }
    }
}

extension MusicHomeCatalogService {
    func didCommit(_ state: MusicDomainState, sections: Set<MusicDomainSection>, songs: Set<String>) {
        publishDiscoveryCommit(state, sections: sections, songs: songs)
    }
}

extension MusicCollectionService {
    func didCommit(_ state: MusicDomainState, sections: Set<MusicDomainSection>, songs: Set<String>) {
        publishDiscoveryCommit(state, sections: sections, songs: songs)
    }
}

extension MusicSourceResolutionService {
    func didCommit(_ state: MusicDomainState, sections: Set<MusicDomainSection>, songs: Set<String>) {
        publishDiscoveryCommit(state, sections: sections, songs: songs)
    }
}
