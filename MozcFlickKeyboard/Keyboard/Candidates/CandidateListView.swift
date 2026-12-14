// CandidateListView.swift
// A scrollable replacement for the key grid. Keep the research footer and
// the open/close affordance accessible, even on compact landscape displays.
import UIKit
import MozcFlickShared

final class CandidateListView: UIView {
    var onSelect: ((ConversionCandidate) -> Void)?
    var onClose: (() -> Void)?
    var hapticsEnabled = true

    private let titleLabel = UILabel()
    private let collectionView = CandidateCollectionView(expanded: true)

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = KeyboardAppearance.surface

        titleLabel.font = .preferredFont(forTextStyle: .subheadline)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.adjustsFontSizeToFitWidth = true
        titleLabel.minimumScaleFactor = 0.65
        titleLabel.textColor = KeyboardAppearance.secondaryInk
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)

        let closeButton = UIButton(type: .system)
        var config = UIButton.Configuration.plain()
        config.title = "閉じる"
        config.image = UIImage(systemName: "chevron.up")
        config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        config.imagePadding = 4
        config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4)
        closeButton.configuration = config
        closeButton.accessibilityLabel = "閉じる"
        closeButton.tintColor = KeyboardAppearance.ink
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.addAction(UIAction { [weak self] _ in self?.onClose?() }, for: .touchUpInside)
        addSubview(closeButton)

        collectionView.onSelect = { [weak self] candidate in
            guard let self else { return }
            if self.hapticsEnabled { UISelectionFeedbackGenerator().selectionChanged() }
            self.onSelect?(candidate)
        }
        addSubview(collectionView)
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            titleLabel.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: closeButton.leadingAnchor, constant: -4),
            closeButton.topAnchor.constraint(equalTo: topAnchor),
            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            closeButton.widthAnchor.constraint(equalToConstant: 88),
            closeButton.heightAnchor.constraint(equalToConstant: 44),
            collectionView.leadingAnchor.constraint(equalTo: leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: trailingAnchor),
            collectionView.topAnchor.constraint(equalTo: closeButton.bottomAnchor),
            collectionView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { return nil }

    func setCandidates(_ candidates: [ConversionCandidate], focused: String? = nil, resetScroll: Bool = true) {
        titleLabel.text = "候補 \(candidates.count)件"
        collectionView.setCandidates(candidates, focused: focused, resetScroll: resetScroll)
    }
}
