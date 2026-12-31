#if os(iOS)
import MeowMusicPlatform
import MeowMusicNativeService
import UIKit
import MeowUI

@MainActor
extension MusicCollectionViewController {
    func updateSearch(_ query: String) {
        if let localPage { localPage.searchQuery = query }
        else { remoteFilter = query }
        render()
    }
    func prepareDailyBranchSwitch() {
        view.endEditing(true)
        detailHeader.setSearchVisible(false)
        remoteFilter = ""
        table.setContentOffset(.zero, animated: false)
        automaticPaginationHeld = false
        clearErrorSource("read")
    }
    func selectDailyBranch() {
        guard let page = remotePage else { return }
        let branch: MusicHomeAction.DailyBranch = dailyBranches.selectedSegmentIndex == 1 ? .style : .default
        guard page.request.dailyBranch != branch else { return }
        prepareDailyBranchSwitch()
        runPageTask { await page.selectDailyBranch(branch) }
    }
    func openDailyStyle() {
        guard canPresentPageAlert, let page = remotePage, canActRemotely(page), page.dailyStyle != nil else { return }
        presentPageSheet(MusicDailyStyleViewController(page: page, catalog: model.services.catalog,
            accounts: model.accounts, themeProvider: themeProvider), prefersGrabberVisible: false)
    }
    func playAll() {
        if let page = localPage { page.playFiltered(toggleCurrent: true) }
        else if let page = remotePage, isCurrentRemoteCollection(page) {
            performRemote(page: page, operation: "播放歌曲") { [model] in try await model.playback.togglePlayback() }
        } else if let row = orderedRows.first?.row { play(row) }
    }
    func play(_ row: Row) {
        if let page = localPage { page.playFiltered(at: row.filteredIndex) }
        else if let page = remotePage { playRemote(row.track, page: page) }
    }
    func trackMenu(_ row: Row, sourceView: UIView? = nil) -> PageMenu {
        let song = row.track
        var items: [PageMenuItem] = [
            PageMenuItem(title: "下一首播放", icon: PageIcon.system(.textLineFirstArrowtriangleForward, pointSize: 16)) { [weak self, weak sourceView] in
                guard let self else { return }
                if self.performTrack(row, { [weak self] in try await self?.model.queue.insertNext([song]) }),
                   let sourceView {
                    self.router?.animateAddToQueue(from: sourceView)
                }
            },
            PageMenuItem(title: "音源", icon: PageIcon.system(.sliderHorizontal3, pointSize: 16)) { [weak self] in self?.showSources(song) },
            PageMenuItem(title: "添加到播放队列", icon: PageIcon.image(.append, size: PageIconMetrics.Size.menu)) { [weak self, weak sourceView] in
                guard let self else { return }
                if self.performTrack(row, { [weak self] in try await self?.model.queue.append([song]) }),
                   let sourceView {
                    self.router?.animateAddToQueue(from: sourceView)
                }
            },
            PageMenuItem(title: model.library.isFavorite(song) ? "取消收藏" : "收藏") { [weak self] in
                self?.performTrack(row) { [weak self] in try await self?.model.library.toggleFavorite(song) }
            }
        ]
        if let wyID = song.neteaseSongID {
            items.append(PageMenuItem(title: "相似歌曲") { [weak self] in
                self?.performTrack(row) { [weak self] in try await self?.model.queue.startSimilarMode(.songRoaming(sourceIDs: [wyID], sourceName: song.title)) }
            })
        }
        if let album = song.neteaseAlbumCollection {
            items.append(PageMenuItem(title: "专辑") { [weak self] in self?.router?.showPublicCollection(album) })
        }
        let targets = model.library.collections.filter {
            ["playlist", "favorites"].contains($0.kind) && $0.id != localPage?.collectionID
        }
        if !targets.isEmpty {
            items.append(PageMenuItem(
                title: "添加到歌单",
                icon: PageIcon.image(.folder, size: PageIconMetrics.Size.menu),
                submenu: PageMenu(title: "添加到歌单", items: targets.map { target in
                    PageMenuItem(title: target.title, id: target.id) { [weak self] in
                        self?.performTrack(row) { [weak self] in try await self?.model.library.add(song, to: target) }
                    }
                })
            ))
        }
        if let page = localPage, page.canEdit, let index = row.originalIndex {
            items.append(PageMenuItem(title: "从歌单移除", icon: PageIcon.image(.remove, size: PageIconMetrics.Size.menu), isDestructive: true) { [weak self] in
                self?.confirmLocalRemoval(track: song, index: index, page: page)
            })
        }
        return PageMenu(items: items)
    }
    @discardableResult
    func performTrack(_ row: Row, _ action: @escaping @MainActor () async throws -> Void) -> Bool {
        guard orderedRows.contains(where: { $0.row == row }) else { return false }
        if let page = remotePage {
            performRemote(page: page, operation: "歌曲操作", action)
            return true
        } else if localPage?.canAct == true {
            runPageTask { try await action() }
            return true
        }
        return false
    }
    func confirmLocalRemoval(track: MusicSong, index: Int, page: MusicCollectionViewModel) {
        let collection = page.collection
        presentPageConfirmation(title: "从歌单移除这首歌？", message: track.title, confirmTitle: "移除",
            destructive: true, onConfirm: { [weak page] in
                guard let page, page.collection == collection, page.tracks.indices.contains(index),
                      page.tracks[index].ref == track.ref else { return }
                page.deleteMembers(at: IndexSet(integer: index))
            })
    }
    func canActRemotely(_ page: MusicPublicBrowseViewModel) -> Bool {
        page === remotePage && page.loaded && page.contentIsCurrent && !page.isLoading
    }
    private func remotePlaybackIdentity(for page: MusicPublicBrowseViewModel) -> (sourceType: String, reference: MusicNetworkPlaylistReference?, dailyBranch: String?) {
        switch page.request {
        case .detail(let collection):
            return (collection.kind == .album ? "album" : "playlist",
                    MusicNetworkPlaylistReference(platform: collection.platform, remoteID: collection.nativeID, creator: collection.creator),
                    nil)
        case .homeAction(.daily(let branch), _):
            return ("daily",
                    MusicNetworkPlaylistReference(platform: .netease, remoteID: branch == .style ? "daily:style" : "daily"),
                    branch.rawValue)
        case .homeAction(.songCollection(let ids), _):
            return ("song-collection",
                    MusicNetworkPlaylistReference(platform: .netease, remoteID: MusicPlaybackMatch.songCollectionSourceID(ids: ids)),
                    nil)
        case .discovery(.daily(let platform)):
            return ("daily",
                    MusicNetworkPlaylistReference(platform: MusicPlatformID(accountPlatform: platform), remoteID: "daily"),
                    nil)
        case .accountRecommendation(let platform, let kind, _) where kind == "daily":
            return ("daily",
                    MusicNetworkPlaylistReference(platform: MusicPlatformID(accountPlatform: platform), remoteID: "daily"),
                    nil)
        default:
            if let collection = page.networkSaveCollection {
                return (collection.kind == .album ? "album" : "playlist",
                        MusicNetworkPlaylistReference(platform: collection.platform, remoteID: collection.nativeID, creator: collection.creator),
                        nil)
            }
            return ("playlist", nil, nil)
        }
    }
    func isCurrentRemoteCollection(_ page: MusicPublicBrowseViewModel) -> Bool {
        guard remoteFilter.isEmpty else { return false }
        let context = model.queue.current?.context
        switch page.request {
        case .detail(let collection):
            return MusicPlaybackMatch.matchesCollection(collection, queue: model.queue)
        case .homeAction(.daily(let branch), _):
            return context?.sourceType == "daily" && context?.platform == "wy" &&
                context?.sourceId == (branch == .style ? "daily:style" : "daily")
        case .homeAction(.songCollection(let ids), _):
            return context?.sourceType == "song-collection" &&
                context?.sourceId == MusicPlaybackMatch.songCollectionSourceID(ids: ids)
        case .discovery(.daily(let platform)):
            return context?.sourceType == "daily" &&
                context?.platform == MusicPlatformID(accountPlatform: platform).rawValue &&
                (context?.sourceId == "daily" || context?.dailyBranch != "style")
        case .accountRecommendation(let platform, let kind, _) where kind == "daily":
            return context?.sourceType == "daily" &&
                context?.platform == MusicPlatformID(accountPlatform: platform).rawValue &&
                (context?.sourceId == "daily" || context?.dailyBranch != "style")
        default:
            if let reference = page.networkSaveCollection {
                return MusicPlaybackMatch.matchesCollection(reference, queue: model.queue)
            }
            return model.queue.queueState.source?.sourceTitle == collectionTitle
        }
    }
    func playRemote(_ song: MusicSong, page: MusicPublicBrowseViewModel) {
        let songs = orderedRows.map(\.row.track)
        guard let index = songs.firstIndex(where: { $0.ref == song.ref }) else { return }
        let identity = remotePlaybackIdentity(for: page)
        performRemote(page: page, operation: "播放歌曲") { [model] in
            try await model.queue.playRemoteSongs(songs, title: self.collectionTitle ?? "歌单", reference: identity.reference, index: index, sourceType: identity.sourceType, dailyBranch: identity.dailyBranch)
        }
    }
    func showSources(_ song: MusicSong) {
        guard canPresentPageAlert else { return }
        let sources = MusicSourcesViewController(resolver: model.services.resolver, exclusions: model.services.exclusions,
            sourceSession: model.sourceSession, queue: model.queue, accounts: model.accounts, tracks: [song],
            appearance: appearance, themeProvider: themeProvider)
        presentPageModal(sources)
    }
    func saveRemoteCollection() {
        guard let page = remotePage, let collection = page.networkSaveCollection else { return }
        let request = page.request
        presentPageConfirmation(title: "收藏歌单", confirmTitle: "收藏", onConfirm: { [weak self, weak page] in
            guard let self, let page, page.request == request else { return }
            performRemote(page: page, operation: "收藏歌单", kind: .library) { [model] in
                try await model.library.saveNetworkPlaylist(collection)
            }
        })
    }
    func performRemote(page: MusicPublicBrowseViewModel, operation: String,
                       kind: MusicRequestTrace.Operation = .playback,
                       _ action: @escaping @MainActor () async throws -> Void) {
        guard page === remotePage else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await action()
            } catch {
                guard !(error is CancellationError), (error as? URLError)?.code != .cancelled else { return }
                self.enqueueError(error.localizedDescription)
            }
        }
    }

    func loadAutomaticRemoteNextPage() {
        guard let page = remotePage, isPageVisible, !automaticPaginationHeld,
              remoteFilter.isEmpty, page.error == nil, page.loaded,
              !page.isLoading, !page.isActing, !page.requiresExplicitNext,
              !page.usesPageNavigation, page.nextCursor != nil else { return }
        runPageTask { [weak self, weak page] in
            guard let self, let page, page === self.remotePage else { return }
            await page.appendNext()
        }
    }

    func loadPreviousRemotePage() { loadRemotePage(previous: true) }
    func loadNextRemotePage() { loadRemotePage(previous: false) }
    private func loadRemotePage(previous: Bool) {
        guard remoteFilter.isEmpty, let page = remotePage, !previous || page.canPrevious else { return }
        runPageTask { [weak self] in
            if previous { await page.previous() }
            else { await page.appendNext() }
            if previous || page.usesPageNavigation { self?.scrollToTop() }
        }
    }

    func scrollToTop() {
        guard !orderedRows.isEmpty else { return }
        table.setContentOffset(
            CGPoint(x: 0, y: -table.adjustedContentInset.top),
            animated: false
        )
    }

    func showRemoteReadErrorIfNeeded() {
        guard let page = remotePage, let error = page.error else {
            clearErrorSource("read")
            return
        }
        let message = error.message(
            operation: page.errorContext,
            diagnosticID: page.errorDiagnosticID
        )
        syncErrorSource("read", message: message)
    }

    func showRemoteActionError() {
        guard let page = remotePage, let error = page.actionError, let id = page.actionErrorID else { return }
        let message = error.message(
            operation: page.actionOperation,
            diagnosticID: page.actionDiagnosticID
        )
        enqueueError(message, acknowledged: { [weak page] in page?.dismissActionError(id: id) })
    }

    func openEditor() {
        guard navigationController?.topViewController === self else { return }
        view.endEditing(true)
        let editor: MusicCollectionEditorViewController
        switch content {
        case .local(let page):
            guard let draft = page.beginEditing() else { return }
            editor = MusicCollectionEditorViewController(
                page: page,
                draft: draft,
                owner: model,
                origin: self,
                appearance: appearance,
                themeProvider: themeProvider
            )
        case .remote(let requested, let page):
            guard canActRemotely(page), !page.tracks.isEmpty else { return }
            editor = MusicCollectionEditorViewController(
                page: page,
                title: page.collection?.title ?? requested?.title ?? recommendationTitle,
                owner: model,
                origin: self,
                appearance: appearance,
                themeProvider: themeProvider
            )
        }
        activeEditor = editor
        navigationController?.pushViewController(editor, animated: true)
    }

    func rename() {
        guard let page = localPage, page.canRename, let collection = page.collection else { return }
        let dialog = ManagementDialog(title: "重命名歌单", action: "保存", themeProvider: themeProvider)
        let field = ManagementDialog.input(placeholder: "歌单名称")
        field.text = collection.title
        field.accessibilityIdentifier = "music.collection.rename"
        dialog.addInput(field, title: "歌单名称")
        dialog.accepted = { [weak page] in
            guard let page, page.collection == collection else { return }
            page.rename(field.text ?? "")
        }
        presentPageModal(dialog)
    }

    func removeCollection() {
        guard let page = localPage, page.canRename, let collection = page.collection else { return }
        view.endEditing(true)
        presentPageConfirmation(
            title: "删除歌单？",
            message: page.collection?.title,
            confirmTitle: "删除",
            destructive: true,
            onConfirm: { [weak page] in
                guard let page, page.collection == collection else { return }
                page.removeCollection()
            }
        )
    }

    func refresh() {
        automaticPaginationHeld = false
        model.artworkImages.retryFailedVisible()
        switch content {
        case .local(let page):
            let task = page.reload()
            runPageTask { [weak self] in
                defer { self?.table.refreshControl?.endRefreshing() }
                await task?.value
            }
        case .remote(_, let page):
            runPageTask { [weak self, weak page] in
                defer { self?.table.refreshControl?.endRefreshing() }
                guard let self, let page, page === self.remotePage else { return }
                await page.refresh()
            }
        }
    }

    func toggleSearch() {
        detailHeader.setSearchVisible(!detailHeader.isSearchVisible, focus: true)
    }

}
#endif
