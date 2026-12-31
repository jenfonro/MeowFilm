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
        if heroIsPortrait {
            heroMask.locations = [0, 0.42, 0.94]
        } else if !logoContainer.isHidden {
            heroMask.locations = [0, 0.55, 1]
        } else {
            heroMask.locations = [0, 0.50, 0.98]
        }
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
        }
        if usesLightChrome != lightChrome {
            usesLightChrome = lightChrome
            setNeedsStatusBarAppearanceUpdate()
        }
    }
}
#endif
