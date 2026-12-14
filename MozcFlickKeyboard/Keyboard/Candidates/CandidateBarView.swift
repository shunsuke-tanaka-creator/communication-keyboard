// CandidateBarView.swift
// One horizontally scrolling row above the keys. The expanded picker uses
// the same cells, ID-based selection, measurement and scroll preservation.
import UIKit
import MozcFlickShared

final class CandidateBarView: UIView {
    var onSelect: ((ConversionCandidate) -> Void)?
    var onExpand: (() -> Void)?
    var hapticsEnabled = true

    private let collectionView = CandidateCollectionView(expanded: false)
    private let expandButton = UIButton(type: .system)
    private var expandWidth: NSLayoutConstraint!

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = KeyboardAppearance.surface
        tintColor = KeyboardAppearance.ink

        collectionView.onSelect = { [weak self] in self?.select($0) }
        addSubview(collectionView)
        expandButton.translatesAutoresizingMaskIntoConstraints = false
        expandButton.setPreferredSymbolConfiguration(
            UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold), forImageIn: .normal)
        expandButton.isHidden = true
        expandButton.addAction(UIAction { [weak self] _ in self?.onExpand?() }, for: .touchUpInside)
        setExpanded(false)
        addSubview(expandButton)

        expandWidth = expandButton.widthAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            collectionView.leadingAnchor.constraint(equalTo: leadingAnchor),
            collectionView.topAnchor.constraint(equalTo: topAnchor),
            collectionView.bottomAnchor.constraint(equalTo: bottomAnchor),
            collectionView.trailingAnchor.constraint(equalTo: expandButton.leadingAnchor),
            expandButton.trailingAnchor.constraint(equalTo: trailingAnchor),
            expandButton.topAnchor.constraint(equalTo: topAnchor),
            expandButton.bottomAnchor.constraint(equalTo: bottomAnchor),
            expandWidth
        ])
    }

    required init?(coder: NSCoder) { return nil }

    func setExpanded(_ expanded: Bool) {
        expandButton.setImage(UIImage(systemName: expanded ? "chevron.up" : "chevron.down"), for: .normal)
        expandButton.accessibilityLabel = expanded ? "候補一覧を閉じる" : "候補一覧を開く"
    }

    func setCandidates(_ candidates: [ConversionCandidate], focused: String?, resetScroll: Bool = true) {
        expandButton.isHidden = candidates.count < 2
        expandWidth.constant = expandButton.isHidden ? 0 : 44
        collectionView.setCandidates(candidates, focused: focused, resetScroll: resetScroll)
    }

    private func select(_ candidate: ConversionCandidate) {
        if hapticsEnabled { UISelectionFeedbackGenerator().selectionChanged() }
        onSelect?(candidate)
    }
}

/// UICollectionViewFlowLayout caches delegate widths along the scrolling axis.
/// The strip needs *every* cell to resize on rotation, even when it scrolls
/// horizontally. Single-source frames also keep grid hit testing, accessibility
/// and scrolling in agreement after left alignment.
private final class CandidateLayout: UICollectionViewLayout {
    let expanded: Bool
    var textWidths: [CGFloat] = [] { didSet { invalidateLayout() } }
    private var layout: (frames: [CGRect], contentSize: CGSize) = ([], .zero)

    init(expanded: Bool) {
        self.expanded = expanded
        super.init()
    }

    required init?(coder: NSCoder) { return nil }

    override func prepare() {
        super.prepare()
        guard let collectionView else { return }
        layout = KeyboardGeometry.candidateFrames(textWidths: textWidths, viewport: collectionView.bounds.size,
                                                   expanded: expanded)
    }

    override var collectionViewContentSize: CGSize { layout.contentSize }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        collectionView?.bounds.size != newBounds.size
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        layout.frames.indices.compactMap { index in
            guard layout.frames[index].intersects(rect) else { return nil }
            return layoutAttributesForItem(at: IndexPath(item: index, section: 0))
        }
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard indexPath.section == 0, layout.frames.indices.contains(indexPath.item) else { return nil }
        let attributes = UICollectionViewLayoutAttributes(forCellWith: indexPath)
        attributes.frame = layout.frames[indexPath.item]
        return attributes
    }
}

final class CandidateCollectionView: UICollectionView, UICollectionViewDataSource, UICollectionViewDelegate {
    var onSelect: ((ConversionCandidate) -> Void)?
    private let pickerLayout: CandidateLayout
    private var candidates: [ConversionCandidate] = []
    private var focusedID: String?
    private var pendingOffset: CGFloat?
    private var revealIndex: Int?
    private var lastViewport: CGSize = .zero

    init(expanded: Bool) {
        pickerLayout = CandidateLayout(expanded: expanded)
        super.init(frame: .zero, collectionViewLayout: pickerLayout)
        translatesAutoresizingMaskIntoConstraints = false
        backgroundColor = .clear
        dataSource = self
        delegate = self
        register(CandidateCell.self, forCellWithReuseIdentifier: CandidateCell.reuseID)
        contentInsetAdjustmentBehavior = .never
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = expanded
        accessibilityLabel = expanded ? "候補一覧" : "入力候補"
        hideKeyboardScrollEdges()
    }

    required init?(coder: NSCoder) { return nil }

    private var offset: CGFloat { pickerLayout.expanded ? contentOffset.y : contentOffset.x }

    func setCandidates(_ candidates: [ConversionCandidate], focused: String?, resetScroll: Bool) {
        let changed = self.candidates != candidates
        let focusChanged = focusedID != focused
        guard changed || focusChanged || resetScroll else { return }
        pendingOffset = resetScroll ? 0 : (pendingOffset ?? offset)
        revealIndex = !resetScroll && focusChanged ? candidates.firstIndex { $0.id == focused } : nil
        self.candidates = candidates
        focusedID = focused
        if changed {
            measure()
            reloadData()
        } else if focusChanged {
            for case let cell as CandidateCell in visibleCells {
                if let index = indexPath(for: cell)?.item, candidates.indices.contains(index) {
                    cell.setFocused(candidates[index].id == focusedID)
                }
            }
        }
        setNeedsLayout()
    }

    private func measure() {
        let font = CandidateCell.font(for: traitCollection)
        pickerLayout.textWidths = candidates.map { ($0.value as NSString).size(withAttributes: [.font: font]).width }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory ||
           previousTraitCollection?.legibilityWeight != traitCollection.legibilityWeight {
            measure()
            reloadData()
        }
    }

    override func layoutSubviews() {
        let oldOffset = offset
        super.layoutSubviews()
        let viewport = bounds.size
        guard viewport.width > 0, viewport.height > 0, pendingOffset != nil || viewport != lastViewport else { return }
        let expanded = pickerLayout.expanded
        let requested = pendingOffset ?? oldOffset
        let target = revealIndex.flatMap {
            pickerLayout.layoutAttributesForItem(at: IndexPath(item: $0, section: 0))?.frame
        }
        lastViewport = viewport
        pendingOffset = nil
        revealIndex = nil

        let adjusted = KeyboardGeometry.candidateOffset(
            requested, viewport: expanded ? viewport.height : viewport.width,
            content: expanded ? contentSize.height : contentSize.width,
            revealing: target.map { expanded ? $0.minY...$0.maxY : $0.minX...$0.maxX })
        let point = expanded ? CGPoint(x: 0, y: adjusted) : CGPoint(x: adjusted, y: 0)
        if point != contentOffset { setContentOffset(point, animated: false) }
    }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        candidates.count
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = dequeueReusableCell(withReuseIdentifier: CandidateCell.reuseID, for: indexPath)
        guard let candidateCell = cell as? CandidateCell else { return cell }
        let candidate = candidates[indexPath.item]
        candidateCell.configure(text: candidate.value, focused: candidate.id == focusedID,
                                divided: !pickerLayout.expanded && indexPath.item + 1 < candidates.count)
        return candidateCell
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard indexPath.section == 0, candidates.indices.contains(indexPath.item) else { return }
        deselectItem(at: indexPath, animated: false)
        onSelect?(candidates[indexPath.item])
    }
}

final class CandidateCell: UICollectionViewCell {
    static let reuseID = "CandidateCell"
    static func font(for traits: UITraitCollection) -> UIFont {
        let weight: UIFont.Weight = traits.legibilityWeight == .bold ? .semibold : .regular
        return UIFontMetrics(forTextStyle: .body).scaledFont(
            for: .systemFont(ofSize: 17, weight: weight), maximumPointSize: 21, compatibleWith: traits)
    }

    private let focusBackground = UIView()
    private let divider = UIView()
    private let label = UILabel()
    private var isCandidateFocused = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        focusBackground.layer.cornerRadius = 7
        focusBackground.layer.cornerCurve = .continuous
        focusBackground.isUserInteractionEnabled = false
        contentView.addSubview(focusBackground)
        divider.backgroundColor = KeyboardAppearance.border.withAlphaComponent(0.55)
        divider.isUserInteractionEnabled = false
        contentView.addSubview(divider)
        label.textAlignment = .center
        label.textColor = KeyboardAppearance.ink
        label.lineBreakMode = .byTruncatingTail
        contentView.addSubview(label)
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    required init?(coder: NSCoder) { return nil }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        label.font = Self.font(for: traitCollection)
        updateAppearance()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = contentView.bounds
        focusBackground.frame = bounds.insetBy(dx: 3, dy: 5)
        label.frame = bounds.insetBy(dx: min(10, bounds.width / 4), dy: 3)
        let pixel = 1 / max(traitCollection.displayScale, 1)
        divider.frame = CGRect(x: bounds.maxX - pixel, y: 11, width: pixel, height: max(0, bounds.height - 22))
    }

    override var isHighlighted: Bool {
        didSet { updateAppearance() }
    }

    private func updateAppearance() {
        focusBackground.backgroundColor = isHighlighted ? KeyboardAppearance.pressed
            : (isCandidateFocused ? KeyboardAppearance.accentSoft : .clear)
        let extraContrast = traitCollection.accessibilityContrast == .high || UIAccessibility.shouldDifferentiateWithoutColor
        focusBackground.layer.borderWidth = extraContrast && isCandidateFocused ? 1.5 : 0
        focusBackground.layer.borderColor = KeyboardAppearance.ink.resolvedColor(with: traitCollection).cgColor
        accessibilityTraits = isCandidateFocused ? [.button, .selected] : .button
    }

    func setFocused(_ focused: Bool) {
        isCandidateFocused = focused
        updateAppearance()
    }

    func configure(text: String, focused: Bool, divided: Bool = false) {
        divider.isHidden = !divided
        label.font = Self.font(for: traitCollection)
        label.text = text
        setFocused(focused)
        accessibilityLabel = text
    }
}

// Older Xcode versions don't include UIScrollEdgeEffect in their iOS SDK.
// On iOS 26 keep the edge blur from swallowing the entire suggestion strip.
extension UIScrollView {
    func hideKeyboardScrollEdges() {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            topEdgeEffect.isHidden = true
            bottomEdgeEffect.isHidden = true
            leftEdgeEffect.isHidden = true
            rightEdgeEffect.isHidden = true
        }
        #endif
    }
}
