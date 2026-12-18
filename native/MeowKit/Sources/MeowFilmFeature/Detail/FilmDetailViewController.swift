#if os(iOS)
import UIKit
import Combine
import MeowDebug
import MeowUI

@MainActor
public final class FilmDetailViewController: PageViewController, UIScrollViewDelegate, FilmPlaybackPage {
    struct EpisodeDirectoryKey: Hashable {
        let source: String?
        let line: String?
        let season: Int?
    }
    struct EpisodeMenuState: Equatable {
        let listVisible: Bool
        let showsDirectory: Bool
        let season: Int?
    }

    public var onPresentPlayback: (() -> Void)?
    public var onSelectItem: ((FilmItem) -> Void)?
    public internal(set) var detail: FilmDetail
    public private(set) var searchContext: FilmSearchContext?
    public var onSelectRelatedItem: ((FilmItem, FilmPlaybackKind) -> Void)?
    public var onActivatePlayback: (() -> Void)?
    public var filmPlaybackModel: FilmPlaybackModel? { model }

    let originalDetail: FilmDetail
    let model: FilmPlaybackModel?
    let library: FilmLibrary
    let images: ArtworkImages
    let scroll = FilmTouchScrollView()
    let content = UIStackView()
    private let heroClip = UIView()
    private let heroMask = CAGradientLayer()
    private let heroScrim = FilmHeroScrimView()
    private var heroCandidates: [URL] = []
    private var displayedHeroURLs: [URL] = []
    private var currentHeroURL: URL?
    private var heroDisplayIdentity: String { "\(originalDetail.item.sourceID):\(originalDetail.item.id):hero" }
    private var logoDisplayIdentity: String { "\(originalDetail.item.sourceID):\(originalDetail.item.id):logo" }
    private var usesLightChrome = false
    private let poster: ArtworkView
    private let logo: ArtworkView
    private let heroSpace = UIView()
    private let titleLabel = UILabel()
    private let metadata = UILabel()
    private let dateLabel = UILabel()
    private let summary = UILabel()
    private var dateContainer: UIView?
    let play = UIButton(type: .system)
    private let favorite = UIButton(type: .custom)
    private var togglingFavorite = false
    let seasonButton = UIButton(type: .system)
    private let summaryButton = UIButton(type: .system)
    let sourceButton = UIButton(type: .system)
    let lineButton = UIButton(type: .system)
    let searchButton = UIButton(type: .system)
    let episodesMoreButton = UIButton(type: .system)
    var episodesMoreContainer = UIView()
    let episodeState = UILabel()
    let playbackState = UILabel()
    let loadingIndicator = UIActivityIndicatorView(style: .medium)
    private var statusContainer = UIView()
    private let sourceRow = UIStackView()
    private var sourceContainer = UIView()
    private var seasonTitle = UIView()
    private var noSources: Bool { model?.presentation?.noSources == true || model?.snapshot?.noSources == true }
    var displayedSnapshot: FilmPlaybackSnapshot?
    var displayedPreviewState: (preview: Bool, canToggle: Bool)?
    var displayedCanRetryMedia: Bool?
    var displayedEpisodeMenuState: EpisodeMenuState?
    private var playbackActivationRequested = false
    private let presentationOwner = UUID()
    private var summaryExpanded = false
    var episodeListVisible = false
    var episodeStateContainer = UIView()
    private(set) lazy var episodeCollection = FilmEpisodeCollectionView(images: images, theme: theme)
    private(set) lazy var castRail = FilmCastRailView(images: images, theme: theme)
    private(set) lazy var similarRail = FilmRelatedRailView(images: images, theme: theme)
    private var castHeadingContainer: UIView?
    private var similarHeadingContainer: UIView?
    private var heroSpaceHeight: NSLayoutConstraint!
    var episodeDirectory: EpisodeDirectoryKey?
    var episodeOffsets: [EpisodeDirectoryKey: CGPoint] = [:]
    var episodeListOffsets: [EpisodeDirectoryKey: CGPoint] = [:]
    var episodeLayouts: [EpisodeDirectoryKey: Bool] = [:]
    var shownEpisodeList = false
    private var sectionTitles: [UILabel] = []
    private var logoHeight: NSLayoutConstraint!
    private var titleContainer = UIView()
    private var logoContainer = UIView()

    private lazy var back = PageHeaderButton(image: PageIcon.image(.back, size: 20),
        accessibilityLabel: "返回") { [weak self] in
            (self?.navigationController as? PageNavigationController)?.requestBack()
        }
    lazy var more: PageHeaderButton = {
        let button = PageHeaderButton(image: UIImage(systemName: "ellipsis")!, accessibilityLabel: "更多")
        button.isEnabled = false
        return button
    }()
    lazy var episodeMore = PageHeaderButton(image: UIImage(systemName: "ellipsis")!,
        accessibilityLabel: "选集视图")

    public init(detail: FilmDetail, library: FilmLibrary, images: ArtworkImages,
                themeProvider: any PageThemeProviding, model: FilmPlaybackModel? = nil) {
        self.detail = detail
        originalDetail = detail
        self.model = model
        self.library = library
        self.images = images
        poster = ArtworkView(size: 0, images: images)
        logo = ArtworkView(size: 0, images: images)
        super.init(themeProvider: themeProvider)
        pageTitle = detail.title
    }

    public convenience init(searchContext: FilmSearchContext, library: FilmLibrary, images: ArtworkImages,
                            themeProvider: any PageThemeProviding, model: FilmPlaybackModel? = nil) {
        self.init(detail: searchContext.detail, library: library, images: images, themeProvider: themeProvider, model: model)
        self.searchContext = searchContext
        observe(searchContext.session.$snapshot.dropFirst().eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in
            self?.receiveSearchUpdate()
        }
    }

    private func receiveSearchUpdate() {
        guard let searchContext, model?.presentation == nil else { return }
        detail = searchContext.detail
        pageTitle = detail.title
        guard isViewLoaded else { return }
        renderMetadata()
        renderRelated()
    }

    public override var preferredStatusBarStyle: UIStatusBarStyle {
        usesLightChrome ? .lightContent : .default
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "film.detail"
        back.accessibilityIdentifier = "page.header.back"
        pageHeader.setLeading(back)
        more.accessibilityIdentifier = "film.detail.more"
        more.isHidden = model == nil
        pageHeader.setTrailing([more])
        heroMask.colors = [UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor]
        heroMask.locations = [0, 0.5, 1]
        heroClip.clipsToBounds = true
        heroClip.layer.mask = heroMask
        poster.layer.cornerRadius = 0
        poster.accessibilityIdentifier = "film.detail.hero"
        poster.backgroundColor = .clear
        poster.onImage = { [weak self] _, _ in self?.updateHero() }
        poster.onFailure = { [weak self] _ in self?.loadNextHeroCandidate() }
        heroClip.addSubview(poster)
        view.addSubview(heroClip)
        heroScrim.accessibilityIdentifier = "film.detail.scrim"
        view.addSubview(heroScrim)
        scroll.accessibilityIdentifier = "film.detail.scroll"
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.alwaysBounceVertical = true
        scroll.delaysContentTouches = false
        scroll.delegate = self
        view.addSubview(scroll)
        scroll.pinEdges(to: view)
        content.axis = .vertical
        content.alignment = .fill
        content.spacing = 0
        scroll.addSubview(content)
        content.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            content.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            content.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
        ])
        heroSpaceHeight = heroSpace.heightAnchor.constraint(equalToConstant: 240)
        heroSpaceHeight.isActive = true
        content.addArrangedSubview(heroSpace)
        configureTitle()
        configureActions()
        configureSections()
        observeDistinct(library.$favorites.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderFavorite() }
        if let model {
            observeDistinct(model.$snapshot.removeDuplicates(by: { lhs, rhs in
                switch (lhs, rhs) { case (nil, nil): true; case (let lhs?, let rhs?): lhs.hasSamePresentation(as: rhs); default: false }
            }).eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderPlayback() }
            observeDistinct(model.$presentation.removeDuplicates(by: { lhs, rhs in
                switch (lhs, rhs) { case (nil, nil): true; case (let lhs?, let rhs?): lhs.hasSamePresentation(as: rhs); default: false }
            }).eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderPlayback() }
            observeDistinct(model.$opening.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderPlayback() }
            observeDistinct(model.$presentationStatus.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderPlayback() }
            observeDistinct(model.$observationError.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.presentPlaybackError() }
            observeDistinct(model.$actionError.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderPlayback() }
            observeDistinct(model.$mediaStopError.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.presentPlaybackError() }
            observeDistinct(model.$sessionReleaseError.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.presentPlaybackError() }
            renderPlayback()
        }
        renderFavorite()
        applyTheme()
    }

    public override func pageDidBecomeVisible() {
        model?.setPresentationVisible(true, owner: presentationOwner)
        activatePlaybackIfVisible()
        resumeVisibleArtworks()
        presentLibraryError()
        presentPlaybackError()
    }

    private func activatePlaybackIfVisible() {
        guard model != nil, !playbackActivationRequested, canPresentPageAlert else { return }
        playbackActivationRequested = true
        if let onActivatePlayback { onActivatePlayback() } else { model?.open() }
    }

    public override func pageDidBecomeHidden() {
        model?.setPresentationVisible(false, owner: presentationOwner)
        playbackActivationRequested = false
    }

    public override func pageDidBecomeInactive() {
        guard let model else { return }
        Task { await model.close(allowSystemOwner: true) }
    }

    private func resumeVisibleArtworks() {
        if let url = currentHeroURL { poster.load(url, displayIdentity: heroDisplayIdentity) }
        if let url = detail.logoURL { logo.load(url, displayIdentity: logoDisplayIdentity) }
        episodeCollection.resumeVisibleArtworks()
        castRail.resumeVisibleArtworks()
        similarRail.resumeVisibleArtworks()
    }

    public override func pageDidFinishAppearing() {
        super.pageDidFinishAppearing()
        activatePlaybackIfVisible()
    }

    private func configureTitle() {
        titleLabel.text = detail.title
        titleLabel.font = .systemFont(ofSize: 32)
        titleLabel.numberOfLines = 2
        titleLabel.textAlignment = .center
        titleLabel.accessibilityIdentifier = "film.detail.title"
        titleLabel.accessibilityTraits = .header
        titleContainer = inset(titleLabel, horizontal: 24)
        content.addArrangedSubview(titleContainer)
        content.setCustomSpacing(16, after: content.arrangedSubviews.last!)
        logo.contentMode = .scaleAspectFit
        logo.accessibilityIdentifier = "film.detail.logo"
        logo.backgroundColor = .clear
        logo.layer.cornerRadius = 0
        logoHeight = logo.heightAnchor.constraint(equalToConstant: 72)
        logoHeight.isActive = true
        logoContainer = inset(logo, horizontal: 56)
        logoContainer.isHidden = true
        content.insertArrangedSubview(logoContainer, at: 1)
        logo.onImage = { [weak self] _, _ in self?.setLogoVisible(true) }
        metadata.font = .systemFont(ofSize: 15)
        metadata.numberOfLines = 2
        metadata.textAlignment = .center
        content.addArrangedSubview(inset(metadata, horizontal: 24))
        renderMetadata()
        content.setCustomSpacing(10, after: content.arrangedSubviews.last!)
        dateLabel.text = detail.releaseDate
        dateLabel.font = .systemFont(ofSize: 14)
        dateLabel.textAlignment = .center
        dateLabel.isHidden = detail.releaseDate?.isEmpty != false
        let date = inset(dateLabel, horizontal: 24)
        dateContainer = date
        date.isHidden = dateLabel.isHidden
        content.addArrangedSubview(date)
        content.setCustomSpacing(24, after: date)
    }

    private func configureActions() {
        var configuration = UIButton.Configuration.filled()
        configuration.title = "播放"
        configuration.image = PageIcon.image(.play, size: 16)
        configuration.imagePadding = 8
        configuration.cornerStyle = .capsule
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
            var attributes = $0
            attributes.font = .systemFont(ofSize: 17)
            return attributes
        }
        play.configuration = configuration
        play.accessibilityIdentifier = "film.detail.play"
        play.heightAnchor.constraint(equalToConstant: 48).isActive = true
        play.addAction(UIAction { [weak self] _ in self?.playSelection() }, for: .touchUpInside)
        let playContainer = inset(play, horizontal: 44)
        content.addArrangedSubview(playContainer)
        content.setCustomSpacing(10, after: playContainer)
        playbackState.font = .systemFont(ofSize: 14)
        playbackState.textAlignment = .center; playbackState.numberOfLines = 2
        playbackState.accessibilityIdentifier = "film.detail.playback-state"
        let status = UIStackView(arrangedSubviews: [loadingIndicator, playbackState])
        status.alignment = .center; status.spacing = 8
        statusContainer = inset(status, horizontal: 24)
        statusContainer.isHidden = true
        content.addArrangedSubview(statusContainer)
        content.setCustomSpacing(12, after: statusContainer)
        favorite.titleLabel?.font = .systemFont(ofSize: 12)
        favorite.accessibilityIdentifier = "film.detail.favorite"
        favorite.heightAnchor.constraint(equalToConstant: 48).isActive = true
        favorite.addAction(UIAction { [weak self] _ in
            guard let self, !self.togglingFavorite else { return }
            self.togglingFavorite = true
            let library = self.library, item = self.detail.item
            Task { [weak self] in
                defer { self?.togglingFavorite = false }
                do { try await library.toggle(item) }
                catch { self?.enqueueError(error.localizedDescription) }
                self?.renderFavorite()
            }
        }, for: .touchUpInside)
        let favoriteContainer = UIView()
        favoriteContainer.addSubview(favorite)
        favorite.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            favorite.centerXAnchor.constraint(equalTo: favoriteContainer.centerXAnchor),
            favorite.topAnchor.constraint(equalTo: favoriteContainer.topAnchor),
            favorite.bottomAnchor.constraint(equalTo: favoriteContainer.bottomAnchor),
            favorite.widthAnchor.constraint(greaterThanOrEqualToConstant: 76),
        ])
        content.addArrangedSubview(favoriteContainer)
        content.setCustomSpacing(24, after: favoriteContainer)
        summary.font = .systemFont(ofSize: 15)
        summary.numberOfLines = 2
        summary.accessibilityIdentifier = "film.detail.summary"
        summaryButton.setTitle("展开", for: .normal)
        summaryButton.titleLabel?.font = .systemFont(ofSize: 14)
        summaryButton.accessibilityIdentifier = "film.detail.summary-toggle"
        summaryButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        summaryButton.isHidden = detail.summary.isEmpty
        summaryButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            summaryExpanded.toggle()
            summary.numberOfLines = summaryExpanded ? 0 : 2
            summaryButton.setTitle(summaryExpanded ? "收起" : "展开", for: .normal)
            summaryButton.accessibilityValue = summaryExpanded ? "已展开" : "已收起"
        }, for: .touchUpInside)
        summaryButton.contentHorizontalAlignment = .leading
        let summaryContent = UIStackView(arrangedSubviews: [summary, summaryButton])
        summaryContent.axis = .vertical
        let summaryContainer = inset(summaryContent)
        content.addArrangedSubview(summaryContainer)
        content.setCustomSpacing(26, after: summaryContainer)
    }

    private func configureSections() {
        configureSources()
        seasonButton.contentHorizontalAlignment = .leading
        seasonButton.titleLabel?.font = .systemFont(ofSize: 21)
        seasonButton.accessibilityIdentifier = "film.detail.season"
        seasonButton.heightAnchor.constraint(equalToConstant: 44).isActive = true
        episodeMore.accessibilityIdentifier = "film.detail.episodes-more"
        let seasonRow = UIStackView(arrangedSubviews: [seasonButton, episodeMore])
        seasonRow.alignment = .center; seasonRow.spacing = 8
        seasonTitle = inset(seasonRow)
        seasonTitle.isHidden = true
        content.addArrangedSubview(seasonTitle)
        content.setCustomSpacing(6, after: seasonTitle)
        content.addArrangedSubview(episodeCollection)
        content.setCustomSpacing(12, after: episodeCollection)

        var moreEpConfig = UIButton.Configuration.tinted()
        moreEpConfig.title = "加载更多"
        moreEpConfig.cornerStyle = .capsule
        moreEpConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
            var attrs = $0; attrs.font = .systemFont(ofSize: 14); return attrs
        }
        episodesMoreButton.configuration = moreEpConfig
        episodesMoreButton.accessibilityIdentifier = "film.detail.episodes-load-more"
        episodesMoreButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        episodesMoreButton.addAction(UIAction { [weak model] _ in model?.command("episodes.more") }, for: .touchUpInside)
        let moreEpRow = UIStackView(arrangedSubviews: [episodesMoreButton])
        moreEpRow.axis = .vertical; moreEpRow.alignment = .center
        episodesMoreContainer = inset(moreEpRow)
        episodesMoreContainer.isHidden = true
        content.addArrangedSubview(episodesMoreContainer)
        content.setCustomSpacing(26, after: episodesMoreContainer)

        episodeState.font = .systemFont(ofSize: 14)
        episodeState.textAlignment = .center; episodeState.numberOfLines = 0
        episodeState.accessibilityIdentifier = "film.detail.episodes-state"
        episodeState.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        var searchConfiguration = UIButton.Configuration.tinted()
        searchConfiguration.title = "加载更多"
        searchConfiguration.cornerStyle = .capsule
        searchConfiguration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
            var attrs = $0; attrs.font = .systemFont(ofSize: 14); return attrs
        }
        searchButton.configuration = searchConfiguration
        searchButton.accessibilityIdentifier = "film.detail.search"
        searchButton.isHidden = true
        searchButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        searchButton.addAction(UIAction { [weak model] _ in model?.command("search.more") }, for: .touchUpInside)
        let episodeStatus = UIStackView(arrangedSubviews: [episodeState, searchButton])
        episodeStatus.axis = .vertical; episodeStatus.alignment = .center; episodeStatus.spacing = 8
        episodeStateContainer = inset(episodeStatus)
        episodeStateContainer.isHidden = model == nil
        content.addArrangedSubview(episodeStateContainer)
        content.setCustomSpacing(26, after: episodeStateContainer)
        episodeCollection.isHidden = true
        castHeadingContainer = addHeading("演职人员")
        content.addArrangedSubview(castRail)
        content.setCustomSpacing(26, after: castRail)
        similarHeadingContainer = addHeading("相似作品")
        similarRail.onSelect = { [weak self] item in
            guard let self else { return }
            if let kind = item.kind, let onSelectRelatedItem {
                onSelectRelatedItem(item, kind == .movie ? .movie : .tv)
            } else if let kind = detail.item.kind, let onSelectRelatedItem {
                onSelectRelatedItem(item, kind == .movie ? .movie : .tv)
            } else { onSelectItem?(item) }
        }
        content.addArrangedSubview(similarRail)
        renderRelated()
        let bottom = UIView()
        bottom.heightAnchor.constraint(equalToConstant: 30).isActive = true
        content.addArrangedSubview(bottom)
    }

    private func configureSources() {
        sourceRow.axis = .horizontal; sourceRow.spacing = 8; sourceRow.distribution = .fillEqually
        sourceRow.isHidden = true
        for (button, title, id) in [(sourceButton, "站点源", "source"), (lineButton, "线路", "line")] {
            button.setTitle(title, for: .normal)
            button.accessibilityLabel = title
            button.titleLabel?.font = .systemFont(ofSize: 14)
            button.titleLabel?.lineBreakMode = .byTruncatingTail
            button.accessibilityIdentifier = "film.detail.\(id)"
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
            sourceRow.addArrangedSubview(button)
        }
        sourceContainer = inset(sourceRow)
        sourceContainer.isHidden = true
        content.addArrangedSubview(sourceContainer)
        content.setCustomSpacing(8, after: sourceContainer)
    }

    func renderMetadata() {
        titleLabel.text = detail.title; pageTitle = detail.title
        var facts: [String] = []
        if let count = detail.seasonCount, count > 0 {
            facts.append("共\u{00A0}\(count)\u{00A0}季" + (detail.episodeCount.map { "\u{00A0}\($0)\u{00A0}集" } ?? ""))
        } else if let count = detail.episodeCount, count > 0 { facts.append("共\u{00A0}\(count)\u{00A0}集") }
        if facts.isEmpty, !detail.item.subtitle.isEmpty { facts.append(detail.item.subtitle) }
        if !detail.item.score.isEmpty { facts.append("评\u{2060}分\u{00A0}\(detail.item.score)") }
        metadata.text = facts.joined(separator: " · "); metadata.isHidden = facts.isEmpty
        metadata.superview?.isHidden = facts.isEmpty
        dateLabel.text = detail.releaseDate; dateLabel.isHidden = detail.releaseDate?.isEmpty != false
        dateContainer?.isHidden = dateLabel.isHidden
        summary.text = detail.summary.isEmpty ? "暂无简介" : detail.summary
        summary.textColor = UIColor(detail.summary.isEmpty ? theme.muted : theme.ink)
        summaryButton.isHidden = detail.summary.isEmpty
        loadHeroCandidates()
        logo.load(detail.logoURL, displayIdentity: logoDisplayIdentity)
        if detail.logoURL == nil { setLogoVisible(false) }
    }

    private func setLogoVisible(_ visible: Bool) {
        guard logoContainer.isHidden == visible else { return }
        titleContainer.isHidden = visible
        logoContainer.isHidden = !visible
    }

    private func loadHeroCandidates() {
        var candidates: [URL] = []
        for url in [detail.backdropURL, detail.item.largePosterURL, detail.item.posterURL]
            .compactMap({ $0 }) where !candidates.contains(url) {
            candidates.append(url)
        }
        guard candidates != displayedHeroURLs else { return }
        displayedHeroURLs = candidates
        heroCandidates = candidates
        currentHeroURL = nil
        loadNextHeroCandidate()
    }

    func renderRelated() {
        let width = max(240, view.safeAreaLayoutGuide.layoutFrame.width)
        let hasCast = !detail.cast.isEmpty
        castHeadingContainer?.isHidden = !hasCast
        castRail.isHidden = !hasCast
        castRail.apply(members: detail.cast, theme: theme)

        let hasSimilar = !detail.similarItems.isEmpty
        similarHeadingContainer?.isHidden = !hasSimilar
        similarRail.isHidden = !hasSimilar
        similarRail.apply(items: detail.similarItems, viewportWidth: width, theme: theme)
    }

    private func loadNextHeroCandidate() {
        guard !heroCandidates.isEmpty else {
            currentHeroURL = nil
            poster.load(nil, displayIdentity: heroDisplayIdentity)
            return
        }
        let next = heroCandidates.removeFirst()
        currentHeroURL = next
        poster.load(next, displayIdentity: heroDisplayIdentity)
    }

    private func renderFavorite() {
        let saved = library.contains(detail.item)
        var configuration = UIButton.Configuration.plain()
        configuration.image = PageIcon.image(.heart, filled: saved, size: 23)
        configuration.title = saved ? "已收藏" : "收藏"
        configuration.imagePlacement = .top
        configuration.imagePadding = 4
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
            var attributes = $0
            attributes.font = .systemFont(ofSize: 12)
            return attributes
        }
        configuration.baseForegroundColor = UIColor(saved ? theme.accent : theme.muted)
        favorite.configuration = configuration
        favorite.accessibilityLabel = (saved ? "取消收藏 " : "收藏 ") + detail.title
        favorite.accessibilityTraits = saved ? [.button, .selected] : .button
    }

    public override func applyTheme() {
        super.applyTheme()
        guard isViewLoaded else { return }
        DebugUIMetrics.shared.increment("film.detail.applyTheme")
        titleLabel.textColor = UIColor(theme.ink)
        metadata.textColor = UIColor(theme.ink)
        dateLabel.textColor = UIColor(theme.muted)
        summary.textColor = UIColor(detail.summary.isEmpty ? theme.muted : theme.ink)
        play.configuration?.baseBackgroundColor = UIColor(theme.accent)
        play.configuration?.baseForegroundColor = UIColor(theme.onAccent)
        seasonButton.setTitleColor(UIColor(seasonButton.isUserInteractionEnabled ? theme.accent : theme.ink), for: .normal)
        playbackState.textColor = UIColor(theme.muted)
        episodeState.textColor = UIColor(theme.muted)
        summaryButton.setTitleColor(UIColor(theme.accent), for: .normal)
        searchButton.configuration?.baseForegroundColor = UIColor(theme.accent)
        episodesMoreButton.configuration?.baseForegroundColor = UIColor(theme.accent)
        loadingIndicator.color = UIColor(theme.muted)
        for button in [sourceButton, lineButton] {
            button.setTitleColor(UIColor(theme.ink), for: .normal)
        }
        for label in sectionTitles { label.textColor = UIColor(theme.ink) }
        episodeCollection.applyTheme(theme)
        castRail.applyTheme(theme)
        similarRail.applyTheme(theme)
        renderFavorite()
        updateHero()
    }

    public override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        updateScrollInsets()
        view.setNeedsLayout()
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let width = view.safeAreaLayoutGuide.layoutFrame.width
        let height = min(340, width * 0.59) + view.safeAreaInsets.top + 150
        if heroSpaceHeight.constant != height { heroSpaceHeight.constant = height }
        updateScrollInsets()
        heroScrim.frame = CGRect(x: 0, y: 0, width: view.bounds.width,
                                 height: view.safeAreaInsets.top + PageLayoutMetrics.navigation + 24)
        episodeCollection.updateViewportWidth(width)
        similarRail.updateViewportWidth(width)
        updateHero()
    }

    private func updateScrollInsets() {
        guard isViewLoaded else { return }
        let bottomInset = view.safeAreaInsets.bottom + 24
        if abs(scroll.contentInset.bottom - bottomInset) > 0.5 {
            scroll.contentInset.bottom = bottomInset
        }
        let topIndicator = pageHeader.frame.maxY
        if abs(scroll.verticalScrollIndicatorInsets.top - topIndicator) > 0.5 {
            scroll.verticalScrollIndicatorInsets.top = topIndicator
        }
        if abs(scroll.verticalScrollIndicatorInsets.bottom - bottomInset) > 0.5 {
            scroll.verticalScrollIndicatorInsets.bottom = bottomInset
        }
    }

    public func scrollViewDidScroll(_ scrollView: UIScrollView) { updateHero() }

    private func updateHero() {
        guard isViewLoaded, heroSpaceHeight != nil else { return }
        let height = heroSpaceHeight.constant
        let geometry = FilmHeroGeometry(offset: scroll.contentOffset.y, height: height,
                                        headerHeight: view.safeAreaInsets.top + PageLayoutMetrics.navigation,
                                        reduceMotion: UIAccessibility.isReduceMotionEnabled)
        heroClip.frame = CGRect(x: 0, y: geometry.translation, width: view.bounds.width, height: height)
        poster.bounds = heroClip.bounds
        poster.center = CGPoint(x: heroClip.bounds.midX, y: heroClip.bounds.midY)
        poster.transform = CGAffineTransform(scaleX: geometry.zoom, y: geometry.zoom)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        heroMask.frame = heroClip.bounds
        CATransaction.commit()
        let headerAlpha = geometry.headerAlpha
        let posterChrome = hasOwnPageHeader && poster.image != nil
        let lightChrome = posterChrome && headerAlpha < 0.5
        heroScrim.alpha = posterChrome ? 1 - headerAlpha : 0
        if hasOwnPageHeader {
            pageHeader.background.alpha = headerAlpha
            pageHeader.title = headerAlpha > 0.75 ? detail.title : nil
            back.tintColor = lightChrome ? .white : UIColor(theme.ink)
            more.tintColor = lightChrome ? .white : UIColor(theme.ink)
        }
        if usesLightChrome != lightChrome {
            usesLightChrome = lightChrome
            setNeedsStatusBarAppearanceUpdate()
        }
    }

    @discardableResult
    private func addHeading(_ title: String) -> UIView {
        let label = UILabel()
        label.text = title
        label.font = .systemFont(ofSize: 21)
        label.accessibilityTraits = .header
        sectionTitles.append(label)
        let container = inset(label)
        content.addArrangedSubview(container)
        content.setCustomSpacing(12, after: container)
        return container
    }

    func debugToggleFavorite() async throws -> Bool {
        try await library.toggle(detail.item)
        renderFavorite()
        return library.contains(detail.item)
    }

    func inset(_ child: UIView, horizontal: CGFloat = 16) -> UIView {
        let container = UIView()
        container.addSubview(child)
        child.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            child.topAnchor.constraint(equalTo: container.topAnchor),
            child.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            child.leadingAnchor.constraint(equalTo: container.safeAreaLayoutGuide.leadingAnchor, constant: horizontal),
            child.trailingAnchor.constraint(equalTo: container.safeAreaLayoutGuide.trailingAnchor, constant: -horizontal),
        ])
        return container
    }
}
#endif

#if os(iOS)

@MainActor
extension FilmDetailViewController {
    func showDirectory(animated: Bool = true) {
        guard let model, let snapshot = model.presentation, snapshot.directory.error == nil,
              let sourceID = snapshot.sourceMenu.selectedID, !snapshot.directory.rawItems.isEmpty else { return }
        let page = FilmDirectoryViewController(
            model: model,
            sourceID: sourceID,
            lineID: snapshot.lineMenu.selectedID,
            themeProvider: themeProvider
        )
        page.onPresentPlayback = onPresentPlayback
        navigationController?.pushViewController(page, animated: animated)
    }

    func renderPlayback() {
        guard isViewLoaded, let model else { return }
        DebugUIMetrics.shared.increment("film.detail.renderPlayback")
        let initialLoading = model.presentation == nil && model.opening
        let playTitle = noSources ? "暂无可用视频源" : initialLoading ? "加载中" : "播放"
        play.isEnabled = model.presentation != nil && !noSources && model.canStartPlayback
        play.configuration?.title = playTitle
        play.accessibilityLabel = playTitle

        let showStatus = !noSources && !initialLoading && !model.isAutoPreparedPaused
        let statusText = showStatus ? model.detailStatusTitle : nil
        let busy = showStatus && (model.opening || model.playbackStatus.busy)
        playbackState.text = statusText == playTitle ? nil : statusText
        statusContainer.isHidden = playbackState.text == nil && !busy
        if busy { loadingIndicator.startAnimating() } else { loadingIndicator.stopAnimating() }
        presentPlaybackError()

        guard let snapshot = model.presentation else {
            displayedSnapshot = nil
            renderSourceMenus(nil)
            renderRuntimeEpisodes()
            updateEpisodeAvailability()
            renderEpisodeMenu()
            renderPreviewMenu(nil)
            return
        }
        let metadataChanged = displayedSnapshot == nil || displayedSnapshot?.work != snapshot.work
        if metadataChanged {
            let next = FilmPlaybackPresentation.detail(snapshot, original: originalDetail)
            let relatedChanged = detail.cast != next.cast || detail.similarItems != next.similarItems
            if detail != next { detail = next; renderMetadata() }
            if relatedChanged { renderRelated() }
        }

        let visibilityChanged = sourceRow.isHidden != noSources
        let sourceMenuChanged = visibilityChanged || displayedSnapshot?.sourceMenu != snapshot.sourceMenu ||
            displayedSnapshot?.lineMenu != snapshot.lineMenu || displayedCanRetryMedia != model.canRetryMedia
        if sourceMenuChanged {
            renderSourceMenus(noSources ? nil : snapshot)
            displayedCanRetryMedia = model.canRetryMedia
        }

        let directoryChanged = visibilityChanged || displayedSnapshot?.directory != snapshot.directory ||
            displayedSnapshot?.sourceMenu != snapshot.sourceMenu || displayedSnapshot?.work.kind != snapshot.work.kind
        if directoryChanged { renderRuntimeEpisodes() }
        updateEpisodeAvailability()
        renderPreviewMenu(noSources ? nil : snapshot)
        renderEpisodeMenu()
        seasonButton.setTitleColor(UIColor(seasonButton.isUserInteractionEnabled ? theme.accent : theme.ink), for: .normal)
        displayedSnapshot = snapshot
    }

    private func renderPreviewMenu(_ snapshot: FilmPlaybackSnapshot?) {
        let previewState = (preview: snapshot?.directory.previewEpisodes == true, canToggle: snapshot?.directory.canTogglePreview == true)
        if let displayedPreviewState, displayedPreviewState == previewState { return }
        displayedPreviewState = previewState
        more.isEnabled = previewState.canToggle || previewState.preview
        guard more.isEnabled else {
            more.setPageMenu(nil)
            return
        }
        more.setPageMenu(PageMenu(items: [
            PageMenuItem(title: "点映", isSelected: previewState.preview, accessibilityIdentifier: "film.detail.preview") { [weak model] in
                guard let model, let current = model.presentation else { return }
                model.command("preview", parameters: ["enabled": .bool(!current.directory.previewEpisodes)])
            }
        ]))
    }

    func updateEpisodeAvailability() {
        episodeCollection.updateAvailability(!noSources && model?.canSelectFromPresentation == true)
    }

    private func renderSourceMenus(_ snapshot: FilmPlaybackSnapshot?) {
        sourceRow.isHidden = snapshot == nil
        sourceContainer.isHidden = sourceRow.isHidden
        guard let snapshot else {
            sourceButton.setPageMenu(nil)
            lineButton.setPageMenu(nil)
            return
        }

        let source = snapshot.sourceMenu
        let selectionItems = selectionActions(source.options, selectedID: source.selectedID, identifier: "source") { [weak model] option in
            model?.command("browse.source", parameters: ["sourceId": .string(option.id)])
        }
        var sourceSections = [PageMenuSection(items: selectionItems)]
        if source.canLoadMore || source.loadingMore {
            sourceSections.append(PageMenuSection(items: [PageMenuItem(title: source.loadingMore ? "正在搜索站点源…" : "加载更多",
                                        isEnabled: !source.loadingMore, accessibilityIdentifier: "film.detail.search-more") { [weak model] in
                model?.command("search.more")
            }]))
        }
        sourceSections.append(PageMenuSection(items: [
            PageMenuItem(title: "刷新目录", accessibilityIdentifier: "film.detail.refresh") { [weak model] in
                model?.command("browse.refresh")
            },
            PageMenuItem(title: "重试地址", isEnabled: model?.canRetryMedia == true,
                         accessibilityIdentifier: "film.detail.retry-media") { [weak model] in
                model?.command("media.retry")
            }
        ]))
        let sourceTitle = source.options.first(where: { $0.id == source.selectedID })?.displayTitle ?? source.placeholder
        sourceButton.setTitle(sourceTitle, for: .normal)
        sourceButton.accessibilityValue = sourceTitle
        sourceButton.isEnabled = !source.disabled
        sourceButton.setPageMenu(source.disabled ? nil : PageMenu(title: "来源", sections: sourceSections))

        let line = snapshot.lineMenu
        lineButton.isHidden = !line.visible
        lineButton.isEnabled = line.visible && !line.options.isEmpty
        guard line.visible else {
            lineButton.setPageMenu(nil)
            return
        }
        let lineTitle = line.options.first(where: { $0.id == line.selectedID })?.displayTitle ?? line.options.first?.label ?? "线路"
        lineButton.setTitle(lineTitle, for: .normal)
        lineButton.accessibilityValue = lineTitle
        let lines = selectionActions(line.options, selectedID: line.selectedID, identifier: "line") { [weak model] option in
            model?.command("browse.line", parameters: ["lineId": .string(option.id)])
        }
        lineButton.setPageMenu(lineButton.isEnabled ? PageMenu(title: "线路", items: lines) : nil)
    }

    private func selectionActions(_ options: [FilmSelectionOption], selectedID: String?, identifier: String,
                                  select: @escaping @MainActor (FilmSelectionOption) -> Void) -> [PageMenuItem] {
        options.map { option in
            PageMenuItem(title: option.displayTitle, isSelected: option.id == selectedID,
                         accessibilityIdentifier: "film.detail.\(identifier).\(option.id)") { select(option) }
        }
    }

    func renderRuntimeEpisodes() {
        guard !noSources, let snapshot = model?.presentation else {
            seasonTitle.isHidden = true
            seasonButton.setPageMenu(nil)
            if !noSources, model?.opening == true, !episodeCollection.currentItems.isEmpty {
                episodeCollection.isHidden = false
                episodeStateContainer.isHidden = true
                episodesMoreContainer.isHidden = true
            } else {
                showEpisodeState(!noSources && model?.opening == true ? "加载中" : nil)
            }
            return
        }
        if snapshot.work.kind == .movie && snapshot.directory.items.isEmpty && !snapshot.directory.loading {
            seasonTitle.isHidden = true
            seasonButton.setPageMenu(nil)
            displayedEpisodeMenuState = nil
            episodeMore.setPageMenu(nil)
            showEpisodeState(nil)
            return
        }
        seasonTitle.isHidden = false
        let seasons = snapshot.directory.seasons
        let selectedSeason = snapshot.directory.selectedSeason
        let currentSeason = seasons.first(where: { $0.season == selectedSeason })
        let baseTitle = currentSeason?.label ??
            (snapshot.directory.mode == "movies" ? "正片" : snapshot.directory.mode == "files" ? "文件" : "集数")
        let selectable = seasons.count > 1
        seasonButton.setTitle(baseTitle + (selectable ? "  ﹀" : ""), for: .normal)
        seasonButton.isUserInteractionEnabled = selectable
        seasonButton.accessibilityTraits = selectable ? [.header, .button] : .header
        if selectable {
            let choices = selectionActions(seasons, selectedID: currentSeason?.id, identifier: "season") { [weak model] option in
                if let season = option.season { model?.command("browse.season", parameters: ["season": .number(Double(season))]) }
            }
            seasonButton.setPageMenu(PageMenu(title: "选择季度", items: choices))
        } else {
            seasonButton.setPageMenu(nil)
        }

        if snapshot.directory.items.isEmpty {
            if snapshot.directory.loading {
                showEpisodeState("加载中")
            } else if snapshot.directory.error != nil {
                showEpisodeState(nil)
            } else {
                showEpisodeState("暂无集数")
                let canSearchMore = snapshot.sourceMenu.options.isEmpty && (snapshot.sourceMenu.canLoadMore || snapshot.sourceMenu.loadingMore)
                searchButton.isHidden = !canSearchMore
                if canSearchMore {
                    searchButton.configuration?.title = snapshot.sourceMenu.loadingMore ? "搜索中..." : "加载更多"
                    searchButton.isEnabled = !snapshot.sourceMenu.loadingMore
                }
            }
            return
        }

        let key = EpisodeDirectoryKey(
            source: snapshot.sourceMenu.selectedID,
            line: snapshot.lineMenu.selectedID,
            season: selectedSeason
        )
        if episodeDirectory != key {
            if let previous = episodeDirectory { episodeLayouts[previous] = episodeListVisible }
            episodeListVisible = episodeLayouts[key] ?? false
        }

        let available = model?.canSelectFromPresentation == true
        let fallbackArt = detail.item.posterURL ?? detail.item.largePosterURL
        var items: [FilmEpisodeListItem] = []
        items.reserveCapacity(snapshot.directory.items.count)
        for row in snapshot.directory.items {
            let ep = FilmPlaybackPresentation.episode(
                from: row,
                mode: snapshot.directory.mode,
                fallbackArtworkURL: fallbackArt
            )
            let itemID = row.id
            var handler: (@MainActor () -> Void)? = nil
            if row.isPlayable {
                handler = { [weak self] in
                    self?.model?.selectItem(itemID)
                    self?.onPresentPlayback?()
                }
            }
            items.append(FilmEpisodeListItem(
                id: itemID,
                episode: ep,
                accessibilityID: "film.item.\(itemID)",
                enabled: available && handler != nil,
                onSelect: handler
            ))
        }

        applyEpisodeItems(items, directory: key)
        let showMoreEpisodes = snapshot.directory.canLoadMore || snapshot.directory.loadingMore
        episodesMoreContainer.isHidden = !showMoreEpisodes
        if showMoreEpisodes {
            episodesMoreButton.configuration?.title = snapshot.directory.loadingMore ? "加载中..." : "加载更多"
            episodesMoreButton.isEnabled = !snapshot.directory.loadingMore
        }
    }

    func applyEpisodeItems(_ items: [FilmEpisodeListItem], directory: EpisodeDirectoryKey) {
        let changed = episodeDirectory != directory
        let layoutChanged = shownEpisodeList != episodeListVisible
        if let previous = episodeDirectory, changed || layoutChanged {
            if shownEpisodeList {
                episodeListOffsets[previous] = episodeCollection.contentOffset
            } else {
                episodeOffsets[previous] = episodeCollection.contentOffset
            }
        }
        episodeCollection.isHidden = false
        episodeStateContainer.isHidden = true
        episodeState.isHidden = true
        searchButton.isHidden = true

        let width = max(240, view.safeAreaLayoutGuide.layoutFrame.width)
        episodeCollection.apply(items: items, isList: episodeListVisible, viewportWidth: width, theme: theme)
        if changed || layoutChanged {
            let targetOffset = episodeListVisible
                ? (episodeListOffsets[directory] ?? .zero)
                : (episodeOffsets[directory] ?? .zero)
            episodeCollection.setContentOffset(targetOffset, animated: false)
        }
        episodeDirectory = directory
        shownEpisodeList = episodeListVisible
    }

    func playSelection() {
        guard let model, model.canStartPlayback else { return }
        model.send("play")
        onPresentPlayback?()
    }

    func renderEpisodeMenu() {
        guard !seasonTitle.isHidden else {
            displayedEpisodeMenuState = nil
            episodeMore.setPageMenu(nil)
            return
        }
        let showsDirectory: Bool
        if let snapshot = model?.presentation, snapshot.directory.error == nil,
           snapshot.sourceMenu.selectedID != nil, !snapshot.directory.rawItems.isEmpty {
            showsDirectory = true
        } else {
            showsDirectory = false
        }
        let nextState = EpisodeMenuState(listVisible: episodeListVisible, showsDirectory: showsDirectory,
                                         season: model?.presentation?.directory.selectedSeason)
        guard displayedEpisodeMenuState != nextState else { return }
        displayedEpisodeMenuState = nextState
        var actions = [
            PageMenuItem(title: "卡片视图", isSelected: !episodeListVisible,
                         accessibilityIdentifier: "film.detail.cards") { [weak self] in
                self?.episodeListVisible = false; self?.renderRuntimeEpisodes(); self?.updateEpisodeAvailability(); self?.renderEpisodeMenu()
            },
            PageMenuItem(title: "列表视图", isSelected: episodeListVisible,
                         accessibilityIdentifier: "film.detail.list") { [weak self] in
                self?.episodeListVisible = true; self?.renderRuntimeEpisodes(); self?.updateEpisodeAvailability(); self?.renderEpisodeMenu()
            },
        ]
        if showsDirectory {
            actions.append(PageMenuItem(title: "查看原始列表", accessibilityIdentifier: "film.detail.directory") { [weak self] in
                self?.showDirectory()
            })
        }
        episodeMore.setPageMenu(PageMenu(items: actions))
    }

    func showEpisodeState(_ text: String?) {
        episodeCollection.isHidden = true
        episodesMoreContainer.isHidden = true
        episodeStateContainer.isHidden = text == nil
        episodeState.text = text
        episodeState.isHidden = text == nil
        searchButton.isHidden = true
    }

    func presentLibraryError() {
        syncErrorSource(
            "library",
            message: library.loadError?.localizedDescription,
            token: library.loadError.map { AnyHashable(String(describing: $0)) }
        )
    }

    func presentPlaybackError() {
        guard let model, let notice = model.currentErrorNotice else {
            clearErrorSource("playback")
            return
        }
        syncErrorSource("playback", message: notice.message, token: AnyHashable(notice.token), acknowledged: { [weak self, weak model] in
            self?.clearErrorSource("playback")
            model?.acknowledgeError(token: notice.token)
        })
    }
}
#endif
