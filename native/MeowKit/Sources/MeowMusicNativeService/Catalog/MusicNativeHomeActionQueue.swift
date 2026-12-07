import Foundation
import MeowMusicPlatform

extension MusicQueueService {
    public func openHomeActionQueue(_ action: MusicHomeAction, title: String) async throws -> MusicRemoteQueueSource {
        try check(); try requirePlatform("wy")
        let digest = try musicSHA256Hex(encoding: action)
        let kind: String
        switch action {
        case .fm: kind = "fm"
        case .ruleFM: kind = "rule-fm"
        case .similar, .similarArtist: kind = "similar"
        case .heartbeat, .heartbeatSong: kind = "heartbeat"
        case .daily(let branch): kind = "daily-" + branch.rawValue
        case .songCollection: kind = "song-collection"
        }
        let context = MusicRemoteQueueContext(kind: action.isPersonalFM ? .fm : .recommendation,
            id: kind + ":" + digest, title: title, platform: "wy")
        if action.isPersonalFM { return try await openFMQueue(action, context: context) }
        if case .songCollection(let ids) = action {
            let registration = UUID()
            let authorization = MusicQueueAuthorization(), port = publicPlatforms
            let reader = MusicNativePublicBrowseQueueRead(total: ids.count) { [weak self] intent in
                guard let self else { throw MusicServiceError.closed }
                try await self.check()
                let value = try await port.homeCollectionSongs(ids)
                try await self.check()
                return try await self.adoptQueueTracks(value, authorization: authorization, intent: intent)
            }
            publicQueueSources[registration] = (context.id, authorization, reader)
            let source = MusicRemoteQueueSource(context: context, authorization: authorization,
                loadReferences: { try await reader.page($0, intent: $1) },
                validate: { [weak self] in
                    guard let self else { throw MusicServiceError.closed }
                    try await self.check()
                }, close: { [weak self] in
                    await reader.close(); await self?.endPublicQueueSource(registration)
                }, homeAction: action)
            _ = await bindQueueSource(source)
            do {
                try check(); try authorization.check()
                return source
            } catch { await source.close(); throw error }
        }
        if case .similar = action { return try await openPublicSimilarQueue(action, context: context) }
        if case .similarArtist = action { return try await openPublicSimilarQueue(action, context: context) }
        guard let accounts else { throw MusicServiceError.authRequired }

        do {
            let lease = try await requests.perform(label: "homeAction") {
                let value = try await accounts.beginAccountQueue(platform: .netease)
                try Task.checkCancellation(); return value
            }
            try check(); try lease.authorization.check()
            let editor: MusicDailyStyleEditing?
            if action == .daily(branch: .style) {
                let scope = try await requests.perform(label: "homeAction") { try await accounts.dailyStyleScope(lease) }
                try check(); try lease.authorization.check()
                editor = .init(scope: scope, categories: { try await accounts.dailyStyleCategories(lease) },
                               save: { try await accounts.saveDailyStyle(lease, selection: $0) })
            } else { editor = nil }
            let source = MusicRemoteQueueSource(context: context, authorization: lease.authorization,
                loadPage: { cursor in
                    let page = try await accounts.homeActionPage(lease, action: action, cursor: cursor)
                    try lease.authorization.check()
                    return page
                }, validate: {
                    try lease.authorization.check(); try await accounts.checkAccountQueue(lease)
                }, close: { await accounts.endAccountQueue(lease) }, dailyStyle: editor, homeAction: action)
            _ = await bindQueueSource(source)
            try check(); try lease.authorization.check()
            return source
        } catch {
            throw error
        }
    }
    private func openPublicSimilarQueue(_ action: MusicHomeAction, context: MusicRemoteQueueContext) async throws -> MusicRemoteQueueSource {
        let binding = try await currentHomeBinding(), registration = UUID()
        try await checkHomeBinding(binding)
        let authorization = MusicQueueAuthorization(parent: binding.authorization), port = publicPlatforms
        let reader = MusicNativePublicBrowseQueueRead { [weak self] intent in
            guard let self else { throw MusicServiceError.closed }
            try await self.checkHomeBinding(binding)
            let value = try await port.similar(action)
            try await self.checkHomeBinding(binding)
            return try await self.adoptQueueTracks(value.items, authorization: authorization, intent: intent)
        }
        publicQueueSources[registration] = (context.id, authorization, reader)
        let source = MusicRemoteQueueSource(context: context, authorization: authorization,
            loadReferences: { try await reader.page($0, intent: $1) },
            validate: { [weak self] in
                guard let self else { throw MusicServiceError.closed }
                try await self.checkHomeBinding(binding)
            }, close: { [weak self] in
                await reader.close(); authorization.revoke()
                await self?.endPublicQueueSource(registration)
            }, homeAction: action)
        _ = await bindQueueSource(source)
        do {
            try check(); try authorization.check()
            return source
        } catch { await source.close(); throw error }
    }
}
