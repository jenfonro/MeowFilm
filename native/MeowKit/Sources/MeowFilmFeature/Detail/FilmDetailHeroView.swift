#if os(iOS)
import UIKit
import MeowUI

@MainActor
extension FilmDetailViewController {
    func loadHeroCandidates() {
        if detail.backdropURL == nil,
           model != nil,
           displayedSnapshot == nil,
           model?.actionError == nil,
           model?.observationError == nil {
            return
        }
        var candidates: [URL] = []
        for url in ([detail.backdropURL, detail.item.largePosterURL, detail.item.posterURL].compactMap { $0 }
                    + detail.item.posterFallbackURLs) where !candidates.contains(url) {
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

    func loadNextHeroCandidate() {
        guard !heroCandidates.isEmpty else {
            currentHeroURL = nil
            poster.load(nil, displayIdentity: heroDisplayIdentity)
            if poster.image == nil {
                heroUnavailable = true
                if heroIsPortrait {
                    heroIsPortrait = false
                    poster.portraitCropFocus = false
                    updateHeroMaskLocations()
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

    func updateHeroPortraitState(for image: UIImage) {
        let work = displayedSnapshot?.work
        let isFallbackPoster: Bool
        if let work {
            isFallbackPoster = work.backdrop.isEmpty || work.backdrop == work.poster
        } else {
            isFallbackPoster = detail.backdropURL == nil
                || detail.backdropURL == detail.item.posterURL
                || detail.backdropURL == detail.item.largePosterURL
        }
        let isPortrait = image.size.height > image.size.width * 1.05
            || (isFallbackPoster && image.size.width <= image.size.height * 1.15)
        if heroIsPortrait != isPortrait {
            heroIsPortrait = isPortrait
        }
        poster.portraitCropFocus = isPortrait
        updateHeroMaskLocations()
    }

    func updateHeroMaskLocations() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        heroMask.locations = heroIsPortrait ? [0, 0.44, 0.94] : [0, 0.52, 0.98]
        CATransaction.commit()
    }

    func updateHero() {
        guard isViewLoaded, heroSpaceHeight != nil else { return }
        let height = heroIsPortrait ? heroPosterHeight : max(heroSpaceHeight.constant, heroPosterHeight)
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
            favorite.setOverHero(lightChrome)
            updateMoreBackdrop(overHero: lightChrome)
        }
        if usesLightChrome != lightChrome {
            usesLightChrome = lightChrome
            setNeedsStatusBarAppearanceUpdate()
        }
    }
}

@MainActor
final class FilmDetailHeaderActionButton: UIButton, PageThemeable {
    private let backdropView = UIView()
    private let blurView = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
    private var currentTheme = PageTheme.light
    private var overHero = false
    private var isFavorited = false
    var hasBackdrop: Bool { backdropView.superview != nil && !backdropView.isHidden }

    override init(frame: CGRect) {
        super.init(frame: frame)
        let size: CGFloat = 36
        backdropView.frame = CGRect(x: (bounds.width - size) * 0.5, y: (bounds.height - size) * 0.5, width: size, height: size)
        backdropView.layer.cornerRadius = size / 2
        backdropView.clipsToBounds = true
        backdropView.isUserInteractionEnabled = false
        insertSubview(backdropView, at: 0)
        blurView.frame = backdropView.bounds
        blurView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        backdropView.addSubview(blurView)
        isUserInteractionEnabled = true
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: CGSize { CGSize(width: 44, height: 44) }

    override func layoutSubviews() {
        super.layoutSubviews()
        backdropView.frame = CGRect(x: (bounds.width - 36) * 0.5, y: (bounds.height - 36) * 0.5,
                                    width: 36, height: 36)
        sendSubviewToBack(backdropView)
    }

    func setOverHero(_ value: Bool) { guard overHero != value else { return }; overHero = value; refreshAppearance() }
    func setFavorited(_ value: Bool) { guard isFavorited != value else { return }; isFavorited = value; refreshAppearance() }
    func applyTheme(_ theme: PageTheme) { guard currentTheme != theme else { return }; currentTheme = theme; refreshAppearance() }

    private func refreshAppearance() {
        let dark = overHero || currentTheme.dark
        blurView.effect = UIBlurEffect(style: dark ? .systemUltraThinMaterialDark : .systemUltraThinMaterialLight)
        backdropView.backgroundColor = overHero ? UIColor.black.withAlphaComponent(0.28)
            : (dark ? UIColor.white.withAlphaComponent(0.10) : UIColor.black.withAlphaComponent(0.06))
        backdropView.layer.borderWidth = 0.5
        backdropView.layer.borderColor = (overHero ? UIColor.white.withAlphaComponent(0.22)
            : (dark ? UIColor.white.withAlphaComponent(0.14) : UIColor.black.withAlphaComponent(0.08))).cgColor
        if isFavorited { tintColor = UIColor(red: 252/255, green: 61/255, blue: 73/255, alpha: 1) }
        else { tintColor = overHero ? .white : UIColor(currentTheme.ink) }
    }
}

func fitLogoSize(imageSize: CGSize, maxWidth: CGFloat, maxHeight: CGFloat) -> CGSize {
    let ratio = imageSize.width / max(1, imageSize.height)
    let width = min(maxWidth, maxHeight * ratio)
    return CGSize(width: width, height: width / ratio)
}
#endif
