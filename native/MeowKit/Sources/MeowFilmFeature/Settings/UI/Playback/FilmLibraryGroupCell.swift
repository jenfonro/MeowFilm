#if os(iOS)
import UIKit
import MeowRuntime
import MeowUI

@MainActor
final class FilmLibraryGroupCell: UITableViewCell, PageThemeable {
    static let reuseIdentifier = "FilmLibraryGroupCell"
    private let poster = ArtworkView(size: 0)
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let countLabel = UILabel()
    private let listImages = ArtworkListImages()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        poster.layer.cornerRadius = 5
        poster.clipsToBounds = true
        poster.contentMode = .scaleAspectFill
        titleLabel.font = .systemFont(ofSize: 16, weight: .regular)
        detailLabel.font = .systemFont(ofSize: 13, weight: .regular)
        countLabel.font = .systemFont(ofSize: 13, weight: .regular)
        let labels = UIStackView(arrangedSubviews: [titleLabel, detailLabel])
        labels.axis = .vertical; labels.spacing = 4
        [poster, labels, countLabel].forEach { $0.translatesAutoresizingMaskIntoConstraints = false; contentView.addSubview($0) }
        NSLayoutConstraint.activate([
            poster.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 14),
            poster.centerYAnchor.constraint(equalTo: contentView.centerYAnchor), poster.widthAnchor.constraint(equalToConstant: 38), poster.heightAnchor.constraint(equalToConstant: 54),
            labels.leadingAnchor.constraint(equalTo: poster.trailingAnchor, constant: 12), labels.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            countLabel.leadingAnchor.constraint(greaterThanOrEqualTo: labels.trailingAnchor, constant: 8),
            countLabel.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -22), countLabel.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
        ])
        accessoryType = .disclosureIndicator
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(title: String, subtitle: String, count: Int, area: FilmPlaybackLibrary.Area, posterURL: URL?, images: ArtworkImages?) {
        titleLabel.text = title
        detailLabel.text = subtitle
        countLabel.text = area == .manual ? "已配置 \(count) 条" : "已禁用 \(count) 条"
        if let images { poster.attachImages(images) }
        poster.listImages = listImages
        listImages.retain(posterURL.map { [$0] } ?? [])
        poster.load(posterURL, displayIdentity: title)
    }

    func setListVisible(_ visible: Bool) { poster.setListVisible(visible) }

    func applyTheme(_ theme: PageTheme) {
        backgroundColor = .clear; contentView.backgroundColor = .clear
        titleLabel.textColor = .label; detailLabel.textColor = .secondaryLabel; countLabel.textColor = .secondaryLabel
        poster.applyTheme(theme)
    }
}
@MainActor
final class FilmSearchResultCell: UITableViewCell, PageThemeable {
    static let reuseIdentifier = "FilmSearchResultCell"
    private let poster = ArtworkView(size: 0)
    private let title = UILabel()
    private let subtitle = UILabel()
    private let listImages = ArtworkListImages()
    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        title.font = .systemFont(ofSize: 16, weight: .regular); subtitle.font = .systemFont(ofSize: 13, weight: .regular)
        poster.layer.cornerRadius = 5; poster.clipsToBounds = true
        let labels = UIStackView(arrangedSubviews: [title, subtitle]); labels.axis = .vertical; labels.spacing = 4
        [poster, labels].forEach { $0.translatesAutoresizingMaskIntoConstraints = false; contentView.addSubview($0) }
        NSLayoutConstraint.activate([poster.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 14), poster.centerYAnchor.constraint(equalTo: contentView.centerYAnchor), poster.widthAnchor.constraint(equalToConstant: 38), poster.heightAnchor.constraint(equalToConstant: 54), labels.leadingAnchor.constraint(equalTo: poster.trailingAnchor, constant: 12), labels.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -18), labels.centerYAnchor.constraint(equalTo: contentView.centerYAnchor)])
        accessoryType = .disclosureIndicator
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func configure(title: String, subtitle: String, poster url: URL?, images: ArtworkImages?) {
        self.title.text = title; self.subtitle.text = subtitle
        if let images { poster.attachImages(images) }
        listImages.retain(url.map { [$0] } ?? []); poster.listImages = listImages; poster.load(url, displayIdentity: title)
    }
    func setListVisible(_ value: Bool) { poster.setListVisible(value) }
    func applyTheme(_ theme: PageTheme) { title.textColor = .label; subtitle.textColor = .secondaryLabel; poster.applyTheme(theme); backgroundColor = .clear; contentView.backgroundColor = .clear }
}

@MainActor
final class FilmTargetHeaderView: UIView, PageThemeable {
    private let poster = ArtworkView(size: 54)
    private let title = UILabel()
    private let detail = UILabel()
    private let listImages = ArtworkListImages()
    init(images: ArtworkImages?) {
        super.init(frame: .zero)
        poster.layer.cornerRadius = 6; poster.clipsToBounds = true
        title.font = .systemFont(ofSize: 17, weight: .regular); detail.font = .systemFont(ofSize: 13, weight: .regular)
        let labels = UIStackView(arrangedSubviews: [title, detail]); labels.axis = .vertical; labels.spacing = 5
        [poster, labels].forEach { $0.translatesAutoresizingMaskIntoConstraints = false; addSubview($0) }
        if let images { poster.attachImages(images) }
        poster.listImages = listImages
        NSLayoutConstraint.activate([poster.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16), poster.centerYAnchor.constraint(equalTo: centerYAnchor), labels.leadingAnchor.constraint(equalTo: poster.trailingAnchor, constant: 12), labels.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16), labels.centerYAnchor.constraint(equalTo: centerYAnchor), heightAnchor.constraint(greaterThanOrEqualToConstant: 82)])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func configure(title: String, detail: String, poster url: URL?) {
        self.title.text = title; self.detail.text = detail
        listImages.retain(url.map { [$0] } ?? [])
        poster.load(url, displayIdentity: title)
    }
    func visible(_ value: Bool) { poster.setListVisible(value) }
    func applyTheme(_ theme: PageTheme) { title.textColor = .label; detail.textColor = .secondaryLabel; poster.applyTheme(theme) }
}

#endif
