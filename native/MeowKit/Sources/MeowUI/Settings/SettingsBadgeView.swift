#if os(iOS)
import UIKit

@MainActor
public final class SettingsBadgeView: UIView, PageThemeable {
    private let imageView = UIImageView()
    private let usesAsset: Bool

    public init(assetName: String? = nil, symbol: String = "person.crop.circle", size: CGFloat = 34, theme: PageTheme = PageTheme()) {
        let asset = assetName.flatMap { UIImage(named: $0) }
        usesAsset = asset != nil
        super.init(frame: .zero)
        clipsToBounds = true
        layer.cornerCurve = .continuous
        layer.cornerRadius = size * 0.28
        isAccessibilityElement = false
        imageView.isAccessibilityElement = false
        imageView.translatesAutoresizingMaskIntoConstraints = false
        if let asset {
            imageView.image = asset
            imageView.contentMode = .scaleAspectFill
        } else {
            imageView.image = UIImage(
                systemName: symbol,
                withConfiguration: UIImage.SymbolConfiguration(pointSize: size * 0.45, weight: .regular)
            )
            imageView.contentMode = .center
        }
        addSubview(imageView)
        imageView.pinEdges(to: self)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: size),
            heightAnchor.constraint(equalToConstant: size),
        ])
        applyTheme(theme)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public func applyTheme(_ theme: PageTheme) {
        backgroundColor = usesAsset ? .clear : UIColor(theme.settings.input)
        imageView.tintColor = UIColor(theme.settings.accent)
    }
}
#endif
