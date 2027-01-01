#if os(iOS)
import UIKit
import Combine
import MeowDebug
import MeowRuntime
import MeowUI
import MeowMusicFeature
import MeowMusicNativeService
import MeowMusicPlatform
import MeowContracts
import MeowFilmFeature
import MeowNovelFeature

@MainActor
final class MeowfilmCoordinator: NSObject, MusicUIRouting {
    var primaryPlaybackPresentation: MusicMiniPlayerPresentation? { assembly.music?.presentation.primaryPlaybackPresentation }
    let window: UIWindow
    let assembly: MeowfilmAssembly
    let resetUserData: @MainActor () async throws -> Void
    let navigation: PageNavigationController
    let root: MeowfilmRootContainerViewController
    private var observations: Set<AnyCancellable> = []
    private(set) var main: MeowfilmPrimaryShellViewController?
    private(set) var surface: MusicPlayerSurface?
    private(set) var playerContent: MusicPlayerPresentationController?
    private var pendingPresentation: (destination: MusicPlaybackDestination, occurrence: String?)?
    private weak var channels: MusicChannelsViewController?
    private weak var filmHomePage: FilmHomeViewController?
    private weak var novelHomePage: NovelHomeViewController?
    private var pendingChannel: MusicPublicBrowseChannel?
    private(set) weak var player: MusicPlayerViewController?
    private weak var queueSheet: UIViewController?
    private var runtimeStartupErrorPresented = false
    private var filmNavigation: Task<Void, Never>?
    private var pendingFilmPlayerPresentation: Task<Void, Never>?
    private(set) weak var filmPlayer: FilmPlayerViewController?
    private let queueFlyAnimator = MusicQueueFlyAnimator()
    private var shuttingDown = false

    init(window: UIWindow, assembly: MeowfilmAssembly,
         resetUserData: @escaping @MainActor () async throws -> Void) {
        self.window = window
        self.assembly = assembly
        self.resetUserData = resetUserData
        navigation = PageNavigationController()
        root = MeowfilmRootContainerViewController(navigation: navigation, themeProvider: assembly.pageAppearance)
        super.init()
    }

    func prepareForShutdown() {
        shuttingDown = true
        pendingFilmPlayerPresentation?.cancel()
        pendingFilmPlayerPresentation = nil
        filmNavigation?.cancel()
        filmNavigation = nil
    }

    func detach() {
        prepareForShutdown()
        queueFlyAnimator.cancelAll()
        observations.removeAll()
        primaryPlaybackPresentation?.invalidate()
        root.removeNoticeBanner()
        PageViewController.invalidatePages(in: root)
    }

    func start() {
        navigation.setViewControllers([
            startupPage()
        ], animated: false)
        navigation.willShowPage = { [weak self] page, animated in
            guard let self else { return }
            self.applyChrome(for: page, animated: animated)
        }
        navigation.didShowPage = { [weak self] page in
            guard let self else { return }
            self.applyChrome(for: page, animated: false)
            let settingsVisible = self.isSettingsBranchVisible(including: page)
            if !settingsVisible, (page as? any FilmPlaybackPage)?.filmPlaybackModel == nil, self.filmPlayer == nil {
                self.activateFilmPage(page)
            }
            self.showPendingError()
            DebugRuntime.log(.uiNav, sub: "navigation", event: "did_show", data: .object([
                "page": .string(String(describing: type(of: page))),
                "stackDepth": .int(self.navigation.viewControllers.count),
                "settingsVisible": .bool(settingsVisible)
            ]))
        }
        root.onSelectPage = { [weak self] page in
            self?.primaryPlaybackPresentation?.invalidate()
            self?.surface?.collapse()
            self?.main?.select(page)
        }
        window.rootViewController = root
        root.installNoticeBanner(in: window)
        window.makeKeyAndVisible()
        assembly.coordinatorErrorHandler = { [weak self] message in self?.root.enqueueError(message) }
        assembly.$music.receive(on: RunLoop.main).sink { [weak self] model in
            if let model { self?.install(model) }
        }.store(in: &observations)
        assembly.$sync.receive(on: RunLoop.main).sink { [weak self] sync in
            if let sync { self?.bindSync(sync) }
        }.store(in: &observations)
        if let sync = assembly.sync { bindSync(sync) }
        assembly.$novel.receive(on: RunLoop.main).sink { [weak self] feature in
            guard let self, let feature else { return }
            feature.web.installSilentRunner(window: window, rules: feature.rules)
            feature.web.present = { [weak self, rules = feature.rules] request in
                guard let self, UIApplication.shared.applicationState == .active else { throw CancellationError() }
                let page = NovelWebViewController(request: request, rules: rules, themeProvider: assembly.pageAppearance)
                page.noticeHost = root
                return try await page.result(from: presenter())
            }
        }.store(in: &observations)
        assembly.$runtimeStartupError.compactMap { $0 }.receive(on: RunLoop.main).sink { [weak self] _ in
            self?.showPendingError()
        }.store(in: &observations)
        assembly.networkAccess.accessRestored.receive(on: RunLoop.main).sink { [weak self] in
            (self?.main?.activeContentViewController as? PageViewController)?.retryIfInitialNetworkFailed()
        }.store(in: &observations)
        if let model = assembly.music { install(model) }
        assembly.restoreFilmPlaybackUI = { [weak self] sessionID in
            guard let self, let model = assembly.filmPlaybackModel(forSessionID: sessionID),
                  UIApplication.shared.applicationState != .background else { return false }
            if let page = self.filmPlayer, page.filmPlaybackModel === model {
                return page.presentingViewController != nil && page.viewIfLoaded?.window != nil &&
                    !page.isBeingPresented && !page.isBeingDismissed
            }
            guard self.root.presentedViewController == nil else { return false }
            if let pending = self.filmNavigation {
                pending.cancel()
                await pending.value
            }
            do { try await assembly.activateFilm(model) }
            catch { return false }
            await model.open()?.value
            guard model.sessionID == sessionID, self.assembly.filmMediaPlayback === model else { return false }
            return await withCheckedContinuation { continuation in
                let accepted = self.presentFilmPlayer(model, restoring: true) { [weak self] in
                    continuation.resume(returning: self?.filmPlayer?.presentingViewController != nil)
                }
                if !accepted { continuation.resume(returning: false) }
            }
        }
    }

    private func chromePolicy(for page: UIViewController) -> PageChromePolicy {
        (page as? PageViewController)?.pageChromePolicy ?? .standard
    }

    private func isSettingsBranchVisible(including page: UIViewController? = nil) -> Bool {
        if let page, chromePolicy(for: page).isSettingsBranchRoot {
            return true
        }
        return navigation.viewControllers.contains {
            chromePolicy(for: $0).isSettingsBranchRoot
        }
    }

    private func applyChrome(for page: UIViewController, animated: Bool) {
        let policy = chromePolicy(for: page)
        let settingsBranch = isSettingsBranchVisible(including: page)
        let immersiveReading = policy.isImmersiveReading || navigation.viewControllers.contains {
            chromePolicy(for: $0).isImmersiveReading
        }
        let hidesDock = immersiveReading || policy.hidesDock
        let hidesMiniPlayer = settingsBranch || immersiveReading || policy.hidesMiniPlayer || policy.hidesDock
        let showsRootNavigation = page === main && !hidesDock
        root.setDockHidden(hidesDock)
        root.setMiniPlayerHidden(hidesMiniPlayer)
        root.setRootVisible(showsRootNavigation, animated: animated)
    }

    func becameActive() {
        Task { await assembly.appearance.reload() }
        if let pending = pendingPresentation, let model = assembly.music, !model.playback.isClosed {
            pendingPresentation = nil
            if pending.occurrence == model.queue.current?.id {
                showPlayer(pending.destination)
            }
        }
        showPendingError()
    }

    private func pushPage(_ page: UIViewController, animated: Bool) {
        if let modal = root.presentedViewController {
            modal.dismiss(animated: animated) { [weak self] in self?.navigation.pushViewController(page, animated: animated) }
        } else { navigation.pushViewController(page, animated: animated) }
    }

    func showSearch() {
        showSearch(animated: true, initialTargetID: nil)
    }

    func showSearch(animated: Bool, initialTargetID: String? = nil) {
        guard let model = assembly.music, let service = assembly.filmSearch else { return }
        let category = MeowfilmSearchComposition.category(service: service, images: assembly.filmImages,
            themeProvider: assembly.pageAppearance) { [weak self] in self?.showFilmSearchResult($0) }
        var categories = [category]
        if let novel = assembly.novel {
            categories.append(MeowfilmSearchComposition.novelCategory(feature: novel, themeProvider: assembly.pageAppearance) { [weak self] request in
                self?.showNovel(request.book, fallbackCover: request.fallbackCoverBook)
            })
        }
        pushPage(MusicSearchViewController(
            catalog: model.services.catalog, songs: model.services.songs, matcher: model.services.matcher,
            accounts: model.accounts, library: model.library, queue: model.queue, playback: model.playback,
            resolver: model.services.resolver, exclusions: model.services.exclusions, sourceSession: model.sourceSession,
            artworkImages: model.artworkImages, preferences: model.searchPreferences, history: model.searchHistory,
            cache: model.searchResultsCache, appearance: assembly.appearance, themeProvider: assembly.pageAppearance, router: self,
            primaryTarget: MeowfilmSearchComposition.music, additionalCategories: categories,
            initialTargetID: initialTargetID ?? MeowfilmSearchComposition.defaultTarget(on: main?.selectedPage ?? .recommend),
            searchActivity: model.searchActivity
        ), animated: animated)
    }

    func showSettings() {
        _ = showSettings(animated: true)
    }

    func makeDataManagementViewController() -> MeowfilmDataManagementViewController {
        MeowfilmDataManagementViewController(
            themeProvider: assembly.pageAppearance,
            transferProvider: { [weak self] in
                guard let self, self.assembly.resources != nil, !self.assembly.closed else { return nil }
                return self.assembly.settingsTransfer
            },
            tempDirectory: assembly.resources?.tempDirectory,
            resetUserData: resetUserData
        )
    }

    func makeMusicSettingsViewController(model: MusicFeature, tempRoot: URL) -> MusicSettingsViewController {
        MusicSettingsViewController(model: model, appearance: assembly.appearance, themeProvider: assembly.pageAppearance,
            tempRoot: tempRoot, noticeHost: root, router: self)
    }
    private func bindSync(_ sync: SyncCoordinator) {
        sync.isHandoffPageEligible = { [weak self] in
            guard let self,
                  UIApplication.shared.applicationState == .active,
                  self.root.presentedViewController == nil,
                  self.filmPlayer == nil,
                  self.player == nil,
                  let top = self.navigation.topViewController else {
                return false
            }
            return (top as? any MusicHandoffEligiblePage)?.isMusicHandoffEligible == true
        }
        sync.onPromptMusicHandoff = { [weak self, weak sync] slot, onFinished in
            guard let self, let sync else {
                onFinished(false)
                return
            }
            MeowfilmSyncDialogs.presentMusicHandoffPrompt(
                on: self.presenter(),
                slot: slot,
                onTakeover: { [weak self, weak sync] in
                    guard let self, let sync else { return }
                    Task { @MainActor [weak self, weak sync] in
                        guard let sync else { return }
                        do {
                            try await sync.takeoverWindowsQueue()
                        } catch {
                            self?.root.enqueueError(error.localizedDescription)
                        }
                    }
                },
                onFinished: onFinished
            )
        }
    }

    func makeFilmSettingsViewController(model: FilmSettingsModel) -> FilmSettingsViewController {
        FilmSettingsViewController(
            model: model,
            images: assembly.filmImages,
            themeProvider: assembly.pageAppearance,
            isServerStandardUser: assembly.sync?.isServerStandardUser ?? false
        )
    }
    func makeSyncSettingsViewController() -> MeowfilmSyncSettingsViewController? {
        guard let sync = assembly.sync else { return nil }
        let page = MeowfilmSyncSettingsViewController(
            sync: sync,
            tempRoot: assembly.resources?.tempRoot,
            themeProvider: assembly.pageAppearance
        )
        page.noticeHost = root
        page.openUsers = { [weak self, weak page] in
            guard let self else { return }
            guard let usersVC = self.makeSyncUsersViewController() else {
                page?.enqueueError("用户管理暂不可用")
                return
            }
            self.pushPage(usersVC, animated: true)
        }
        return page
    }
    func makeSyncUsersViewController() -> MeowfilmSyncUsersViewController? {
        guard let sync = assembly.sync else { return nil }
        let page = MeowfilmSyncUsersViewController(
            sync: sync,
            tempRoot: assembly.resources?.tempRoot,
            themeProvider: assembly.pageAppearance
        )
        page.noticeHost = root
        return page
    }
    func makeNovelSettingsViewController(feature: NovelFeature, tempRoot: URL) -> NovelSettingsViewController {
        NovelSettingsViewController(feature: feature, tempRoot: tempRoot, themeProvider: assembly.pageAppearance)
    }
    func makeAppearanceSettingsViewController() -> MusicAppearanceSettingsViewController {
        MusicAppearanceSettingsViewController(store: assembly.appearance, themeProvider: assembly.pageAppearance)
    }
    func makeCacheManagementViewController() -> MeowfilmCacheManagementViewController {
        MeowfilmCacheManagementViewController(assembly: assembly, themeProvider: assembly.pageAppearance)
    }
    func makeMusicCollectionViewController(model: MusicFeature, collectionID: String) -> MusicCollectionViewController {
        MusicCollectionViewController(model: model, collectionID: collectionID, appearance: assembly.appearance,
            themeProvider: assembly.pageAppearance, router: self)
    }
    func makeMusicCollectionViewController(model: MusicFeature, collection: MusicPublicBrowseCollection) -> MusicCollectionViewController {
        MusicCollectionViewController(model: model, collection: collection,
            appearance: assembly.appearance, themeProvider: assembly.pageAppearance, router: self)
    }
    func makeMusicCollectionViewController(model: MusicFeature, recommendation: MusicPublicBrowseRequest) -> MusicCollectionViewController {
        MusicCollectionViewController(model: model, recommendation: recommendation,
            appearance: assembly.appearance, themeProvider: assembly.pageAppearance, router: self)
    }
    func makeFilmCategoryViewController(model: FilmCategoryModel) -> FilmCategoryViewController {
        let page = FilmCategoryViewController(model: model, images: assembly.filmImages, themeProvider: assembly.pageAppearance)
        page.onSelectItem = { [weak self, weak page] item in
            do { self?.showFilm(try item.resolvedForPlayback(category: model.category), kind: nil) }
            catch { page?.enqueueError(error.localizedDescription) }
        }
        return page
    }
    func makeNovelCategoryViewController(model: NovelCategoryModel, feature: NovelFeature) -> NovelCategoryViewController {
        let page = NovelCategoryViewController(model: model, feature: feature, themeProvider: assembly.pageAppearance)
        page.onSelectItem = { [weak self] in self?.showNovel($0) }
        return page
    }
    func makeNovelReaderViewController(session: NovelReadingSession) -> NovelReaderViewController {
        NovelReaderViewController(session: session, themeProvider: assembly.pageAppearance)
    }
    func makeMusicQueueViewController(model: MusicFeature) -> MusicQueueViewController {
        let page = MusicQueueViewController(queue: model.queue, playback: model.playback, library: model.library,
            artworkImages: model.artworkImages, accounts: model.accounts, appearance: assembly.appearance, themeProvider: assembly.pageAppearance)
        page.noticeHost = root
        return page
    }
    func makeMusicFMSettingsViewController(model: MusicFeature) -> MusicFMSettingsViewController {
        MusicFMSettingsViewController(queue: model.queue, accounts: model.accounts, themeProvider: assembly.pageAppearance)
    }

    func makeSettingsViewController() -> MeowfilmSettingsViewController {
        let page = MeowfilmSettingsViewController(themeProvider: assembly.pageAppearance)
        page.noticeHost = root
        page.openMusic = { [weak self, weak page] in
            guard let self else { return }
            guard let model = assembly.music, let resources = assembly.resources else {
                page?.enqueueError("音乐设置暂不可用")
                return
            }
            pushPage(makeMusicSettingsViewController(model: model, tempRoot: resources.tempRoot), animated: true)
        }
        page.openFilm = { [weak self, weak page] in
            guard let self else { return }
            guard let settings = assembly.filmSettings else {
                page?.enqueueError("影视设置暂不可用")
                return
            }
            pushPage(makeFilmSettingsViewController(model: settings), animated: true)
        }
        page.openGeneral = { [weak self] in
            guard let self else { return }
            pushPage(makeGeneralSettingsViewController(), animated: true)
        }
        page.openNovel = { [weak self, weak page] in
            guard let self else { return }
            guard let novel = assembly.novel, let resources = assembly.resources else { page?.enqueueError("小说设置暂不可用"); return }
            pushPage(makeNovelSettingsViewController(feature: novel, tempRoot: resources.tempRoot), animated: true)
        }
        return page
    }

    func makeGeneralSettingsViewController() -> MeowfilmGeneralSettingsViewController {
        let page = MeowfilmGeneralSettingsViewController(themeProvider: assembly.pageAppearance)
        page.noticeHost = root
        page.openPreferences = { [weak self] in
            guard let self else { return }
            pushPage(makeAppearanceSettingsViewController(), animated: true)
        }
        page.openCache = { [weak self] in
            guard let self else { return }
            pushPage(makeCacheManagementViewController(), animated: true)
        }
        page.openDataManagement = { [weak self] in
            guard let self else { return }
            pushPage(makeDataManagementViewController(), animated: true)
        }
        page.openSync = { [weak self, weak page] in
            guard let self else { return }
            guard let syncVC = makeSyncSettingsViewController() else {
                page?.enqueueError("云同步暂不可用")
                return
            }
            pushPage(syncVC, animated: true)
        }
        return page
    }

    @discardableResult
    func showSettings(animated: Bool) -> MeowfilmSettingsViewController {
        let page = makeSettingsViewController()
        pushPage(page, animated: animated)
        return page
    }

    func showNovel(_ book: NovelBook, animated: Bool = true) {
        guard let novel = assembly.novel else { return }
        pushPage(makeNovelReaderViewController(session: novel.makeReader(book: book)), animated: animated)
    }

    private func showNovel(_ book: NovelBook, fallbackCover: NovelBook?, animated: Bool = true) {
        guard let novel = assembly.novel else { return }
        pushPage(makeNovelReaderViewController(session: novel.makeReader(book: book, fallbackCover: fallbackCover)), animated: animated)
    }

    func showFilmPersonalSection(_ sectionKind: PersonalLibrarySectionKind, animated: Bool = true) {
        guard let history = assembly.filmHistory else { return }
        let category = FilmPersonalCategoryViewController(
            kind: sectionKind,
            library: assembly.filmLibrary,
            history: history,
            images: assembly.filmImages,
            themeProvider: assembly.pageAppearance
        )
        category.onSelectItem = { [weak self] item in
            self?.showFilm(item, kind: nil)
        }
        pushPage(category, animated: animated)
    }

    func showNovelPersonalSection(_ sectionKind: NovelPersonalSectionKind, animated: Bool = true) {
        guard let novel = assembly.novel else { return }
        let category = NovelPersonalCategoryViewController(
            kind: sectionKind,
            feature: novel,
            themeProvider: assembly.pageAppearance
        )
        category.onSelectBook = { [weak self] book in self?.showNovel(book) }
        pushPage(category, animated: animated)
    }

    private func startupPage() -> MeowfilmLaunchViewController {
        let page = MeowfilmLaunchViewController(themeProvider: assembly.pageAppearance)
        page.openSettings = { [weak self] in self?.showSettings() }
        return page
    }

    func showPublicBrowse(_ request: MusicPublicBrowseRequest, title: String) {
        guard let model = assembly.music else { return }
        if request.dailyPlatform != nil {
            pushPage(makeMusicCollectionViewController(model: model, recommendation: request), animated: true)
            return
        }
        pushPage(MusicBrowseViewController(
            title: title, catalog: model.services.catalog, preferences: model.services.preferences,
                    recommendations: model.services.recommendations, queue: model.queue, playback: model.playback,
                    library: model.library, resolver: model.services.resolver, exclusions: model.services.exclusions,
                    sourceSession: model.sourceSession, songs: model.services.songs, accounts: model.accounts,
                    artworkImages: model.artworkImages, request: request,
            appearance: assembly.appearance, themeProvider: assembly.pageAppearance, router: self
        ), animated: true)
    }

    func showPublicCollection(_ collection: MusicPublicBrowseCollection) {
        guard let model = assembly.music else { return }
        pushPage(makeMusicCollectionViewController(model: model, collection: collection), animated: true)
    }

    func showLocalCollection(_ collection: MusicCollection) {
        guard let model = assembly.music else { return }
        pushPage(makeMusicCollectionViewController(model: model, collectionID: collection.id), animated: true)
    }

    func showPlayer(_ destination: MusicPlaybackDestination) {
        guard let model = assembly.music, !model.playback.isClosed else { return }
        guard UIApplication.shared.applicationState == .active else {
            pendingPresentation = (destination, model.queue.current?.id)
            return
        }
        if destination == .queue {
            let host = presenter()
            guard queueSheet == nil, !host.isBeingPresented, !host.isBeingDismissed,
                  host.viewIfLoaded?.window != nil else { return }
            let page = makeMusicQueueViewController(model: model)
            page.noticeHost = root
            host.present(page, animated: true)
            if page.presentingViewController != nil || host.presentedViewController === page {
                queueSheet = page
            }
            return
        }
        if let player {
            if destination == .sources { player.requestSources() }
            return
        }
        guard let playerContent else { return }
        let host = presenter()
        guard !host.isBeingPresented, !host.isBeingDismissed, host.viewIfLoaded?.window != nil else { return }
        let page = MusicPlayerViewController(presentation: playerContent, appearance: assembly.appearance, themeProvider: assembly.pageAppearance)
        page.noticeHost = root
        page.onPresent = { [weak self] destination in self?.showPlayer(destination) }
        page.onDismiss = { [weak self] in
            self?.player = nil
            self?.playerContent?.setFullPlayerPresented(false)
        }
        player = page
        playerContent.setFullPlayerPresented(true)
        primaryPlaybackPresentation?.invalidate()
        host.present(page, animated: true) { [weak self, weak page] in
            if destination == .sources { page?.requestSources() }
            self?.showPendingError()
        }
        if page.presentingViewController == nil && host.presentedViewController !== page {
            player = nil
            playerContent.setFullPlayerPresented(false)
        }
    }

    func selectChannel(_ channel: MusicPublicBrowseChannel) {
        pendingChannel = channel
        let select = { [weak self] in
            guard let self else { return }
            self.navigation.popToRootViewController(animated: true)
            self.main?.select(.channels)
            if let channels = self.channels {
                self.pendingChannel = nil
                channels.select(channel)
            }
        }
        if root.presentedViewController != nil { root.dismiss(animated: true, completion: select) }
        else { select() }
    }

    func animateAddToQueue(from sourceView: UIView) {
        guard let surface else { return }
        queueFlyAnimator.animate(from: sourceView, in: window, surface: surface)
    }

    func showFilm(_ item: FilmItem, kind: FilmPlaybackKind?, animated: Bool = true) {
        let resolved: FilmItem
        do { resolved = try item.resolvedForPlayback(kind: kind) }
        catch {
            (navigation.topViewController as? PageViewController)?.enqueueError(error.localizedDescription)
            return
        }
        let item = resolved
        let model: FilmPlaybackModel
        do { model = try assembly.makeFilmPlayback(item: item) }
        catch {
            (navigation.topViewController as? PageViewController)?.enqueueError(error.localizedDescription)
            return
        }
        let page = FilmDetailViewController(detail: FilmDetail(item: item), library: assembly.filmLibrary,
            images: assembly.filmImages, themeProvider: assembly.pageAppearance, model: model)
        presentFilmDetail(page, model: model, animated: animated)
    }

    func showFilmSearchResult(_ context: FilmSearchContext) {
        do {
            let model = try assembly.makeFilmPlayback(context: context)
            let page = FilmDetailViewController(searchContext: context, library: assembly.filmLibrary,
                images: assembly.filmImages, themeProvider: assembly.pageAppearance, model: model)
            presentFilmDetail(page, model: model)
        } catch {
            (navigation.topViewController as? PageViewController)?.enqueueError(error.localizedDescription)
        }
    }

    private func presentFilmDetail(_ page: FilmDetailViewController, model: FilmPlaybackModel, animated: Bool = true) {
        page.onSelectRelatedItem = { [weak self] in self?.showFilm($0, kind: $1) }
        page.onSelectItem = { [weak self] item in
            guard let kind = item.kind else { return }
            self?.showFilm(item, kind: nil)
        }
        page.onActivatePlayback = { [weak self, weak page] in
            guard let self, let page, self.filmPlayer == nil else { return }
            self.activateFilmPage(page)
        }
        page.onPresentPlayback = { [weak self, weak model] in
            guard let self, let model else { return }
            self.requestPresentFilmPlayer(model)
        }
        pushPage(page, animated: animated)
    }

    private func activateFilmPage(_ page: UIViewController) {
        guard !shuttingDown, !assembly.closed else { return }
        pendingFilmPlayerPresentation?.cancel()
        pendingFilmPlayerPresentation = nil
        let previous = filmNavigation
        previous?.cancel()
        let model = (page as? any FilmPlaybackPage)?.filmPlaybackModel
        let departingModel = model == nil ? assembly.filmMediaPlayback : nil
        filmNavigation = Task { [weak self, weak page] in
            await previous?.value
            guard let self, !Task.isCancelled, let page, self.navigation.topViewController === page else { return }
            do {
                if let model {
                    try await self.assembly.activateFilm(model)
                    guard !Task.isCancelled, self.navigation.topViewController === page else { return }
                    await model.open()?.value
                } else {
                    try await self.assembly.leaveFilm(expected: departingModel)
                    guard !Task.isCancelled, self.navigation.topViewController === page else { return }
                }
            } catch {
                guard !PageViewController.isCancellationError(error), !Task.isCancelled else { return }
                (page as? PageViewController)?.enqueueError(error.localizedDescription)
            }
        }
    }

    private func requestPresentFilmPlayer(_ model: FilmPlaybackModel) {
        if assembly.filmMediaPlayback === model { presentFilmPlayer(model); return }
        guard let pending = filmNavigation else { return }
        pendingFilmPlayerPresentation?.cancel()
        pendingFilmPlayerPresentation = Task { [weak self, weak model] in
            await pending.value
            guard let self, let model, !Task.isCancelled,
                  (self.navigation.topViewController as? any FilmPlaybackPage)?.filmPlaybackModel === model,
                  self.assembly.filmMediaPlayback === model else { return }
            self.presentFilmPlayer(model)
        }
    }

    @discardableResult
    func presentFilmPlayer(_ model: FilmPlaybackModel, restoring: Bool = false,
                                   completion: (() -> Void)? = nil) -> Bool {
        pendingFilmPlayerPresentation?.cancel()
        pendingFilmPlayerPresentation = nil
        let applicationState = UIApplication.shared.applicationState
        guard filmPlayer == nil,
              restoring ? assembly.filmMediaPlayback === model : assembly.filmMediaPlayback === model,
              root.presentedViewController == nil, !root.isBeingPresented, !root.isBeingDismissed,
              root.viewIfLoaded?.window != nil,
              applicationState == .active || restoring && applicationState != .background else { return false }
        let page = FilmPlayerViewController(model: model, themeProvider: assembly.pageAppearance)
        page.noticeHost = root
        filmPlayer = page
        page.onDismiss = { [weak self] in
            guard let self else { return }
            self.filmPlayer = nil
            guard !self.shuttingDown, !self.assembly.closed else { return }
            if let top = self.navigation.topViewController { self.activateFilmPage(top) }
        }
        page.present(from: root, animated: false, completion: completion)
        if page.presentingViewController == nil && root.presentedViewController !== page {
            filmPlayer = nil
            return false
        }
        return true
    }

    private func install(_ model: MusicFeature) {
        guard main == nil, !model.playback.isClosed else { return }
        let appearance = assembly.appearance
        let filmHome = assembly.filmHome
        let factories: [@MainActor () -> UIViewController] = [
            { [weak self] in
                guard let self else { return UIViewController() }
                return MusicBrowseViewController(title: "推荐", catalog: model.services.catalog, preferences: model.services.preferences,
                    recommendations: model.services.recommendations, queue: model.queue, playback: model.playback,
                    library: model.library, resolver: model.services.resolver, exclusions: model.services.exclusions,
                    sourceSession: model.sourceSession, songs: model.services.songs, accounts: model.accounts,
                    artworkImages: model.artworkImages,
                    request: .discovery(.home), appearance: appearance, themeProvider: self.assembly.pageAppearance, router: self, embedded: true)
            },
            { [weak self] in
                guard let self else { return UIViewController() }
                let page = MusicChannelsViewController(catalog: model.services.catalog, preferences: model.services.preferences,
                    recommendations: model.services.recommendations, queue: model.queue, playback: model.playback,
                    library: model.library, resolver: model.services.resolver, exclusions: model.services.exclusions,
                    sourceSession: model.sourceSession, songs: model.services.songs, accounts: model.accounts,
                    artworkImages: model.artworkImages, selection: model.channelSelection,
                    appearance: appearance, themeProvider: self.assembly.pageAppearance, router: self)
                self.channels = page
                if let pending = self.pendingChannel {
                    self.pendingChannel = nil
                    page.select(pending)
                }
                return page
            },
            { [weak self] in
                guard let self else { return UIViewController() }
                let page = FilmHomeViewController(model: filmHome,
                                                  images: self.assembly.filmImages,
                                                  themeProvider: self.assembly.pageAppearance)
                self.filmHomePage = page
                page.onSelectPlaybackItem = { [weak self, weak page] item, category in
                    do { self?.showFilm(try item.resolvedForPlayback(category: category), kind: nil) }
                    catch { page?.enqueueError(error.localizedDescription) }
                }
                page.onSelectCategory = { [weak self] model in
                    guard let self else { return }
                    let category = makeFilmCategoryViewController(model: model)
                    self.pushPage(category, animated: true)
                }
                return page
            },
            { [weak self] in
                guard let self, let novel = self.assembly.novel else { return UIViewController() }
                let page = NovelHomeViewController(feature: novel, themeProvider: self.assembly.pageAppearance)
                self.novelHomePage = page
                page.onSelect = { [weak self] in self?.showNovel($0) }
                page.onSelectCategory = { [weak self] model in
                    guard let self, let novel = self.assembly.novel else { return }
                    let category = makeNovelCategoryViewController(model: model, feature: novel)
                    self.pushPage(category, animated: true)
                }
                return page
            },
            { [weak self] in
                guard let self else { return UIViewController() }
                let tabFactories: [@MainActor () -> UIViewController] = [
                    { [weak self] in
                        guard let self, let model = self.assembly.music else { return UIViewController() }
                        return MusicLibraryViewController(model: model, appearance: self.assembly.appearance, themeProvider: self.assembly.pageAppearance, router: self)
                    },
                    { [weak self] in
                        guard let self, let filmHistory = self.assembly.filmHistory else { return UIViewController() }
                        let filmLib = FilmPersonalLibraryViewController(
                            library: self.assembly.filmLibrary,
                            history: filmHistory,
                            images: self.assembly.filmImages,
                            themeProvider: self.assembly.pageAppearance
                        )
                        filmLib.onSelectItem = { [weak self] item in
                            self?.showFilm(item, kind: nil)
                        }
                        filmLib.onSelectSection = { [weak self] sectionKind in
                            self?.showFilmPersonalSection(sectionKind)
                        }
                        return filmLib
                    },
                    { [weak self] in
                        guard let self, let novel = self.assembly.novel else { return UIViewController() }
                        let novelLib = NovelPersonalLibraryViewController(feature: novel, themeProvider: self.assembly.pageAppearance)
                        novelLib.onSelectBook = { [weak self] book in self?.showNovel(book) }
                        novelLib.onSelectSection = { [weak self] sectionKind in
                            self?.showNovelPersonalSection(sectionKind)
                        }
                        return novelLib
                    }
                ]
                return MeowfilmLibraryViewController(
                    pageFactories: tabFactories,
                    trailingButtonsProvider: { tab, child, host in
                        guard tab == .music, let musicLib = child as? any MusicLibraryHeaderProviding else { return [] }
                        return musicLib.makeHeaderTrailingButtons(host: host)
                    },
                    onOpenSettings: { [weak self] in self?.showSettings() },
                    themeProvider: self.assembly.pageAppearance
                )
            }
        ]
        let page = MeowfilmPrimaryShellViewController(
            pageFactories: factories,
            headerDescriptor: { [weak self] primaryPage in
                let placeholder: String
                switch primaryPage {
                case .novel: placeholder = "搜索小说"
                case .film: placeholder = "搜索影视"
                default: placeholder = "搜索歌曲、歌手、歌单"
                }
                return PageHeaderDescriptor(
                    searchPlaceholder: placeholder,
                    searchAccessibilityID: "search.open",
                    onSearchTap: { [weak self] in self?.showSearch() }
                )
            },
            themeProvider: assembly.pageAppearance,
            leadingAction: { [weak self] page in
                switch page {
                case .recommend:
                    return (icon: .channels, accessibilityID: "app.channels", accessibilityLabel: "频道", handler: { [weak self] _ in self?.main?.select(.channels) })
                case .film:
                    return (icon: .menu, accessibilityID: "film.home.source", accessibilityLabel: "切换视频源", handler: { [weak self] anchor in self?.filmHomePage?.presentSourceMenu(from: anchor) })
                case .novel:
                    return (icon: .menu, accessibilityID: "novel.home.source", accessibilityLabel: "切换书源", handler: { [weak self] anchor in self?.novelHomePage?.presentSourceMenu(from: anchor) })
                case .channels, .library: return nil
                }
            },
            openSearch: { [weak self] in self?.showSearch() }
        )
        page.onSelectionChanged = { [weak self] selected, duration in
            self?.root.select(selected, duration: duration)
        }
        main = page
        let content = model.presentation
        playerContent = content
        let surface = MusicPlayerSurface(presentation: content)
        surface.observeOutsideInteractions(in: window)
        surface.onPresent = { [weak self] destination in self?.showPlayer(destination) }
        self.surface = surface
        root.install(surface: surface)
        let retainedSettings = navigation.viewControllers.dropFirst()
        navigation.setViewControllers([page] + retainedSettings, animated: false)
        model.playback.$errorEvent.compactMap { $0 }.receive(on: RunLoop.main).sink { [weak self] event in
            let text = event.message.contains("无版权，并无其他音源可用") ? event.message : "音乐播放失败：\(event.message)"
            self?.root.enqueueNotice(PageNoticeItem(key: "music.playback.error.\(event.id)", text: text))
        }.store(in: &observations)
        showPendingError()
    }

    private func showPendingError() {
        guard UIApplication.shared.applicationState == .active, root.isPageActive else { return }
        if main != nil, let error = assembly.runtimeStartupError, !runtimeStartupErrorPresented {
            runtimeStartupErrorPresented = true
            root.enqueueError("本地运行器启动失败：\(error)")
        }
    }

    func presenter() -> UIViewController {
        var page: UIViewController = root
        while let presented = page.presentedViewController { page = presented }
        return page
    }
}
#endif
