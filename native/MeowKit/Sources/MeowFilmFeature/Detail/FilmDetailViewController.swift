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
    private var retryableHeroURL: URL?
    private var heroUnavailable = false
    private var hasLoadedHeroCandidates = false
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
    private let shortVideoButton = UIButton(type: .system)
    private let favorite = UIButton(type: .custom)
    private var togglingFavorite = false
    let seasonButton = UIButton(type: .system)
    private let seasonLeadingHost = UIView()
    private let episodeRangeClip = UIView()
    private var rangeWidth: NSLayoutConstraint!
    private var rangesExpanded = false
    private let episodeRangeButton = PageHeaderButton(image: PageIcon.image(.episodes, size: 18), accessibilityLabel: "集数范围")
    private lazy var episodeActions = UIStackView(arrangedSubviews: [episodeRangeButton, episodeMore])
    private lazy var seasonRow = UIStackView(arrangedSubviews: [seasonLeadingHost, episodeActions])
    private var seasonRowContainer: UIView?
    private let episodeRangeBar = FilmEpisodeRangeBarView(accessibilityPrefix: "film.detail.episode-range",
                                                         horizontalInset: 0, managesVisibility: false)
    private let episodeLoadingSlot = UIView()
    private let episodeLoadingIndicator = UIActivityIndicatorView(style: .medium)
    private var episodeLoadingHeight: NSLayoutConstraint!
    private var noSources: Bool { model?.presentation?.noSources == true || model?.snapshot?.noSources == true }
    var displayedSnapshot: FilmPlaybackSnapshot?
    private var playbackActivationRequested = false
    private let presentationOwner = UUID()
    private var summaryExpanded = false
    private var summaryMeasuredWidth: CGFloat = 0
    private var summaryShowsMore = false
    private struct ActiveEpisodeScroll: Equatable {
        let directory: EpisodeDirectoryKey
        let itemID: String?
    }
    private var lastActiveEpisodeScroll: ActiveEpisodeScroll?
    private var animateEpisodeScroll = false
    private var pendingActiveEpisodeScroll: ActiveEpisodeScroll?
    private(set) lazy var episodeCollection = FilmEpisodeCollectionView(images: images, theme: theme)
    private(set) lazy var castRail = FilmCastRailView(images: images, theme: theme)
    private(set) lazy var similarRail = FilmRelatedRailView(images: images, theme: theme)
    private var castHeadingContainer: UIView?
    private var similarHeadingContainer: UIView?
    private var heroSpaceHeight: NSLayoutConstraint!
    private var heroPosterHeight: CGFloat = 240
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
        heroMask.locations = [0, 0.55, 1]
        heroClip.clipsToBounds = true
        heroClip.layer.mask = heroMask
        poster.layer.cornerRadius = 0
        poster.crossfadesOnImageChange = true
        poster.accessibilityIdentifier = "film.detail.hero"
        poster.backgroundColor = .clear
        poster.onImage = { [weak self] _, _ in
            guard let self else { return }
            self.heroUnavailable = false
            self.retryableHeroURL = nil
            self.view.setNeedsLayout()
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
                switch (lhs, rhs) { case (nil, nil): true; case (let lhs?, let rhs?): lhs.hasSamePresentation(as: rhs); default: false }
            }).eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderPlayback() }
            observeDistinct(model.$presentation.removeDuplicates(by: { lhs, rhs in
                switch (lhs, rhs) { case (nil, nil): true; case (let lhs?, let rhs?): lhs.hasSamePresentation(as: rhs); default: false }
            }).eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderPlayback() }
            observeDistinct(model.$opening.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderPlayback() }
            observeDistinct(model.$presentationStatus.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderPlayback() }
            observeDistinct(model.$observationError.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderPlayback() }
            observeDistinct(model.$actionError.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderPlayback() }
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

    public override func pageDidBecomeInactive() {}

    private func resumeVisibleArtworks() {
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
        logo.decodeMaxPixelSize = 960
        logo.contentMode = .scaleAspectFit
        logo.accessibilityIdentifier = "film.detail.logo"
        logo.backgroundColor = .clear
        logo.layer.cornerRadius = 0
        logo.clipsToBounds = false
        logo.layer.shadowColor = UIColor.black.cgColor
        logo.layer.shadowRadius = 6
        logo.layer.shadowOffset = CGSize(width: 0, height: 2)
        logoHeight = logo.heightAnchor.constraint(equalToConstant: 72)
        logoHeight.isActive = true
        logoContainer = inset(logo, horizontal: 56)
        logoContainer.clipsToBounds = false
        logoContainer.isHidden = true
        content.insertArrangedSubview(logoContainer, at: 1)
        content.setCustomSpacing(14, after: logoContainer)
        logo.onImage = { [weak self] _, _ in self?.setLogoVisible(true) }
        metadata.font = .systemFont(ofSize: 15)
        metadata.numberOfLines = 2
        metadata.textAlignment = .center
        content.addArrangedSubview(inset(metadata, horizontal: 24))
        renderMetadata()
        content.setCustomSpacing(10, after: content.arrangedSubviews.last!)
        dateLabel.font = .systemFont(ofSize: 14)
        dateLabel.textAlignment = .center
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
            guard let self, let model, model.canStartPlayback else { return }
            model.enterShortVideoAndPlay()
            onPresentPlayback?()
        }, for: .touchUpInside)
        let actions = UIStackView(arrangedSubviews: [play, shortVideoButton])
        actions.spacing = 8
        actions.translatesAutoresizingMaskIntoConstraints = false
        let playContainer = UIView()
        playContainer.addSubview(actions)
        let preferred = play.widthAnchor.constraint(equalToConstant: 228)
        preferred.priority = UILayoutPriority(999)
        let shortWidth = shortVideoButton.widthAnchor.constraint(equalToConstant: 44)
        shortWidth.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            actions.centerXAnchor.constraint(equalTo: playContainer.safeAreaLayoutGuide.centerXAnchor),
            actions.topAnchor.constraint(equalTo: playContainer.topAnchor),
            actions.bottomAnchor.constraint(equalTo: playContainer.bottomAnchor),
            actions.heightAnchor.constraint(equalToConstant: 44),
            shortWidth,
            preferred, play.widthAnchor.constraint(lessThanOrEqualTo: playContainer.safeAreaLayoutGuide.widthAnchor, constant: -112),
        ])
        content.addArrangedSubview(playContainer)
        content.setCustomSpacing(14, after: playContainer)

        favorite.accessibilityIdentifier = "film.detail.favorite"
        favorite.backgroundColor = .clear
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
        summary.lineBreakMode = .byWordWrapping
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
        guard summaryExpanded || summaryShowsMore else { return }
        summaryExpanded.toggle()
        summary.accessibilityValue = summaryExpanded ? "已展开" : "已收起"
        updateSummaryText()
    }

    private func configureSections() {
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
        rangeWidth = episodeRangeClip.widthAnchor.constraint(equalToConstant: 0)
        rangeWidth.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            seasonLeadingHost.heightAnchor.constraint(equalToConstant: 44),
            seasonButton.leadingAnchor.constraint(equalTo: seasonLeadingHost.leadingAnchor),
            seasonButton.centerYAnchor.constraint(equalTo: seasonLeadingHost.centerYAnchor),
            episodeRangeClip.trailingAnchor.constraint(equalTo: seasonLeadingHost.trailingAnchor),
            episodeRangeClip.centerYAnchor.constraint(equalTo: seasonLeadingHost.centerYAnchor),
            episodeRangeClip.heightAnchor.constraint(equalToConstant: 28),
            episodeRangeClip.widthAnchor.constraint(lessThanOrEqualTo: seasonLeadingHost.widthAnchor),
            rangeWidth,
            episodeRangeBar.leadingAnchor.constraint(equalTo: episodeRangeClip.leadingAnchor),
            episodeRangeBar.trailingAnchor.constraint(equalTo: episodeRangeClip.trailingAnchor),
            episodeRangeBar.centerYAnchor.constraint(equalTo: episodeRangeClip.centerYAnchor),
        ])
        episodeRangeButton.accessibilityIdentifier = "film.detail.ranges"
        episodeRangeButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            rangesExpanded.toggle()
            updateRanges(animated: true)
        }, for: .touchUpInside)
        episodeMore.accessibilityIdentifier = "film.detail.episodes-more"
        episodeMore.addAction(UIAction { [weak self] _ in self?.showEpisodeList() }, for: .touchUpInside)
        let rowContainer = UIView()
        seasonRow.translatesAutoresizingMaskIntoConstraints = false
        rowContainer.addSubview(seasonRow)
        NSLayoutConstraint.activate([
            seasonRow.leadingAnchor.constraint(equalTo: rowContainer.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            seasonRow.trailingAnchor.constraint(equalTo: rowContainer.safeAreaLayoutGuide.trailingAnchor, constant: -6),
            seasonRow.topAnchor.constraint(equalTo: rowContainer.topAnchor),
            seasonRow.bottomAnchor.constraint(equalTo: rowContainer.bottomAnchor),
        ])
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
        renderHeaderFacts()
        let summaryText = detail.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        summaryMeasuredWidth = 0
        updateSummaryText()
        summaryContainer?.isHidden = summaryText.isEmpty
        loadHeroCandidates()
        logo.load(detail.logoURL, displayIdentity: logoDisplayIdentity)
        if detail.logoURL == nil { setLogoVisible(false) }
    }

    private func renderHeaderFacts() {
        let snapshot = model?.presentation
        let source = snapshot?.sourceMenu.options.first { $0.id == snapshot?.sourceMenu.selectedID }
        let item = model?.activeDisplayItem
        var facts: [String] = []
        if let source, source.kind != "tmdb", source.kind != "douban" {
            if source.kind == "smart", let item, !item.sourceLabel.isEmpty { facts.append(item.sourceLabel) }
            else { facts.append(source.triggerLabel) }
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
        metadata.superview?.isHidden = facts.isEmpty
        let date = item?.airDate.split(separator: "-").compactMap { Int($0) } ?? []
        dateLabel.text = source?.kind == "tmdb" && date.count == 3 ? "\(date[0])年\(date[1])月\(date[2])日" : nil
        dateLabel.isHidden = dateLabel.text == nil
        dateContainer?.isHidden = dateLabel.isHidden
    }

    private func setLogoVisible(_ visible: Bool) {
        guard logoContainer.isHidden == visible else { return }
        titleContainer.isHidden = visible
        logoContainer.isHidden = !visible
    }

    private func updateSummaryText() {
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
        if summaryExpanded {
            summary.numberOfLines = 0
            summary.attributedText = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: ink])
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
            attributes: [.font: font, .foregroundColor: UIColor(theme.accent)]
        ))
        summary.attributedText = composed
        summaryShowsMore = true
    }

    private func summaryLineRanges(text: String, font: UIFont, width: CGFloat) -> [NSRange] {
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
    private func truncatedSummaryPrefix(text: String, font: UIFont, width: CGFloat) -> String? {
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

    private func loadHeroCandidates() {
        if detail.backdropURL == nil,
           model != nil,
           displayedSnapshot == nil,
           model?.actionError == nil,
           model?.observationError == nil {
            return
        }
        var candidates: [URL] = []
        for url in [detail.backdropURL, detail.item.largePosterURL, detail.item.posterURL]
            .compactMap({ $0 }) where !candidates.contains(url) {
            candidates.append(url)
        }
        guard !hasLoadedHeroCandidates || candidates != displayedHeroURLs else { return }
        hasLoadedHeroCandidates = true
        displayedHeroURLs = candidates
        heroCandidates = candidates
        retryableHeroURL = nil
        heroUnavailable = false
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
            if poster.image == nil {
                heroUnavailable = true
                if isViewLoaded, heroSpaceHeight != nil {
                    heroPosterHeight = view.safeAreaInsets.top + PageLayoutMetrics.navigation + 16
                    heroSpaceHeight.constant = heroPosterHeight
                    view.setNeedsLayout()
                }
                updateHero()
            }
            return
        }
        let next = heroCandidates.removeFirst()
        currentHeroURL = next
        poster.load(next, displayIdentity: heroDisplayIdentity)
    }

    private func renderFavorite() {
        let saved = library.contains(detail.item)
        let image = PageIcon.image(.heart, filled: saved, size: 20)
        favorite.setImage(image, for: .normal)
        favorite.tintColor = UIColor(saved ? theme.accent : theme.muted)
        favorite.backgroundColor = .clear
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
        episodeMore.tintColor = UIColor(theme.ink)
        episodeRangeButton.tintColor = UIColor(rangesExpanded ? theme.accent : theme.ink)
        episodeLoadingIndicator.color = UIColor(theme.muted)
        episodeRangeBar.applyTheme(theme)
        for label in sectionTitles { label.textColor = UIColor(theme.ink) }
        episodeCollection.applyTheme(theme)
        castRail.applyTheme(theme)
        similarRail.applyTheme(theme)
        renderFavorite()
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
        let posterHeight = heroUnavailable
            ? view.safeAreaInsets.top + PageLayoutMetrics.navigation + 16
            : min(340, width * 0.59) + view.safeAreaInsets.top + 150
        heroPosterHeight = posterHeight
        let spaceHeight = heroUnavailable
            ? posterHeight
            : max(view.safeAreaInsets.top + PageLayoutMetrics.navigation + 16, posterHeight - 76)
        if heroSpaceHeight.constant != spaceHeight { heroSpaceHeight.constant = spaceHeight }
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
        let height = max(heroSpaceHeight.constant, heroPosterHeight)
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
            themeProvider: themeProvider
        )
        navigationController?.pushViewController(page, animated: animated)
    }

    func showSourcePicker() {
        guard let model else { return }
        presentPageModal(FilmSourcePickerDialogController(model: model, themeProvider: themeProvider))
    }

    var isDirectoryLoading: Bool {
        guard let model, !noSources, model.activeDirectoryErrorMessage == nil else { return false }
        guard let snapshot = model.snapshot else { return true }
        return snapshot.entryResolution == "loading" || (snapshot.directory.loading && snapshot.directory.items.isEmpty)
    }

    func renderPlayback() {
        guard isViewLoaded, let model else { return }
        DebugUIMetrics.shared.increment("film.detail.renderPlayback")
        let snapshot = model.presentation
        let canStart = model.canStartPlayback
        let noVideo = model.directoryHasNoVideoSource || noSources
        let loading = isDirectoryLoading
        let playTitle: String
        if loading { playTitle = "加载中" }
        else if noVideo { playTitle = "暂无可用视频源" }
        else if let history = snapshot?.player.history, !history.ended,
                let item = model.activeDisplayItem, history.matches(item) {
            let seconds = Int(history.position)
            playTitle = String(format: "继续 %02d:%02d", seconds / 60, seconds % 60)
        } else { playTitle = "播放" }
        play.isEnabled = !loading && !noVideo && canStart
        shortVideoButton.isHidden = snapshot?.work.kind == .movie
        shortVideoButton.isEnabled = play.isEnabled && !shortVideoButton.isHidden
        play.configuration?.showsActivityIndicator = loading
        play.configuration?.title = playTitle
        play.accessibilityLabel = playTitle
        presentPlaybackError()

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
        let loading = isDirectoryLoading && items.isEmpty && episodeCollection.currentItems.isEmpty
        episodeLoadingSlot.isHidden = !loading
        episodeLoadingHeight.constant = loading ? 120 : 0
        if loading { episodeLoadingIndicator.startAnimating() } else { episodeLoadingIndicator.stopAnimating() }

        if isDirectoryLoading && items.isEmpty && !episodeCollection.currentItems.isEmpty { return }
        renderHeaderFacts()
        let seasons = snapshot?.directory.seasons ?? []
        let hideSeasonRow = seasons.isEmpty && items.isEmpty
        seasonRow.isHidden = hideSeasonRow
        seasonRowContainer?.isHidden = hideSeasonRow
        episodeMore.isHidden = items.isEmpty
        renderSeason(snapshot)

        guard let snapshot, !items.isEmpty else {
            episodeCollection.isHidden = true
            clearEpisodeCollection()
            episodeRangeBar.configure(items: [], mode: "empty", theme: theme) { _ in }
            updateRanges(animated: false)
            return
        }
        episodeCollection.isHidden = false
        episodeRangeBar.configure(items: items, mode: snapshot.directory.mode, theme: theme) { [weak self] firstItemID in
            self?.episodeCollection.scrollToItem(id: firstItemID, animated: true)
        }
        updateRanges(animated: false)
        applyEpisodeItems(items, snapshot: snapshot)
    }

    private func updateRanges(animated: Bool) {
        episodeRangeButton.isHidden = !episodeRangeBar.hasRanges
        if !episodeRangeBar.hasRanges { rangesExpanded = false }
        episodeRangeButton.tintColor = UIColor(rangesExpanded ? theme.accent : theme.ink)
        seasonButton.isHidden = rangesExpanded || model?.presentation?.directory.seasons.isEmpty != false
        if animated { episodeRangeBar.isHidden = false }
        let width = rangesExpanded ? episodeRangeBar.preferredWidth : 0
        if rangeWidth.constant != width { rangeWidth.constant = width }
        if animated {
            UIView.animate(withDuration: 0.22, animations: {
                self.seasonLeadingHost.layoutIfNeeded()
            }, completion: { _ in
                self.episodeRangeBar.isHidden = !self.rangesExpanded
                if self.rangesExpanded { self.episodeRangeBar.scrollToActiveRange(animated: false) }
            })
        } else {
            episodeRangeBar.isHidden = !rangesExpanded
        }
    }

    private func clearEpisodeCollection() {
        guard !episodeCollection.currentItems.isEmpty || episodeDirectory != nil else { return }
        if let previous = episodeDirectory { episodeOffsets[previous] = episodeCollection.contentOffset }
        let width = max(240, view.safeAreaLayoutGuide.layoutFrame.width)
        episodeCollection.apply(items: [], viewportWidth: width, theme: theme)
        episodeDirectory = nil
        pendingActiveEpisodeScroll = nil
        lastActiveEpisodeScroll = nil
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
            configuration.image = PageIcon.image(.down, size: 13)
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
        let episodes = FilmPlaybackPresentation.episodes(
            from: items,
            mode: snapshot.directory.mode,
            fallbackArtworkURL: fallbackArt
        )
        let playing = model?.playbackStatus == .playing
        var rows: [FilmEpisodeListItem] = []
        rows.reserveCapacity(items.count)
        for (row, episode) in zip(items, episodes) {
            let itemID = row.id
            var handler: (@MainActor () -> Void)? = nil
            if row.isPlayable {
                handler = { [weak self] in
                    self?.model?.previewSelectItem(itemID)
                }
            }
            rows.append(FilmEpisodeListItem(
                id: itemID,
                episode: episode,
                accessibilityID: "film.item.\(itemID)",
                enabled: available && handler != nil,
                isActive: row.active,
                isPlaying: playing,
                onSelect: handler
            ))
        }
        let width = max(240, view.safeAreaLayoutGuide.layoutFrame.width)
        let activeID = items.first(where: { $0.active })?.id
        if episodeDirectory != key {
            if let previous = episodeDirectory { episodeOffsets[previous] = episodeCollection.contentOffset }
            episodeCollection.apply(items: rows, viewportWidth: width, theme: theme)
            episodeCollection.setContentOffset(episodeOffsets[key] ?? .zero, animated: false)
            episodeDirectory = key
        } else {
            episodeCollection.apply(items: rows, viewportWidth: width, theme: theme)
        }
        scrollToActiveEpisode(directory: key, activeID: activeID)
    }

    private func scrollToActiveEpisode(directory: EpisodeDirectoryKey, activeID: String?) {
        let state = ActiveEpisodeScroll(directory: directory, itemID: activeID)
        guard state != lastActiveEpisodeScroll else { return }
        animateEpisodeScroll = lastActiveEpisodeScroll?.directory == directory && lastActiveEpisodeScroll?.itemID != nil
        lastActiveEpisodeScroll = state
        guard let activeID else { return }
        pendingActiveEpisodeScroll = state
        applyPendingActiveEpisodeScroll()
    }

    private func applyPendingActiveEpisodeScroll() {
        guard let pending = pendingActiveEpisodeScroll, let id = pending.itemID else { return }
        guard !episodeCollection.isHidden, episodeCollection.collectionView.bounds.width > 0, episodeCollection.collectionView.bounds.height > 0 else { return }
        if episodeCollection.scrollToItem(id: id, animated: animateEpisodeScroll) { pendingActiveEpisodeScroll = nil }
    }

    func playSelection() {
        guard let model, model.canStartPlayback else { return }
        model.playSelection()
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
        guard let model, let message = model.activeDirectoryErrorMessage else {
            clearErrorSource("film.detail.directory")
            return
        }
        syncErrorSource("film.detail.directory", message: message, token: AnyHashable(message))
    }
}
#endif
