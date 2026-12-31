#if os(iOS)
import UIKit
import MeowUI

@MainActor
extension FilmDetailViewController {
    func renderEpisodes() {
        let snapshot = effectivePresentation
        let items = snapshot?.directory.items ?? []
        let loading = isDirectoryLoading && items.isEmpty
        let keepExisting = loading && !episodeCollection.currentItems.isEmpty
        if loading && !keepExisting { episodeLoadingIndicator.startAnimating() } else { episodeLoadingIndicator.stopAnimating() }
        episodeCollection.isHidden = items.isEmpty && !keepExisting
        episodeLoadingIndicator.isHidden = !loading || keepExisting
        renderHeaderFacts()
        if keepExisting { return }
        let seasons = snapshot?.directory.seasons ?? []
        loadMoreEpisodes.isHidden = snapshot?.sourceMenu.selectedID != "smart" || snapshot?.directory.canLoadMore != true
        loadMoreEpisodes.isEnabled = snapshot?.directory.loadingMore != true
        let hideSeasonRow = seasons.isEmpty && items.isEmpty && loadMoreEpisodes.isHidden
        episodeActions.isHidden = hideSeasonRow
        episodeMore.isHidden = items.isEmpty
        renderSeason(snapshot)

        guard let snapshot, !items.isEmpty else {
            clearEpisodeCollection()
            episodeRangeBar.configure(items: [], mode: "empty", theme: theme) { _, _ in }
            updateRanges(animated: false)
            return
        }
        episodeCollection.isHidden = false
        episodeLoadingIndicator.isHidden = true
        episodeRangeBar.configure(items: items, mode: snapshot.directory.mode, theme: theme) { [weak self] bucket, firstItemID in
            guard let self else { return }
            self.programmaticRangeTargetBucket = bucket
            self.episodeRangeBar.setHighlightedBucket(bucket, animated: true)
            self.episodeCollection.scrollToItem(id: firstItemID, animated: true)
        }
        updateRanges(animated: false)
        applyEpisodeItems(items, snapshot: snapshot)
    }

    func handleEpisodeViewportAnchorChanged(itemID: String) {
        guard let items = effectivePresentation?.directory.items,
              let item = items.first(where: { $0.id == itemID }) else { return }
        let bucket = FilmEpisodeRangeBarView.bucket(for: item)
        if let target = programmaticRangeTargetBucket {
            guard bucket == target else { return }
            programmaticRangeTargetBucket = nil
        }
        episodeRangeBar.setHighlightedBucket(bucket, animated: true)
    }

    func updateRanges(animated: Bool) {
        episodeRangeButton.isHidden = !episodeRangeBar.hasRanges
        if !episodeRangeBar.hasRanges { rangesExpanded = false }
        episodeRangeButton.tintColor = UIColor(rangesExpanded ? theme.accent : theme.ink)
        seasonButton.isHidden = rangesExpanded || effectivePresentation?.directory.seasons.isEmpty != false
        if animated { episodeRangeBar.isHidden = false }
        if rangesExpanded {
            rangeCollapsedWidth.isActive = false
            rangeExpandedLeading.isActive = true
        } else {
            rangeExpandedLeading.isActive = false
            rangeCollapsedWidth.isActive = true
        }
        if animated {
            UIView.animate(withDuration: 0.22, animations: {
                self.seasonLeadingHost.layoutIfNeeded()
            }, completion: { _ in
                self.episodeRangeBar.isHidden = !self.rangesExpanded
                if self.rangesExpanded { self.episodeRangeBar.scrollToHighlightedRange(animated: false) }
            })
        } else {
            episodeRangeBar.isHidden = !rangesExpanded
            if rangesExpanded { episodeRangeBar.scrollToHighlightedRange(animated: false) }
        }
    }

    func clearEpisodeCollection() {
        guard !episodeCollection.currentItems.isEmpty || episodeDirectory != nil else { return }
        if let previous = episodeDirectory { episodeOffsets[previous] = episodeCollection.contentOffset }
        let width = max(240, view.safeAreaLayoutGuide.layoutFrame.width)
        episodeCollection.apply(items: [], viewportWidth: width, theme: theme, mode: effectivePresentation?.directory.mode ?? "episodes")
        episodeDirectory = nil
        pendingActiveEpisodeScroll = nil
        lastActiveEpisodeScroll = nil
    }

    func renderSeason(_ snapshot: FilmPlaybackSnapshot?) {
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

    func applyEpisodeItems(_ items: [FilmDirectoryItem], snapshot: FilmPlaybackSnapshot) {
        let key = EpisodeDirectoryKey(
            source: snapshot.sourceMenu.selectedID,
            line: snapshot.lineMenu.selectedID,
            season: snapshot.directory.selectedSeason
        )
        let available = model?.canSelectFromPresentation == true
            || (model?.executionStage != nil && !snapshot.noSources && snapshot.directory.error == nil && !items.isEmpty)
            || (cachedPresentation != nil && !items.isEmpty)
        let episodes = FilmPlaybackPresentation.episodes(from: items, mode: snapshot.directory.mode,
                                                          fallbackArtworkURL: nil)
        var coordinateCounts: [String: Int] = [:]
        for row in items {
            if let season = snapshot.directory.selectedSeason, let episode = row.episode {
                coordinateCounts["\(season):\(episode)", default: 0] += 1
            }
        }
        let fallbackCandidates = ([resolvedHeroURL, detail.backdropURL, detail.item.largePosterURL,
                                   detail.item.posterURL].compactMap { $0 } + detail.item.posterFallbackURLs)
            .reduce(into: [URL]()) { if !$0.contains($1) { $0.append($1) } }
        let playing = model?.playbackStatus == .playing
        var rows: [FilmEpisodeListItem] = []
        rows.reserveCapacity(items.count)
        for (row, episode) in zip(items, episodes) {
            let itemID = row.id
            let fallbackActive = row.active
            var handler: (@MainActor () -> Void)? = nil
            if row.isPlayable {
                handler = { [weak self] in
                    guard let self else { return }
                    let active = (self.model?.presentation ?? self.model?.snapshot)?
                        .directory.items.first(where: { $0.id == itemID })?.active ?? fallbackActive
                    if active {
                        self.playSelection()
                    } else {
                        self.model?.previewSelectItem(itemID)
                    }
                }
            }
            let stableID: String
            if snapshot.directory.mode == "episodes", let season = snapshot.directory.selectedSeason,
               let episodeNumber = row.episode, coordinateCounts["\(season):\(episodeNumber)"] == 1 {
                stableID = "ep:\(season):\(episodeNumber)"
            } else { stableID = itemID }
            let artworkCandidates = ([episode.artworkURL].compactMap { $0 } + fallbackCandidates)
                .reduce(into: [URL]()) { if !$0.contains($1) { $0.append($1) } }
            rows.append(FilmEpisodeListItem(
                stableID: stableID,
                itemID: itemID,
                artworkCandidates: artworkCandidates,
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
            episodeCollection.apply(items: rows, viewportWidth: width, theme: theme, mode: snapshot.directory.mode)
            episodeCollection.setContentOffset(episodeOffsets[key] ?? .zero, animated: false)
            episodeDirectory = key
        } else {
            episodeCollection.apply(items: rows, viewportWidth: width, theme: theme, mode: snapshot.directory.mode)
        }
        scrollToActiveEpisode(directory: key, activeID: activeID)
    }

    func scrollToActiveEpisode(directory: EpisodeDirectoryKey, activeID: String?) {
        let state = ActiveEpisodeScroll(directory: directory, itemID: activeID)
        guard state != lastActiveEpisodeScroll else { return }
        animateEpisodeScroll = lastActiveEpisodeScroll?.directory == directory && lastActiveEpisodeScroll?.itemID != nil
        lastActiveEpisodeScroll = state
        guard let activeID else { return }
        pendingActiveEpisodeScroll = state
        applyPendingActiveEpisodeScroll()
    }

    func applyPendingActiveEpisodeScroll() {
        guard let pending = pendingActiveEpisodeScroll, let id = pending.itemID else { return }
        guard !episodeCollection.isHidden, episodeCollection.collectionView.bounds.width > 0, episodeCollection.collectionView.bounds.height > 0 else { return }
        if episodeCollection.scrollToItem(id: id, animated: animateEpisodeScroll) { pendingActiveEpisodeScroll = nil }
    }

    func playSelection() {
        guard let model else { return }
        if model.canStartPlayback {
            model.playSelection()
            onPresentPlayback?()
        } else if cachedPresentation != nil {
            pendingCachedPlayShortVideo = false
            activatePlaybackIfVisible()
        }
    }
}
#endif
