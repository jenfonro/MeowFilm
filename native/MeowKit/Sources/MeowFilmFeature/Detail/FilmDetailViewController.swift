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
    private var summaryContainer: UIView?
    private var dateContainer: UIView?
    let play = UIButton(type: .system)
    private let favorite = UIButton(type: .custom)
    private var togglingFavorite = false
    let seasonButton = UIButton(type: .system)
    private let seasonSpacer = UIView()
    private lazy var seasonRow = UIStackView(arrangedSubviews: [seasonButton, seasonSpacer, episodeMore])
    private var seasonRowContainer: UIView?
    let episodeState = UILabel()
    var episodeStateContainer = UIView()
    private let episodeLoadingSlot = UIView()
    private let episodeLoadingIndicator = UIActivityIndicatorView(style: .medium)
    private var episodeLoadingHeight: NSLayoutConstraint!
    private var noSources: Bool { model?.presentation?.noSources == true || model?.snapshot?.noSources == true }
    var displayedSnapshot: FilmPlaybackSnapshot?
    private var playbackActivationRequested = false
    private let presentationOwner = UUID()
    private var summaryExpanded = false
    private(set) lazy var episodeCollection = FilmEpisodeCollectionView(images: images, theme: theme)
    private(set) lazy var castRail = FilmCastRailView(images: images, theme: theme)
    private(set) lazy var similarRail = FilmRelatedRailView(images: images, theme: theme)
    private var castHeadingContainer: UIView?
    private var similarHeadingContainer: UIView?
    private var heroSpaceHeight: NSLayoutConstraint!
    var episodeDirectory: EpisodeDirectoryKey?
    var episodeOffsets: [EpisodeDirectoryKey: CGPoint] = [:]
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
        more.setPageMenu { [weak self] in self?.buildMoreMenu() }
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
        play.isEnabled = false
        play.heightAnchor.constraint(equalToConstant: 48).isActive = true
        play.addAction(UIAction { [weak self] _ in self?.playSelection() }, for: .touchUpInside)
        let playContainer = inset(play, horizontal: 44)
        content.addArrangedSubview(playContainer)
        content.setCustomSpacing(14, after: playContainer)

        favorite.accessibilityIdentifier = "film.detail.favorite"
        favorite.layer.cornerRadius = 22
        favorite.layer.borderWidth = 0.5
        favorite.clipsToBounds = true
        favorite.imageView?.contentMode = .scaleAspectFit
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
            favorite.widthAnchor.constraint(equalToConstant: 44),
            favorite.heightAnchor.constraint(equalToConstant: 44),
        ])
        content.addArrangedSubview(favoriteContainer)
        content.setCustomSpacing(16, after: favoriteContainer)

        summary.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 14))
        summary.numberOfLines = summaryExpanded ? 0 : 3
        summary.accessibilityIdentifier = "film.detail.summary"
        summary.isUserInteractionEnabled = true
        summary.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(summaryTapped)))
        let container = inset(summary)
        container.isHidden = detail.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        summaryContainer = container
        content.addArrangedSubview(container)
        content.setCustomSpacing(20, after: container)
    }

    @objc private func summaryTapped() {
        summaryExpanded.toggle()
        summary.numberOfLines = summaryExpanded ? 0 : 3
        summary.accessibilityValue = summaryExpanded ? "已展开" : "已收起"
    }

    private func configureSections() {
        seasonButton.contentHorizontalAlignment = .leading
        seasonButton.accessibilityIdentifier = "film.detail.season"
        seasonButton.heightAnchor.constraint(equalToConstant: 44).isActive = true
        seasonButton.setContentHuggingPriority(.required, for: .horizontal)
        seasonRow.axis = .horizontal
        seasonRow.alignment = .center
        seasonRow.spacing = 8
        seasonSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        seasonSpacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        episodeMore.accessibilityIdentifier = "film.detail.episodes-more"
        episodeMore.addAction(UIAction { [weak self] _ in self?.showEpisodeList() }, for: .touchUpInside)
        let rowContainer = inset(seasonRow)
        rowContainer.isHidden = true
        seasonRowContainer = rowContainer
        content.addArrangedSubview(rowContainer)
        content.setCustomSpacing(6, after: rowContainer)

        episodeLoadingIndicator.hidesWhenStopped = true
        episodeLoadingIndicator.translatesAutoresizingMaskIntoConstraints = false
        episodeLoadingSlot.addSubview(episodeLoadingIndicator)
        NSLayoutConstraint.activate([
            episodeLoadingIndicator.centerXAnchor.constraint(equalTo: episodeLoadingSlot.centerXAnchor),
            episodeLoadingIndicator.centerYAnchor.constraint(equalTo: episodeLoadingSlot.centerYAnchor),
        ])
        episodeLoadingHeight = episodeLoadingSlot.heightAnchor.constraint(equalToConstant: 0)
        episodeLoadingHeight.isActive = true
        episodeLoadingSlot.isHidden = true
        content.addArrangedSubview(episodeLoadingSlot)
        content.setCustomSpacing(6, after: episodeLoadingSlot)

        episodeState.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 14))
        episodeState.textAlignment = .center
        episodeState.numberOfLines = 0
        episodeState.accessibilityIdentifier = "film.detail.episodes-state"
        episodeStateContainer = inset(episodeState)
        episodeStateContainer.isHidden = true
        content.addArrangedSubview(episodeStateContainer)
        content.setCustomSpacing(6, after: episodeStateContainer)

        episodeCollection.isHidden = true
        episodeCollection.onNearEnd = { [weak self] in
            guard let snapshot = self?.model?.presentation else { return }
            guard snapshot.directory.canLoadMore, !snapshot.directory.loadingMore else { return }
            self?.model?.command("episodes.more")
        }
        content.addArrangedSubview(episodeCollection)
        content.setCustomSpacing(26, after: episodeCollection)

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
        var facts: [String] = []
        if let count = detail.seasonCount, count > 0 {
            facts.append("共\u{00A0}\(count)\u{00A0}季" + (detail.episodeCount.map { "\u{00A0}\($0)\u{00A0}集" } ?? ""))
        } else if let count = detail.episodeCount, count > 0 { facts.append("共\u{00A0}\(count)\u{00A0}集") }
        if facts.isEmpty, !detail.item.subtitle.isEmpty {
            let hasReleaseDate = !(detail.releaseDate ?? "").isEmpty
            if detail.item.subtitle != "聚合" || hasReleaseDate {
                facts.append(detail.item.subtitle)
            }
        }
        if !detail.item.score.isEmpty { facts.append("评\u{2060}分\u{00A0}\(detail.item.score)") }
        metadata.text = facts.joined(separator: " · "); metadata.isHidden = facts.isEmpty
        metadata.superview?.isHidden = facts.isEmpty
        dateLabel.text = detail.releaseDate; dateLabel.isHidden = detail.releaseDate?.isEmpty != false
        dateContainer?.isHidden = dateLabel.isHidden

        let summaryText = detail.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        summary.text = summaryText
        summary.numberOfLines = summaryExpanded ? 0 : 3
        summaryContainer?.isHidden = summaryText.isEmpty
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
        let symbol = saved ? "heart.fill" : "heart"
        let configuration = UIImage.SymbolConfiguration(pointSize: 20, weight: .regular)
        let image = UIImage(systemName: symbol, withConfiguration: configuration)?.withRenderingMode(.alwaysTemplate)
        favorite.setImage(image, for: .normal)
        favorite.tintColor = UIColor(saved ? theme.accent : theme.muted)
        favorite.backgroundColor = UIColor(theme.chip)
        favorite.layer.borderColor = UIColor(theme.border).cgColor
        favorite.accessibilityLabel = saved ? "已收藏" : "收藏"
        favorite.accessibilityTraits = saved ? [.button, .selected] : .button
    }

    public override func applyTheme() {
        super.applyTheme()
        guard isViewLoaded else { return }
        DebugUIMetrics.shared.increment("film.detail.applyTheme")
        titleLabel.textColor = UIColor(theme.ink)
        metadata.textColor = UIColor(theme.ink)
        dateLabel.textColor = UIColor(theme.muted)
        summary.textColor = UIColor(theme.ink)
        play.configuration?.baseBackgroundColor = UIColor(theme.accent)
        play.configuration?.baseForegroundColor = UIColor(theme.onAccent)
        seasonButton.configuration?.baseForegroundColor = UIColor(seasonButton.isUserInteractionEnabled ? theme.accent : theme.ink)
        episodeState.textColor = UIColor(theme.muted)
        episodeLoadingIndicator.color = UIColor(theme.muted)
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

    func showEpisodeList(animated: Bool = true) {
        guard let model else { return }
        let page = FilmEpisodeListViewController(
            model: model,
            images: images,
            themeProvider: themeProvider,
            onPresentPlayback: onPresentPlayback
        )
        navigationController?.pushViewController(page, animated: animated)
    }

    func showSourcePicker() {
        guard let model else { return }
        presentPageModal(FilmSourcePickerDialogController(model: model, themeProvider: themeProvider))
    }

    func renderPlayback() {
        guard isViewLoaded, let model else { return }
        DebugUIMetrics.shared.increment("film.detail.renderPlayback")
        let snapshot = model.presentation
        let canStart = model.canStartPlayback
        let waitingForDirectory = snapshot == nil ||
            (snapshot?.directory.loading == true && snapshot?.directory.items.isEmpty == true)
        let playTitle: String
        if noSources { playTitle = "暂无可用视频源" }
        else if !canStart && waitingForDirectory { playTitle = "加载中" }
        else if model.snapshot?.current != nil { playTitle = "继续播放" }
        else { playTitle = "播放" }
        play.isEnabled = canStart
        play.configuration?.title = playTitle
        play.accessibilityLabel = playTitle
        presentPlaybackError()

        if let snapshot {
            let metadataChanged = displayedSnapshot == nil || displayedSnapshot?.work != snapshot.work
            if metadataChanged {
                let next = FilmPlaybackPresentation.detail(snapshot, original: originalDetail)
                let relatedChanged = detail.cast != next.cast || detail.similarItems != next.similarItems
                if detail != next { detail = next; renderMetadata() }
                if relatedChanged { renderRelated() }
            }
            displayedSnapshot = snapshot
        } else {
            displayedSnapshot = nil
        }
        renderEpisodes()
        more.isEnabled = hasMoreMenuActions
    }

    private var hasMoreMenuActions: Bool {
        guard model != nil else { return false }
        if !noSources { return true }
        guard let snapshot = model?.presentation else { return false }
        if !snapshot.directory.rawItems.isEmpty, snapshot.directory.error == nil { return true }
        return snapshot.directory.canTogglePreview || snapshot.directory.previewEpisodes
    }

    private func buildMoreMenu() -> PageMenu? {
        guard let model else { return nil }
        var items: [PageMenuItem] = []
        if !noSources {
            items.append(PageMenuItem(title: "切换站点数据源", accessibilityIdentifier: "film.detail.sources") { [weak self] in
                self?.showSourcePicker()
            })
        }
        if let snapshot = model.presentation, !snapshot.directory.rawItems.isEmpty, snapshot.directory.error == nil {
            items.append(PageMenuItem(title: "查看原始列表", accessibilityIdentifier: "film.detail.directory") { [weak self] in
                self?.showDirectory(animated: true)
            })
        }
        if !noSources {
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

    private func renderEpisodes() {
        let snapshot = model?.presentation
        let items = snapshot?.directory.items ?? []
        let loading = model != nil && !noSources &&
            (snapshot.map { $0.directory.loading && $0.directory.items.isEmpty } ?? true)
        episodeLoadingSlot.isHidden = !loading
        episodeLoadingHeight.constant = loading ? 120 : 0
        if loading { episodeLoadingIndicator.startAnimating() } else { episodeLoadingIndicator.stopAnimating() }

        let seasons = snapshot?.directory.seasons ?? []
        let hideSeasonRow = seasons.isEmpty && items.isEmpty
        seasonRow.isHidden = hideSeasonRow
        seasonRowContainer?.isHidden = hideSeasonRow
        seasonButton.isHidden = seasons.isEmpty
        episodeMore.isHidden = items.isEmpty
        renderSeason(snapshot)

        guard !loading, !noSources, let snapshot else {
            episodeCollection.isHidden = true
            clearEpisodeCollection()
            episodeState.text = nil
            episodeState.isHidden = true
            episodeStateContainer.isHidden = true
            return
        }
        guard !items.isEmpty else {
            episodeCollection.isHidden = true
            clearEpisodeCollection()
            let message: String?
            if let error = snapshot.directory.error {
                message = FilmPlaybackError(code: error).localizedDescription
            } else if snapshot.work.kind == .movie {
                message = nil
            } else {
                message = "暂无集数"
            }
            episodeState.text = message
            episodeState.isHidden = message == nil
            episodeStateContainer.isHidden = message == nil
            return
        }
        episodeState.text = nil
        episodeState.isHidden = true
        episodeStateContainer.isHidden = true
        episodeCollection.isHidden = false
        applyEpisodeItems(items, snapshot: snapshot)
    }

    private func clearEpisodeCollection() {
        guard !episodeCollection.currentItems.isEmpty || episodeDirectory != nil else { return }
        if let previous = episodeDirectory { episodeOffsets[previous] = episodeCollection.contentOffset }
        let width = max(240, view.safeAreaLayoutGuide.layoutFrame.width)
        episodeCollection.apply(items: [], viewportWidth: width, theme: theme)
        episodeDirectory = nil
    }

    private func renderSeason(_ snapshot: FilmPlaybackSnapshot?) {
        let seasons = snapshot?.directory.seasons ?? []
        guard !seasons.isEmpty else {
            seasonButton.setPageMenu(nil)
            return
        }
        let selected = snapshot?.directory.selectedSeason
        let current = seasons.first(where: { $0.season == selected }) ?? seasons.first
        let selectable = seasons.count > 1
        var configuration = UIButton.Configuration.plain()
        configuration.title = current?.label ?? ""
        configuration.titleAlignment = .leading
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0)
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
            var attributes = $0
            attributes.font = .systemFont(ofSize: 21)
            return attributes
        }
        if selectable {
            configuration.image = UIImage(systemName: "chevron.up.chevron.down",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .regular))
            configuration.imagePlacement = .trailing
            configuration.imagePadding = 4
        }
        configuration.baseForegroundColor = UIColor(selectable ? theme.accent : theme.ink)
        seasonButton.configuration = configuration
        seasonButton.isUserInteractionEnabled = selectable
        seasonButton.accessibilityTraits = selectable ? [.header, .button] : .header
        if selectable {
            let choices = seasons.map { option in
                PageMenuItem(title: option.label, isSelected: option.season == selected,
                             accessibilityIdentifier: "film.detail.season.\(option.id)") { [weak model] in
                    if let season = option.season {
                        model?.command("browse.season", parameters: ["season": .number(Double(season))])
                    }
                }
            }
            seasonButton.setPageMenu(PageMenu(title: "选择季度", items: choices))
        } else {
            seasonButton.setPageMenu(nil)
        }
    }

    private func applyEpisodeItems(_ items: [FilmDirectoryItem], snapshot: FilmPlaybackSnapshot) {
        let key = EpisodeDirectoryKey(
            source: snapshot.sourceMenu.selectedID,
            line: snapshot.lineMenu.selectedID,
            season: snapshot.directory.selectedSeason
        )
        let available = model?.canSelectFromPresentation == true
        let fallbackArt = detail.item.posterURL ?? detail.item.largePosterURL
        var rows: [FilmEpisodeListItem] = []
        rows.reserveCapacity(items.count)
        for row in items {
            let episode = FilmPlaybackPresentation.episode(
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
            rows.append(FilmEpisodeListItem(
                id: itemID,
                episode: episode,
                accessibilityID: "film.item.\(itemID)",
                enabled: available && handler != nil,
                isActive: row.active,
                onSelect: handler
            ))
        }
        let width = max(240, view.safeAreaLayoutGuide.layoutFrame.width)
        if episodeDirectory != key {
            if let previous = episodeDirectory { episodeOffsets[previous] = episodeCollection.contentOffset }
            episodeCollection.apply(items: rows, viewportWidth: width, theme: theme)
            episodeCollection.setContentOffset(episodeOffsets[key] ?? .zero, animated: false)
            episodeDirectory = key
        } else {
            episodeCollection.apply(items: rows, viewportWidth: width, theme: theme)
        }
    }

    func playSelection() {
        guard let model, model.canStartPlayback else { return }
        model.activatePlayback()
        onPresentPlayback?()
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
