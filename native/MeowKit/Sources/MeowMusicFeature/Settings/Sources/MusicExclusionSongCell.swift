#if os(iOS)
import MeowMusicPlatform
import UIKit
import MeowUI

@MainActor
final class MusicExclusionSongCell: UITableViewCell, PageThemeable {
    static let reuseIdentifier = "MusicExclusionSongCell"
    private let artwork = MusicArtworkView(size: 46)
    private let titleLabel = UILabel()
    private let artistLabel = UILabel()
    private let countLabel = UILabel()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .default
        titleLabel.font = .systemFont(ofSize: 16, weight: .regular)
        artistLabel.font = .systemFont(ofSize: 13, weight: .regular)
        countLabel.font = .systemFont(ofSize: 13, weight: .regular)
        countLabel.textAlignment = .right
        let labels = UIStackView(arrangedSubviews: [titleLabel, artistLabel])
        labels.axis = .vertical
        labels.spacing = 3
        labels.translatesAutoresizingMaskIntoConstraints = false
        artwork.translatesAutoresizingMaskIntoConstraints = false
        countLabel.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(artwork)
        contentView.addSubview(labels)
        contentView.addSubview(countLabel)
        NSLayoutConstraint.activate([
            artwork.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 14),
            artwork.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            labels.leadingAnchor.constraint(equalTo: artwork.trailingAnchor, constant: 12),
            labels.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            countLabel.leadingAnchor.constraint(greaterThanOrEqualTo: labels.trailingAnchor, constant: 10),
            countLabel.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -22),
            countLabel.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
        ])
        accessoryType = .disclosureIndicator
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(song: MusicSong?, title: String, artist: String, count: Int, images: MusicArtworkImages) {
        titleLabel.text = title
        artistLabel.text = artist
        countLabel.text = count > 0 ? "已禁用 \(count) 个源" : nil
        if let song { artwork.load(song, images: images) }
        else { artwork.load(nil as URL?) }
    }

    func setListVisible(_ visible: Bool) { artwork.setListVisible(visible) }

    func applyTheme(_ theme: PageTheme) {
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        titleLabel.textColor = .label
        artistLabel.textColor = .secondaryLabel
        countLabel.textColor = .secondaryLabel
        artwork.applyTheme(theme)
    }
}
#endif
