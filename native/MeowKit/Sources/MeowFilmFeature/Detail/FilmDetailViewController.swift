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
    let heroClip = UIView()
    let heroMask = CAGradientLayer()
    let heroScrim = FilmHeroScrimView()
    var heroCandidates: [URL] = []
    var displayedHeroURLs: [URL] = []
    var currentHeroURL: URL?
    var retryableHeroURL: URL?
    var heroUnavailable = false
    var heroIsPortrait = false
    var hasLoadedHeroCandidates = false
    var heroDisplayIdentity: String { "\(originalDetail.item.sourceID):\(originalDetail.item.id):hero" }
    var logoDisplayIdentity: String { "\(originalDetail.item.sourceID):\(originalDetail.item.id):logo" }
    var usesLightChrome = false
    let poster: ArtworkView
    let logo: ArtworkView
    let heroSpace = UIView()
    let titleLabel = UILabel()
    let metadata = UILabel()
    let dateLabel = UILabel()
    let summary = UILabel()
    var summaryContainer: UIView?
    var summaryCollapsedHeightConstraint: NSLayoutConstraint!
    var summaryMinHeightConstraint: NSLayoutConstraint!
    let play = UIButton(type: .system)
    let shortVideoButton = UIButton(type: .system)
    var shortVideoTrailingConstraint: NSLayoutConstraint!
    let favorite = FilmDetailHeaderActionButton(frame: .zero)
    var favoriteInHeader = false
    var togglingFavorite = false
    let seasonButton = UIButton(type: .system)
    let seasonLeadingHost = UIView()
    let episodeRangeClip = UIView()
    var rangeCollapsedWidth: NSLayoutConstraint!
    var rangeExpandedLeading: NSLayoutConstraint!
    var rangesExpanded = false
    var programmaticRangeTargetBucket: Int?
    let episodeRangeButton = PageHeaderButton(image: PageIcon.image(.episodes, size: 18), accessibilityLabel: "集数范围")
    let loadMoreEpisodes = UIButton(type: .system)
    lazy var episodeActions = UIStackView(arrangedSubviews: [episodeRangeButton, loadMoreEpisodes, episodeMore])
    lazy var seasonRow = UIStackView(arrangedSubviews: [seasonLeadingHost, episodeActions])
    var seasonRowContainer: UIView?
    let episodeRangeBar = FilmEpisodeRangeBarView(accessibilityPrefix: "film.detail.episode-range",
                                                         horizontalInset: 0, managesVisibility: false)
    let episodeLoadingIndicator = UIActivityIndicatorView(style: .medium)
    let episodeContentSlot = UIView()
    var noSources: Bool { model?.presentation?.noSources == true || model?.snapshot?.noSources == true }
    var sourcesPending: Bool { model?.presentation?.sourcesPending == true || model?.snapshot?.sourcesPending == true }
    var terminalNoSources: Bool { noSources && !sourcesPending }
    var displayedSnapshot: FilmPlaybackSnapshot?
    var cachedPresentation: FilmPlaybackSnapshot?
    private(set) var seededFromCache = false
    var resolvedHeroURL: URL?
    var pendingCachedPlayShortVideo: Bool?
    var effectivePresentation: FilmPlaybackSnapshot? {
        guard let live = model?.presentation else { return cachedPresentation }
        if cachedPresentation != nil && (live.entryResolution == "loading" || (live.directory.loading && live.directory.items.isEmpty)) {
            return cachedPresentation
        }
        return live
    }
    var effectiveActiveDisplayItem: FilmDirectoryItem? {
        effectivePresentation?.directory.items.first(where: \.active) ?? effectivePresentation?.directory.items.first
    }
    var playbackActivationRequested = false
    private var playbackRenderScheduled = false
    let presentationOwner = UUID()
    var summaryExpanded = false
    var summaryMeasuredWidth: CGFloat = 0
    var summaryShowsMore = false
    struct ActiveEpisodeScroll: Equatable {
        let directory: EpisodeDirectoryKey
        let itemID: String?
    }
    var lastActiveEpisodeScroll: ActiveEpisodeScroll?
    var animateEpisodeScroll = false
    var pendingActiveEpisodeScroll: ActiveEpisodeScroll?
    private(set) lazy var episodeCollection = FilmEpisodeCollectionView(images: images, theme: theme, focalCache: model?.media.episodeFocalCache)
    private(set) lazy var castRail = FilmCastRailView(images: images, theme: theme)
    private(set) lazy var similarRail = FilmRelatedRailView(images: images, theme: theme)
    var castHeadingContainer: UIView?
    var similarHeadingContainer: UIView?
    var heroSpaceHeight: NSLayoutConstraint!
    var heroPosterHeight: CGFloat = 240
    var episodeDirectory: EpisodeDirectoryKey?
    var episodeOffsets: [EpisodeDirectoryKey: CGPoint] = [:]
    var sectionTitles: [UILabel] = []
    var logoWidthConstraint: NSLayoutConstraint!
    var logoHeightConstraint: NSLayoutConstraint!
    let titleOverlayHost = UIView()
    var titleOverlayTopGuard: NSLayoutConstraint!
    var logoNaturalSize: CGSize?
    var lastLogoLayoutSize: CGSize = .zero
    var headerFactsContainer = UIView()
    var headerFactsHeightConstraint: NSLayoutConstraint!

    lazy var back = PageHeaderButton(image: PageIcon.image(.back, size: 20),
        accessibilityLabel: "返回") { [weak self] in
            (self?.navigationController as? PageNavigationController)?.requestBack()
        }
    let moreBackdrop = UIView()
    let moreBlur = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
    var moreBackdropOverHero: Bool?
    var moreBackdropDark: Bool?
    lazy var more: PageHeaderButton = {
        let button = PageHeaderButton(image: PageIcon.image(.more, size: 18), accessibilityLabel: "更多")
        button.isEnabled = false
        return button
    }()
    lazy var episodeMore = PageHeaderButton(
        image: PageIcon.image(.more, size: 18),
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

    func receiveSearchUpdate() {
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
        configureMoreBackdrop()
        more.setPageMenu { [weak self] in self?.buildMoreMenu() }
        favorite.accessibilityIdentifier = "film.detail.favorite"
        favorite.addAction(UIAction { [weak self] _ in self?.toggleFavorite() }, for: .touchUpInside)
        pageHeader.setTrailing([favorite, more])
        favoriteInHeader = true
        heroMask.colors = [UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor]
        heroMask.locations = [0, 0.55, 1]
        heroClip.clipsToBounds = true
        heroClip.layer.mask = heroMask
        poster.layer.cornerRadius = 0
        poster.crossfadesOnImageChange = true
        poster.accessibilityIdentifier = "film.detail.hero"
        poster.backgroundColor = .clear
        poster.onImage = { [weak self] image, _ in
            guard let self else { return }
            self.heroUnavailable = false
            self.retryableHeroURL = nil
            self.resolvedHeroURL = self.currentHeroURL
            self.model?.media.detailPresentationCache.updateResolvedHeroURL(self.currentHeroURL, for: self.originalDetail.item)
            self.updateHeroPortraitState(for: image)
            self.view.setNeedsLayout()
            if !self.episodeCollection.currentItems.isEmpty { self.renderEpisodes() }
            self.updateHero()
        }
        poster.onFailure = { [weak self] url in
            guard let self else { return }
            if self.poster.hasRetryableFailure && self.retryableHeroURL == nil {
                self.retryableHeroURL = url
            }
            self.loadNextHeroCandidate()
        }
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
                switch (lhs, rhs) { case (nil, nil): true; case (let lhs?, let rhs?): lhs.hasSameDetailPresentation(as: rhs); default: false }
            }).eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.scheduleRenderPlayback() }
            observeDistinct(model.$presentation.removeDuplicates(by: { lhs, rhs in
                switch (lhs, rhs) { case (nil, nil): true; case (let lhs?, let rhs?): lhs.hasSameDetailPresentation(as: rhs); default: false }
            }).eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.scheduleRenderPlayback() }
            observeDistinct(model.$opening.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.scheduleRenderPlayback() }
            observeDistinct(model.$presentationStatus.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.scheduleRenderPlayback() }
            observeDistinct(model.$errorState.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.scheduleRenderPlayback() }
            seedCachedPresentationIfAvailable()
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
        if model != nil { renderPlayback() }
    }

    func activatePlaybackIfVisible() {
        guard model != nil, !playbackActivationRequested, canPresentPageAlert else { return }
        playbackActivationRequested = true
        if let onActivatePlayback { onActivatePlayback() } else { model?.open() }
    }

    public override func pageDidBecomeHidden() {
        pendingCachedPlayShortVideo = nil
        model?.setPresentationVisible(false, owner: presentationOwner)
        playbackActivationRequested = false
    }

    public override func pageDidBecomeInactive() {}

    func resumeVisibleArtworks() {
        if poster.hasRetryableFailure {
            poster.retryFailedLoad()
        } else if let url = currentHeroURL ?? retryableHeroURL {
            if currentHeroURL == nil {
                currentHeroURL = url
            }
            poster.load(url, displayIdentity: heroDisplayIdentity)
        }
        if let url = detail.logoURL { logo.load(url, displayIdentity: logoDisplayIdentity) }
        episodeCollection.resumeVisibleArtworks()
        castRail.resumeVisibleArtworks()
        similarRail.resumeVisibleArtworks()
    }

    public override func pageDidFinishAppearing() {
        super.pageDidFinishAppearing()
        activatePlaybackIfVisible()
    }

    func configureMoreBackdrop() {
        moreBackdrop.translatesAutoresizingMaskIntoConstraints = false
        moreBackdrop.layer.cornerRadius = 18
        moreBackdrop.clipsToBounds = true
        moreBackdrop.isUserInteractionEnabled = false
        more.insertSubview(moreBackdrop, at: 0)
        moreBlur.translatesAutoresizingMaskIntoConstraints = false
        moreBackdrop.addSubview(moreBlur)
        NSLayoutConstraint.activate([
            moreBackdrop.centerXAnchor.constraint(equalTo: more.centerXAnchor),
            moreBackdrop.centerYAnchor.constraint(equalTo: more.centerYAnchor),
            moreBackdrop.widthAnchor.constraint(equalToConstant: 36),
            moreBackdrop.heightAnchor.constraint(equalToConstant: 36),
            moreBlur.leadingAnchor.constraint(equalTo: moreBackdrop.leadingAnchor),
            moreBlur.trailingAnchor.constraint(equalTo: moreBackdrop.trailingAnchor),
            moreBlur.topAnchor.constraint(equalTo: moreBackdrop.topAnchor),
            moreBlur.bottomAnchor.constraint(equalTo: moreBackdrop.bottomAnchor),
        ])
        updateMoreBackdrop(overHero: false)
    }

    func updateMoreBackdrop(overHero: Bool) {
        let dark = overHero || theme.dark
        guard moreBackdropOverHero != overHero || moreBackdropDark != dark else { return }
        moreBackdropOverHero = overHero
        moreBackdropDark = dark
        moreBlur.effect = UIBlurEffect(style: dark ? .systemUltraThinMaterialDark : .systemUltraThinMaterialLight)
        moreBackdrop.backgroundColor = overHero ? UIColor.black.withAlphaComponent(0.28)
            : (dark ? UIColor.white.withAlphaComponent(0.10) : UIColor.black.withAlphaComponent(0.06))
        moreBackdrop.layer.borderWidth = 0.5
        moreBackdrop.layer.borderColor = (overHero ? UIColor.white.withAlphaComponent(0.22)
            : (dark ? UIColor.white.withAlphaComponent(0.14) : UIColor.black.withAlphaComponent(0.08))).cgColor
    }

    func configureTitle() {
        titleLabel.text = detail.title
        titleLabel.font = .systemFont(ofSize: 32, weight: .regular)
        titleLabel.numberOfLines = 2
        titleLabel.textAlignment = .center
        titleLabel.accessibilityIdentifier = "film.detail.title"
        titleLabel.accessibilityTraits = .header
        logo.decodeMaxPixelSize = 960
        logo.contentMode = .scaleAspectFit
        logo.accessibilityIdentifier = "film.detail.logo"
        logo.backgroundColor = .clear
        logo.layer.cornerRadius = 0
        logo.clipsToBounds = false
        logo.layer.shadowColor = UIColor.black.cgColor
        logo.layer.shadowRadius = 6
        logo.layer.shadowOffset = CGSize(width: 0, height: 2)
        logo.onImage = { [weak self] image, _ in
            guard let self else { return }
            self.logoNaturalSize = image.size
            self.updateLogoLayout()
            self.setLogoVisible(true)
        }
        titleOverlayHost.translatesAutoresizingMaskIntoConstraints = false
        heroSpace.addSubview(titleOverlayHost)
        titleOverlayHost.isUserInteractionEnabled = false
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        logo.translatesAutoresizingMaskIntoConstraints = false
        titleOverlayHost.addSubview(titleLabel)
        titleOverlayHost.addSubview(logo)
        titleOverlayTopGuard = titleOverlayHost.topAnchor.constraint(greaterThanOrEqualTo: heroSpace.topAnchor, constant: 80)
        logoWidthConstraint = logo.widthAnchor.constraint(equalToConstant: 180)
        logoHeightConstraint = logo.heightAnchor.constraint(equalToConstant: 90)
        NSLayoutConstraint.activate([
            titleOverlayHost.leadingAnchor.constraint(equalTo: heroSpace.safeAreaLayoutGuide.leadingAnchor, constant: 24),
            titleOverlayHost.trailingAnchor.constraint(equalTo: heroSpace.safeAreaLayoutGuide.trailingAnchor, constant: -24),
            titleOverlayHost.bottomAnchor.constraint(equalTo: heroSpace.bottomAnchor, constant: -8),
            titleOverlayTopGuard,
            titleLabel.centerXAnchor.constraint(equalTo: titleOverlayHost.centerXAnchor),
            titleLabel.bottomAnchor.constraint(equalTo: titleOverlayHost.bottomAnchor),
            titleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: titleOverlayHost.leadingAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: titleOverlayHost.trailingAnchor),
            logo.centerXAnchor.constraint(equalTo: titleOverlayHost.centerXAnchor),
            logo.bottomAnchor.constraint(equalTo: titleOverlayHost.bottomAnchor),
            logo.topAnchor.constraint(greaterThanOrEqualTo: titleOverlayHost.topAnchor),
            logoWidthConstraint, logoHeightConstraint,
        ])
        logo.isHidden = true

        metadata.font = .systemFont(ofSize: 15, weight: .regular)
        metadata.numberOfLines = 1
        metadata.lineBreakMode = .byTruncatingTail
        metadata.textAlignment = .center
        dateLabel.font = .systemFont(ofSize: 14, weight: .regular)
        dateLabel.numberOfLines = 1
        dateLabel.lineBreakMode = .byTruncatingTail
        dateLabel.textAlignment = .center
        let factsStack = UIStackView(arrangedSubviews: [metadata, dateLabel])
        factsStack.axis = .vertical
        factsStack.spacing = 4
        factsStack.translatesAutoresizingMaskIntoConstraints = false
        headerFactsContainer.addSubview(factsStack)
        NSLayoutConstraint.activate([
            factsStack.leadingAnchor.constraint(equalTo: headerFactsContainer.leadingAnchor, constant: 24),
            factsStack.trailingAnchor.constraint(equalTo: headerFactsContainer.trailingAnchor, constant: -24),
            factsStack.topAnchor.constraint(equalTo: headerFactsContainer.topAnchor),
            factsStack.bottomAnchor.constraint(equalTo: headerFactsContainer.bottomAnchor),
        ])
        headerFactsHeightConstraint = headerFactsContainer.heightAnchor.constraint(equalToConstant: ceil(metadata.font.lineHeight) + 4 + ceil(dateLabel.font.lineHeight))
        headerFactsHeightConstraint.isActive = true
        content.setCustomSpacing(10, after: heroSpace)
        content.addArrangedSubview(headerFactsContainer)
        renderMetadata()
    }

    func configureActions() {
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
        play.isEnabled = false
        play.addAction(UIAction { [weak self] _ in self?.playSelection() }, for: .touchUpInside)
        var short = UIButton.Configuration.filled()
        short.image = PageIcon.image(.shortVideo, size: 18)
        short.cornerStyle = .capsule
        short.contentInsets = .zero
        shortVideoButton.configuration = short
        shortVideoButton.accessibilityIdentifier = "film.detail.short-video"
        shortVideoButton.accessibilityLabel = "短视频"
        shortVideoButton.isEnabled = false
        shortVideoButton.addAction(UIAction { [weak self] _ in
            guard let self, let model else { return }
            if model.canStartPlayback {
                model.enterShortVideoAndPlay()
                onPresentPlayback?()
            } else if cachedPresentation != nil {
                pendingCachedPlayShortVideo = true
                activatePlaybackIfVisible()
            }
        }, for: .touchUpInside)
        let playContainer = UIView()
        play.translatesAutoresizingMaskIntoConstraints = false
        shortVideoButton.translatesAutoresizingMaskIntoConstraints = false
        playContainer.addSubview(play)
        playContainer.addSubview(shortVideoButton)
        let preferred = play.widthAnchor.constraint(equalToConstant: 228)
        preferred.priority = UILayoutPriority(999)
        let shortWidth = shortVideoButton.widthAnchor.constraint(equalToConstant: 44)
        shortVideoTrailingConstraint = shortVideoButton.trailingAnchor.constraint(lessThanOrEqualTo: playContainer.safeAreaLayoutGuide.trailingAnchor, constant: -16)
        NSLayoutConstraint.activate([
            play.centerXAnchor.constraint(equalTo: playContainer.safeAreaLayoutGuide.centerXAnchor),
            play.centerYAnchor.constraint(equalTo: playContainer.centerYAnchor),
            play.topAnchor.constraint(equalTo: playContainer.topAnchor),
            play.bottomAnchor.constraint(equalTo: playContainer.bottomAnchor),
            play.heightAnchor.constraint(equalToConstant: 44),
            shortVideoButton.leadingAnchor.constraint(equalTo: play.trailingAnchor, constant: 8),
            shortVideoButton.centerYAnchor.constraint(equalTo: play.centerYAnchor),
            shortVideoButton.heightAnchor.constraint(equalToConstant: 44),
            shortWidth,
            preferred, play.widthAnchor.constraint(lessThanOrEqualTo: playContainer.safeAreaLayoutGuide.widthAnchor, constant: -32),
        ])
        shortVideoTrailingConstraint.isActive = true
        content.addArrangedSubview(playContainer)
        content.setCustomSpacing(14, after: playContainer)
        content.setCustomSpacing(12, after: headerFactsContainer)

        summary.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 14))
        summary.numberOfLines = summaryExpanded ? 0 : 3
        summary.lineBreakMode = .byWordWrapping
        summary.accessibilityIdentifier = "film.detail.summary"
        summary.isUserInteractionEnabled = true
        summary.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(summaryTapped)))
        let container = UIView()
        summary.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(summary)
        NSLayoutConstraint.activate([
            summary.topAnchor.constraint(equalTo: container.topAnchor),
            summary.leadingAnchor.constraint(equalTo: container.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            summary.trailingAnchor.constraint(equalTo: container.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            summary.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor),
        ])
        summaryContainer = container
        summaryCollapsedHeightConstraint = container.heightAnchor.constraint(equalToConstant: ceil(summary.font.lineHeight * 3))
        summaryCollapsedHeightConstraint.priority = .defaultLow
        summaryCollapsedHeightConstraint.isActive = true
        summaryMinHeightConstraint = container.heightAnchor.constraint(greaterThanOrEqualToConstant: ceil(summary.font.lineHeight * 3))
        summaryMinHeightConstraint.isActive = true
        content.addArrangedSubview(container)
        content.setCustomSpacing(20, after: container)
    }

    @objc func summaryTapped() {
        guard summaryExpanded || summaryShowsMore else { return }
        summaryExpanded.toggle()
        summary.accessibilityValue = summaryExpanded ? "已展开" : "已收起"
        updateSummaryText()
    }

    func configureSections() {
        seasonButton.contentHorizontalAlignment = .leading
        seasonButton.accessibilityIdentifier = "film.detail.season"
        seasonButton.heightAnchor.constraint(equalToConstant: 44).isActive = true
        seasonButton.setContentHuggingPriority(.required, for: .horizontal)
        seasonRow.axis = .horizontal
        seasonRow.alignment = .center
        episodeActions.spacing = -4
        seasonButton.translatesAutoresizingMaskIntoConstraints = false
        seasonLeadingHost.addSubview(seasonButton)
        episodeRangeClip.translatesAutoresizingMaskIntoConstraints = false
        episodeRangeClip.clipsToBounds = true
        seasonLeadingHost.addSubview(episodeRangeClip)
        episodeRangeBar.translatesAutoresizingMaskIntoConstraints = false
        episodeRangeClip.addSubview(episodeRangeBar)
        rangeCollapsedWidth = episodeRangeClip.widthAnchor.constraint(equalToConstant: 0)
        rangeExpandedLeading = episodeRangeClip.leadingAnchor.constraint(equalTo: seasonLeadingHost.leadingAnchor)
        NSLayoutConstraint.activate([
            seasonLeadingHost.heightAnchor.constraint(equalToConstant: 44),
            seasonButton.leadingAnchor.constraint(equalTo: seasonLeadingHost.leadingAnchor),
            seasonButton.centerYAnchor.constraint(equalTo: seasonLeadingHost.centerYAnchor),
            episodeRangeClip.trailingAnchor.constraint(equalTo: seasonLeadingHost.trailingAnchor),
            episodeRangeClip.centerYAnchor.constraint(equalTo: seasonLeadingHost.centerYAnchor),
            episodeRangeClip.heightAnchor.constraint(equalToConstant: 28),
            rangeCollapsedWidth,
            episodeRangeBar.leadingAnchor.constraint(equalTo: episodeRangeClip.leadingAnchor),
            episodeRangeBar.trailingAnchor.constraint(equalTo: episodeRangeClip.trailingAnchor),
            episodeRangeBar.centerYAnchor.constraint(equalTo: episodeRangeClip.centerYAnchor),
        ])
        episodeCollection.onUserBeginDragging = { [weak self] in
            self?.programmaticRangeTargetBucket = nil
        }
        episodeCollection.onProgrammaticScrollEnded = { [weak self] in
            self?.programmaticRangeTargetBucket = nil
        }
        episodeCollection.onVisibleAnchorChanged = { [weak self] itemID in
            self?.handleEpisodeViewportAnchorChanged(itemID: itemID)
        }
        episodeRangeButton.accessibilityIdentifier = "film.detail.ranges"
        episodeRangeButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            rangesExpanded.toggle()
            updateRanges(animated: true)
        }, for: .touchUpInside)
        loadMoreEpisodes.setTitle("加载更多", for: .normal)
        loadMoreEpisodes.titleLabel?.font = .systemFont(ofSize: 15)
        loadMoreEpisodes.addAction(UIAction { [weak self] _ in
            guard let snapshot = self?.model?.presentation, snapshot.sourceMenu.selectedID == "smart",
                  snapshot.directory.canLoadMore, !snapshot.directory.loadingMore else { return }
            self?.model?.command("episodes.more")
        }, for: .touchUpInside)
        episodeMore.accessibilityIdentifier = "film.detail.episodes-more"
        episodeMore.addAction(UIAction { [weak self] _ in self?.showEpisodeList() }, for: .touchUpInside)
        let rowContainer = UIView()
        rowContainer.isHidden = model == nil
        rowContainer.heightAnchor.constraint(equalToConstant: 44).isActive = true
        seasonRow.translatesAutoresizingMaskIntoConstraints = false
        rowContainer.addSubview(seasonRow)
        NSLayoutConstraint.activate([
            seasonRow.leadingAnchor.constraint(equalTo: rowContainer.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            seasonRow.trailingAnchor.constraint(equalTo: rowContainer.safeAreaLayoutGuide.trailingAnchor, constant: -6),
            seasonRow.topAnchor.constraint(equalTo: rowContainer.topAnchor),
            seasonRow.bottomAnchor.constraint(equalTo: rowContainer.bottomAnchor),
        ])
        seasonRowContainer = rowContainer
        content.addArrangedSubview(rowContainer)
        content.setCustomSpacing(6, after: rowContainer)

        episodeLoadingIndicator.hidesWhenStopped = true
        episodeLoadingIndicator.isHidden = true
        episodeLoadingIndicator.translatesAutoresizingMaskIntoConstraints = false
        episodeCollection.isHidden = true
        episodeCollection.translatesAutoresizingMaskIntoConstraints = false
        episodeContentSlot.addSubview(episodeCollection)
        episodeContentSlot.addSubview(episodeLoadingIndicator)
        NSLayoutConstraint.activate([
            episodeCollection.leadingAnchor.constraint(equalTo: episodeContentSlot.leadingAnchor),
            episodeCollection.trailingAnchor.constraint(equalTo: episodeContentSlot.trailingAnchor),
            episodeCollection.topAnchor.constraint(equalTo: episodeContentSlot.topAnchor),
            episodeCollection.bottomAnchor.constraint(equalTo: episodeContentSlot.bottomAnchor),
            episodeLoadingIndicator.centerXAnchor.constraint(equalTo: episodeContentSlot.centerXAnchor),
            episodeLoadingIndicator.centerYAnchor.constraint(equalTo: episodeContentSlot.centerYAnchor),
            episodeContentSlot.heightAnchor.constraint(greaterThanOrEqualToConstant: 120),
        ])
        episodeContentSlot.isHidden = model == nil
        content.addArrangedSubview(episodeContentSlot)
        content.setCustomSpacing(26, after: episodeContentSlot)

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

    func renderMetadata() {
        titleLabel.text = detail.title; pageTitle = detail.title
        renderHeaderFacts()
        summaryMeasuredWidth = 0
        updateSummaryText()
        loadHeroCandidates()
        logo.load(detail.logoURL, displayIdentity: logoDisplayIdentity)
        if detail.logoURL == nil { logoNaturalSize = nil; setLogoVisible(false) }
    }

    func renderHeaderFacts() {
        let snapshot = effectivePresentation
        let source = snapshot?.sourceMenu.options.first { $0.id == snapshot?.sourceMenu.selectedID }
        let item = effectiveActiveDisplayItem
        var facts: [String] = []
        if let source, source.kind != "tmdb", source.kind != "douban", source.kind != "smart" {
            facts.append(source.triggerLabel)
        }
        if snapshot?.directory.seasons.isEmpty == false, let season = snapshot?.directory.selectedSeason {
            facts.append("第 \(season) 季")
        }
        if let item, snapshot?.directory.mode != "movies" {
            let number = item.numberLabel.isEmpty ? item.episode.map { String($0) } : item.numberLabel
            if let number { facts.append("第 \(number) 集") }
            var title = item.title
            if let number, snapshot?.directory.mode == "episodes" {
                let label = "第\(number)集"
                if title == label { title = "" }
                else if title.hasPrefix(label + " · ") { title.removeFirst(label.count + 3) }
            }
            if !title.isEmpty { facts.append(title) }
        }
        metadata.text = facts.joined(separator: " · ")
        let date = item?.airDate.split(separator: "-").compactMap { Int($0) } ?? []
        dateLabel.text = source?.kind == "tmdb" && date.count == 3 ? "\(date[0])年\(date[1])月\(date[2])日" : nil
    }

    func setLogoVisible(_ visible: Bool) {
        logo.isHidden = !visible
        titleLabel.isHidden = visible
        updateHeroMaskLocations()
        view.setNeedsLayout()
    }

    func updateLogoLayout() {
        guard let size = logoNaturalSize, size.width > 0, size.height > 0 else { return }
        let maxWidth = max(120, min(view.bounds.width - 72, 300))
        let guardHeight = view.safeAreaInsets.top + PageLayoutMetrics.navigation + 12
        let maxHeight = max(84, heroSpaceHeight.constant - guardHeight - 12)
        let ratio = size.width / size.height
        let capWidth: CGFloat
        let capHeight: CGFloat
        if ratio >= 2.2 { capWidth = maxWidth; capHeight = min(maxHeight, 96) }
        else if ratio >= 1.2 { capWidth = min(maxWidth, 250); capHeight = min(maxHeight, 128) }
        else if ratio >= 0.8 { capWidth = min(maxWidth, 180); capHeight = min(maxHeight, 156) }
        else { capWidth = min(maxWidth, 160); capHeight = min(maxHeight, min(196, heroPosterHeight * 0.48)) }
        var fitted = fitLogoSize(imageSize: size, maxWidth: capWidth, maxHeight: capHeight)
        if fitted.height < 52 && 52 * ratio <= capWidth {
            let minimumHeight = min(capHeight, 52)
            fitted = CGSize(width: minimumHeight * ratio, height: minimumHeight)
        }
        logoWidthConstraint.constant = fitted.width
        logoHeightConstraint.constant = fitted.height
        lastLogoLayoutSize = CGSize(width: view.bounds.width, height: heroSpaceHeight.constant)
    }

    var summaryLinkColor: UIColor {
        theme.dark
            ? UIColor(red: 96/255, green: 165/255, blue: 250/255, alpha: 1)
            : UIColor(red: 37/255, green: 99/255, blue: 235/255, alpha: 1)
    }

    func updateSummaryText() {
        let text = detail.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            summary.attributedText = nil
            summary.text = nil
            summaryShowsMore = false
            summaryMeasuredWidth = 0
            return
        }
        let font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 14))
        let ink = UIColor(theme.ink)
        let linkColor = summaryLinkColor
        if summaryExpanded {
            summary.numberOfLines = 0
            let composed = NSMutableAttributedString(string: text + " ", attributes: [.font: font, .foregroundColor: ink])
            composed.append(NSAttributedString(string: "收起", attributes: [.font: font, .foregroundColor: linkColor]))
            summary.attributedText = composed
            summaryShowsMore = true
            return
        }
        summary.numberOfLines = 3
        let width = summary.bounds.width > 0 ? summary.bounds.width : view.safeAreaLayoutGuide.layoutFrame.width - 32
        guard width > 0 else {
            summary.attributedText = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: ink])
            summaryShowsMore = false
            summaryMeasuredWidth = 0
            return
        }
        summaryMeasuredWidth = width
        guard let prefix = truncatedSummaryPrefix(text: text, font: font, width: width) else {
            summary.attributedText = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: ink])
            summaryShowsMore = false
            return
        }
        let composed = NSMutableAttributedString(
            string: prefix + "… ",
            attributes: [.font: font, .foregroundColor: ink]
        )
        composed.append(NSAttributedString(
            string: "更多",
            attributes: [.font: font, .foregroundColor: linkColor]
        ))
        summary.attributedText = composed
        summaryShowsMore = true
    }

    func summaryLineRanges(text: String, font: UIFont, width: CGFloat) -> [NSRange] {
        let storage = NSTextStorage(string: text, attributes: [.font: font])
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.lineBreakMode = .byWordWrapping
        container.maximumNumberOfLines = 0
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        layout.ensureLayout(for: container)
        var ranges: [NSRange] = []
        var glyphIndex = 0
        while glyphIndex < layout.numberOfGlyphs {
            var lineRange = NSRange()
            layout.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: &lineRange)
            guard lineRange.length > 0 else { break }
            ranges.append(layout.characterRange(forGlyphRange: lineRange, actualGlyphRange: nil))
            glyphIndex = NSMaxRange(lineRange)
        }
        return ranges
    }

    /// Returns the prefix that keeps `"… 更多"` inline at the end of the third line,
    /// or nil when the full text already fits in three lines.
    func truncatedSummaryPrefix(text: String, font: UIFont, width: CGFloat) -> String? {
        let measure = max(1, width - 1)
        let lines = summaryLineRanges(text: text, font: font, width: measure)
        guard lines.count > 3 else { return nil }
        let ns = text as NSString
        let lineEnd = min(ns.length, NSMaxRange(lines[2]))
        var cut = lineEnd
        while cut > 0 {
            let prefix = ns.substring(to: cut).trimmingCharacters(in: .whitespacesAndNewlines)
            if summaryLineRanges(text: prefix + "… 更多", font: font, width: measure).count <= 3 {
                return prefix
            }
            let next = ns.rangeOfComposedCharacterSequence(at: cut - 1).location
            guard next < cut else { break }
            cut = next
        }
        return ""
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



    func toggleFavorite() {
        guard !togglingFavorite else { return }
        togglingFavorite = true
        let library = self.library, item = detail.item
        Task { [weak self] in
            defer { self?.togglingFavorite = false }
            do { try await library.toggle(item) }
            catch { self?.enqueueError(error.localizedDescription) }
            self?.renderFavorite()
        }
    }

    func renderFavorite() {
        let saved = library.contains(detail.item)
        let image = PageIcon.image(.heart, filled: saved, size: 20)
        favorite.setImage(image, for: .normal)
        favorite.setFavorited(saved)
        favorite.applyTheme(theme)
        favorite.accessibilityLabel = saved ? "已收藏" : "收藏"
        favorite.accessibilityTraits = saved ? [.button, .selected] : .button
    }

    public override func applyTheme() {
        super.applyTheme()
        guard isViewLoaded else { return }
        DebugUIMetrics.shared.increment("film.detail.applyTheme")
        logo.layer.shadowOpacity = theme.dark ? 0.28 : 0.52
        titleLabel.textColor = UIColor(theme.ink)
        metadata.textColor = UIColor(theme.ink)
        dateLabel.textColor = UIColor(theme.muted)
        summary.textColor = UIColor(theme.ink)
        play.configuration?.baseBackgroundColor = UIColor(theme.accent)
        play.configuration?.baseForegroundColor = UIColor(theme.onAccent)
        seasonButton.configuration?.baseForegroundColor = UIColor(seasonButton.isUserInteractionEnabled ? theme.accent : theme.ink)
        shortVideoButton.configuration?.baseBackgroundColor = UIColor(theme.accent)
        shortVideoButton.configuration?.baseForegroundColor = UIColor(theme.onAccent)
        loadMoreEpisodes.tintColor = UIColor(theme.accent)
        episodeMore.tintColor = UIColor(theme.ink)
        episodeRangeButton.tintColor = UIColor(rangesExpanded ? theme.accent : theme.ink)
        episodeLoadingIndicator.color = UIColor(theme.muted)
        episodeRangeBar.applyTheme(theme)
        for label in sectionTitles { label.textColor = UIColor(theme.ink) }
        episodeCollection.applyTheme(theme)
        castRail.applyTheme(theme)
        similarRail.applyTheme(theme)
        renderFavorite()
        favorite.applyTheme(theme)
        more.tintColor = usesLightChrome ? .white : UIColor(theme.ink)
        updateMoreBackdrop(overHero: usesLightChrome)
        updateSummaryText()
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
        let posterHeight = min(340, width * 0.59) + view.safeAreaInsets.top + 150
        heroPosterHeight = posterHeight
        let minSpace = view.safeAreaInsets.top + PageLayoutMetrics.navigation + 16
        let spaceHeight = max(minSpace, posterHeight)
        if heroSpaceHeight.constant != spaceHeight { heroSpaceHeight.constant = spaceHeight }
        let guardHeight = view.safeAreaInsets.top + PageLayoutMetrics.navigation + 12
        if titleOverlayTopGuard.constant != guardHeight { titleOverlayTopGuard.constant = guardHeight }
        let logoSize = CGSize(width: view.bounds.width, height: heroSpaceHeight.constant)
        if logoNaturalSize != nil && logoSize != lastLogoLayoutSize { updateLogoLayout() }
        let metadataFont = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 15, weight: .regular))
        let dateFont = UIFontMetrics(forTextStyle: .footnote).scaledFont(for: .systemFont(ofSize: 14, weight: .regular))
        let summaryFont = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 14, weight: .regular))
        let typographyChanged = metadata.font.pointSize != metadataFont.pointSize || dateLabel.font.pointSize != dateFont.pointSize || summary.font.pointSize != summaryFont.pointSize
        if metadata.font.pointSize != metadataFont.pointSize { metadata.font = metadataFont }
        if dateLabel.font.pointSize != dateFont.pointSize { dateLabel.font = dateFont }
        if summary.font.pointSize != summaryFont.pointSize { summary.font = summaryFont }
        headerFactsHeightConstraint.constant = ceil(metadata.font.lineHeight) + 4 + ceil(dateLabel.font.lineHeight)
        if typographyChanged {
            let collapsedHeight = ceil(summary.font.lineHeight * 3)
            summaryCollapsedHeightConstraint.constant = collapsedHeight
            summaryMinHeightConstraint.constant = collapsedHeight
            updateSummaryText()
        }
        updateScrollInsets()
        heroScrim.frame = CGRect(x: 0, y: 0, width: view.bounds.width,
                                 height: view.safeAreaInsets.top + PageLayoutMetrics.navigation + 24)
        episodeCollection.updateViewportWidth(width)
        similarRail.updateViewportWidth(width)
        let summaryWidth = summary.bounds.width
        if !summaryExpanded, summaryWidth > 0, abs(summaryWidth - summaryMeasuredWidth) > 0.5 {
            updateSummaryText()
        }
        applyPendingActiveEpisodeScroll()
        updateHero()
    }

    func updateScrollInsets() {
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



    @discardableResult
    func addHeading(_ title: String) -> UIView {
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

    var episodePosterFallbackCandidates: [URL] {
        ([resolvedHeroURL, detail.backdropURL, detail.item.largePosterURL, detail.item.posterURL].compactMap { $0 }
            + detail.item.posterFallbackURLs).reduce(into: [URL]()) { if !$0.contains($1) { $0.append($1) } }
    }

    func showEpisodeList(animated: Bool = true) {
        guard let model else { return }
        let page = FilmEpisodeListViewController(
            model: model,
            images: images,
            themeProvider: themeProvider,
            resolvedPosterURL: resolvedHeroURL,
            posterFallbackCandidates: episodePosterFallbackCandidates
        )
        page.onPresentPlayback = onPresentPlayback
        navigationController?.pushViewController(page, animated: animated)
    }

    func showSourcePicker() {
        guard let model else { return }
        presentPageModal(FilmSourcePickerDialogController(model: model, themeProvider: themeProvider))
    }

    var isDirectoryLoading: Bool {
        guard let model, model.activeDirectoryErrorMessage == nil else { return false }
        guard let snapshot = effectivePresentation else { return true }
        if snapshot.noSources && snapshot.sourcesPending { return true }
        guard !terminalNoSources else { return false }
        if !snapshot.directory.items.isEmpty || cachedPresentation != nil { return false }
        return snapshot.entryResolution == "loading" || snapshot.directory.loading
    }

    func scheduleRenderPlayback() {
        guard !playbackRenderScheduled else { return }
        playbackRenderScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.playbackRenderScheduled = false
            guard self.isViewLoaded, self.isPageVisible else { return }
            self.renderPlayback()
        }
    }

    func seedCachedPresentationIfAvailable() {
        guard let model, let entry = model.media.detailPresentationCache.lookup(for: originalDetail.item) else { return }
        cachedPresentation = entry.snapshot
        resolvedHeroURL = entry.resolvedHeroURL
        seededFromCache = true
        detail = FilmPlaybackPresentation.detail(entry.snapshot, original: originalDetail)
        renderMetadata()
        renderRelated()
    }

    func renderPlayback() {
        guard isViewLoaded, let model else { return }
        DebugUIMetrics.shared.increment("film.detail.renderPlayback")
        let liveSnapshot = model.presentation
        let snapshot = effectivePresentation
        let canStart = model.canStartPlayback
        let pendingSources = snapshot?.sourcesPending == true || model.snapshot?.sourcesPending == true
        let noVideo = (model.directoryHasNoVideoSource || noSources) && !pendingSources
        let loading = isDirectoryLoading
        let playTitle: String
        if loading { playTitle = "加载中" }
        else if noVideo { playTitle = "暂无可用视频源" }
        else if let history = snapshot?.player.history, !history.ended,
                let item = effectiveActiveDisplayItem, history.matches(item) {
            let seconds = Int(history.position)
            playTitle = String(format: "继续 %02d:%02d", seconds / 60, seconds % 60)
        } else { playTitle = "播放" }
        play.isEnabled = !loading && !noVideo && (canStart || cachedPresentation != nil)
        shortVideoButton.isEnabled = play.isEnabled
        shortVideoTrailingConstraint.isActive = true
        play.configuration?.showsActivityIndicator = loading
        play.configuration?.title = playTitle
        play.accessibilityLabel = playTitle
        presentPlaybackError()
        if (model.actionError != nil || model.observationError != nil || terminalNoSources) {
            cachedPresentation = nil
            pendingCachedPlayShortVideo = nil
            model.media.detailPresentationCache.invalidate(for: originalDetail.item)
        }
        if let liveSnapshot, liveSnapshot.entryResolution != "loading", !liveSnapshot.directory.loading,
           liveSnapshot.directory.error == nil, !liveSnapshot.noSources,
           (!liveSnapshot.directory.items.isEmpty || !liveSnapshot.work.summary.isEmpty) {
            model.media.detailPresentationCache.store(snapshot: liveSnapshot, for: originalDetail.item, resolvedHeroURL: resolvedHeroURL)
            cachedPresentation = nil
        }
        if model.canStartPlayback, let pending = pendingCachedPlayShortVideo {
            pendingCachedPlayShortVideo = nil
            if pending { model.enterShortVideoAndPlay() } else { model.playSelection() }
            onPresentPlayback?()
        }

        if let snapshot {
            let isFirstSnapshot = displayedSnapshot == nil
            let metadataChanged = isFirstSnapshot || displayedSnapshot?.work != snapshot.work
            displayedSnapshot = snapshot
            var loadedHero = false
            if metadataChanged {
                let next = FilmPlaybackPresentation.detail(snapshot, original: originalDetail)
                let relatedChanged = detail.cast != next.cast || detail.similarItems != next.similarItems
                if detail != next {
                    detail = next
                    renderMetadata()
                    loadedHero = true
                }
                if relatedChanged { renderRelated() }
            }
            if isFirstSnapshot && !loadedHero {
                loadHeroCandidates()
            }
            renderHeaderFacts()
            if metadataChanged, let image = poster.image {
                updateHeroPortraitState(for: image)
                view.setNeedsLayout()
            }
        } else {
            displayedSnapshot = nil
            if (model.actionError != nil || model.observationError != nil),
               poster.image == nil,
               currentHeroURL == nil {
                loadHeroCandidates()
            }
        }
        renderEpisodes()
        more.isEnabled = hasMoreMenuActions
    }

    var hasMoreMenuActions: Bool {
        guard model != nil else { return false }
        if !terminalNoSources { return true }
        guard let snapshot = model?.presentation else { return false }
        if !snapshot.directory.rawItems.isEmpty, snapshot.directory.error == nil { return true }
        return snapshot.directory.canTogglePreview || snapshot.directory.previewEpisodes
    }

    func buildMoreMenu() -> PageMenu? {
        guard let model else { return nil }
        var items: [PageMenuItem] = []
        if !terminalNoSources {
            items.append(PageMenuItem(title: "切换站点数据源", accessibilityIdentifier: "film.detail.sources") { [weak self] in
                self?.showSourcePicker()
            })
        }
        if let snapshot = model.presentation, !snapshot.directory.rawItems.isEmpty, snapshot.directory.error == nil {
            items.append(PageMenuItem(title: "查看原始列表", accessibilityIdentifier: "film.detail.directory") { [weak self] in
                self?.showDirectory(animated: true)
            })
        }
        if !terminalNoSources {
            items.append(PageMenuItem(title: "刷新目录", accessibilityIdentifier: "film.detail.refresh") { [weak model] in
                model?.command("browse.refresh")
            })
        }
        if let snapshot = model.presentation,
           snapshot.directory.canTogglePreview || snapshot.directory.previewEpisodes {
            items.append(PageMenuItem(title: "点映", isSelected: snapshot.directory.previewEpisodes,
                                      accessibilityIdentifier: "film.detail.preview") { [weak model] in
                guard let model, let current = model.presentation else { return }
                model.command("preview", parameters: ["enabled": .bool(!current.directory.previewEpisodes)])
            })
        }
        return items.isEmpty ? nil : PageMenu(items: items)
    }

















    func presentLibraryError() {
        syncErrorSource(
            "library",
            message: library.loadError?.localizedDescription,
            token: library.loadError.map { AnyHashable(String(describing: $0)) }
        )
    }

    func presentPlaybackError() {
        guard let model, let message = model.activeDirectoryErrorMessage else {
            syncErrorSource("film.detail.directory", message: nil)
            return
        }
        syncErrorSource("film.detail.directory", message: message, token: AnyHashable(message))
    }
}
#endif
