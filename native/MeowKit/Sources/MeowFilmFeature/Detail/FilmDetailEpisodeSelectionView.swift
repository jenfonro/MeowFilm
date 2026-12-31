#if os(iOS)
import UIKit
import MeowUI

@MainActor
extension FilmDetailViewController {
    func renderEpisodes() {
        let snapshot = model?.presentation
        let items = snapshot?.directory.items ?? []
        let loading = isDirectoryLoading && items.isEmpty && episodeCollection.currentItems.isEmpty
        episodeLoadingSlot.isHidden = !loading
        episodeLoadingHeight.constant = loading ? 120 : 0
        if loading { episodeLoadingIndicator.startAnimating() } else { episodeLoadingIndicator.stopAnimating() }

        if isDirectoryLoading && items.isEmpty && !episodeCollection.currentItems.isEmpty { return }
        renderHeaderFacts()
        let seasons = snapshot?.directory.seasons ?? []
        loadMoreEpisodes.isHidden = snapshot?.sourceMenu.selectedID != "smart" || snapshot?.directory.canLoadMore != true
        loadMoreEpisodes.isEnabled = snapshot?.directory.loadingMore != true
        let hideSeasonRow = seasons.isEmpty && items.isEmpty && loadMoreEpisodes.isHidden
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

    func updateRanges(animated: Bool) {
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

    func clearEpisodeCollection() {
        guard !episodeCollection.currentItems.isEmpty || episodeDirectory != nil else { return }
        if let previous = episodeDirectory { episodeOffsets[previous] = episodeCollection.contentOffset }
        let width = max(240, view.safeAreaLayoutGuide.layoutFrame.width)
        episodeCollection.apply(items: [], viewportWidth: width, theme: theme)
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
        guard let model, model.canStartPlayback else { return }
        model.playSelection()
        onPresentPlayback?()
    }
}
#endif
