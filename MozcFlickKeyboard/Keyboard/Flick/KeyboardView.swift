// KeyboardView.swift
// MozcFlickKeyboard — 12キー全体を配置するキーボード本体 View。
//
// 責務:
//  - KeyLayout のデータに基づき FlickKeyButton を AutoLayout（UIStackView グリッド）で配置する。
//  - 入力モード（ひらがな/カタカナ/英字/数字/記号）切替でレイアウトを再構築する。
//  - トグル入力 ON/OFF・フリックのみ ON/OFF 設定を反映する。
//  - キー押下を解釈し、KeyboardActionDelegate へ通知する（エンジンは直接持たない）。
//  - ConversionResult / 候補を受けて上部の CandidateBarView を再描画する。
//
// 画面サイズ対応:
//  - UIStackView の等分割で iPhone SE〜大型まで破綻しない。SafeArea は KeyboardViewController 側で考慮済み。

import UIKit
import MozcFlickShared // 追加: 共有フレームワークの型を利用

/// キーボード拡張内の表示専用パレット。入力ロジックから独立させる。
enum KeyboardAppearance {
    private static func adaptive(_ light: UInt32, _ dark: UInt32) -> UIColor {
        UIColor { traits in
            let value = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat((value >> 16) & 0xff) / 255,
                           green: CGFloat((value >> 8) & 0xff) / 255,
                           blue: CGFloat(value & 0xff) / 255, alpha: 1)
        }
    }

    static let canvas = adaptive(0xD1D4DA, 0x212124)
    static let surface = canvas
    static let key = adaptive(0xFFFFFF, 0x626266)
    static let utilityKey = adaptive(0xB0B5BF, 0x404044)
    static let ink = adaptive(0x000000, 0xFFFFFF)
    static let secondaryInk = adaptive(0x44464C, 0xD1D1D6)
    static let accent = adaptive(0x0053B8, 0x80BCFF)
    static let accentFill = adaptive(0x0069DF, 0x0066D9)
    static let accentPressed = adaptive(0x0052B5, 0x004DAB)
    static let accentSoft = adaptive(0xECEEF2, 0x454549)
    static let pressed = adaptive(0xAEB3BD, 0x707075)
    static let border = adaptive(0x747781, 0x9A9A9F)

    @MainActor static func styleButton(_ button: UIButton, title: String, symbol: String? = nil,
                            prominent: Bool = false, compact: Bool = false) {
        var config = UIButton.Configuration.plain()
        config.title = title
        config.image = symbol.flatMap { UIImage(systemName: $0) }
        config.imagePadding = compact ? 4 : 10
        config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(
            pointSize: compact ? 12 : 18, weight: .medium)
        config.baseForegroundColor = prominent ? .white : (compact ? accent : ink)
        config.titleLineBreakMode = compact ? .byTruncatingTail : .byWordWrapping
        config.background.backgroundColor = prominent ? accentFill : (compact ? accentSoft : key)
        config.background.cornerRadius = compact ? 9 : 13
        config.cornerStyle = .fixed
        config.contentInsets = NSDirectionalEdgeInsets(top: compact ? 4 : 12,
                                                       leading: compact ? 8 : 16,
                                                       bottom: compact ? 4 : 12,
                                                       trailing: compact ? 8 : 16)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = UIFontMetrics(forTextStyle: compact ? .footnote : .body).scaledFont(
                for: .systemFont(ofSize: compact ? 13 : 17, weight: compact ? .semibold : .regular),
                maximumPointSize: compact ? 15 : 22)
            return attributes
        }
        button.configuration = config
        button.accessibilityLabel = title
        button.layer.cornerCurve = .continuous
    }
}

/// The normal globe lives on the key grid. A full-screen question or the
/// expanded candidate list must not trap users on an older iPhone.
private final class OverlayGlobeButton: UIButton {
    var advance: (() -> Void)?

    override func accessibilityActivate() -> Bool {
        guard let advance else { return false }
        advance()
        return true
    }
}

final class KeyboardView: UIView {

    /// 入力イベントの通知先。KeyboardViewController が実装する。
    weak var actionDelegate: KeyboardActionDelegate?
    var onInputModeList: ((UIView, UIEvent) -> Void)?
    @objc private func showInputModeList(_ sender: UIView, event: UIEvent?) {
        if let event { onInputModeList?(sender, event) }
    }
    private func wireGlobe(_ button: FlickKeyButton) {
        if button.keyDefinition.action == .nextKeyboard {
            button.onAccessibilityActivate = { [weak self] in self?.actionDelegate?.keyboardDidTapNextKeyboard() }
            button.addTarget(self, action: #selector(showInputModeList(_:event:)), for: .allTouchEvents)
        }
    }

    /// トグル入力 ON/OFF。
    var toggleInputEnabled = true
    /// フリックのみ入力 ON/OFF（中央タップは入力し、連打トグルを無効化）。
    var flickOnlyEnabled = true
    /// 触覚フィードバック ON/OFF。
    var hapticsEnabled = true {
        didSet { applyHapticsSetting() }
    }

    /// 現在の入力モード。
    private(set) var inputMode: InputMode = .hiragana
    private var needsGlobe = true
    private var keyboardType: UIKeyboardType = .default
    private var previousSize: CGSize = .zero

    func setNeedsInputModeSwitchKey(_ needed: Bool) {
        guard needed != needsGlobe else { return }
        needsGlobe = needed
        updateOverlayGlobe()
        rebuildKeys()
    }

    func setKeyboardType(_ type: UIKeyboardType) {
        guard type != keyboardType else { return }
        let before = shortcuts
        keyboardType = type
        if before != shortcuts { rebuildKeys() }
    }

    /// Host-specific shortcuts do not belong in a private research answer.
    private var shortcuts: [String] {
        guard inputMode == .alphabet, surface != .draft else { return [] }
        switch keyboardType {
        case .emailAddress: return ["@", "."]
        case .URL: return [".", "/"]
        case .twitter: return ["@", "#"]
        case .webSearch: return ["."]
        default: return []
        }
    }

    private var shiftEnabled = false
    private var capsLocked = false
    private var lastShiftTap: TimeInterval = -.infinity
    private var manualShift = false
    var returnTitle = "改行" { didSet { if oldValue != returnTitle { updateKeyLabels() } } }
    var returnEnabled = true { didSet { if oldValue != returnEnabled { updateKeyLabels() } } }

    func updateCapitalization(_ uppercase: Bool) {
        guard !capsLocked, !manualShift, shiftEnabled != uppercase else { return }
        shiftEnabled = uppercase
        updateKeyLabels()
    }

    // MARK: - サブビュー

    /// 追加: 候補バーの上に置く「お天気分」質問／手動イベントバナー。既定は高さ0 + 非表示。
    let questionBanner = NarrativeQuestionBanner()
    private enum Surface { case typing, fullScreen, draft }
    private var surface: Surface = .typing

    /// 追加: バナーの高さ制約。質問なし=0。フル画面時は無効化して bannerFullScreenConstraint を使う。
    private var bannerHeightConstraint: NSLayoutConstraint?

    /// 追加: フル画面時にバナー下端を infoBar の上まで伸ばす制約。質問表示中のみ有効化する。
    private var bannerFullScreenConstraint: NSLayoutConstraint?
    private var candidateTop: NSLayoutConstraint?
    private var hiddenCandidateTop: NSLayoutConstraint?

    /// 追加: フル画面時に追加で確保する高さ（pt）。選択肢を大きく並べるため通常より背を高くする。
    static let bannerVisibleHeight: CGFloat = 60

    /// 追加: キーボード全体に必要な高さが変わったときに通知する。KeyboardViewController が高さ制約へ反映する。
    /// バナー非表示時は 0、表示時は bannerVisibleHeight を渡す。
    var onRequiredExtraHeightChanged: ((CGFloat) -> Void)?

    /// 上部候補バー。
    let candidateBar = CandidateBarView()

    /// 展開時の候補一覧（既定は非表示）。
    let candidateList = CandidateListView()

    /// 追加: 情報バー内の文言ラベル（予定・安否確認の質問文など）。
    private let infoLabel: UILabel = {
        let l = UILabel()
        l.font = UIFontMetrics(forTextStyle: .footnote).scaledFont(
            for: .systemFont(ofSize: 13, weight: .medium), maximumPointSize: 16)
        l.adjustsFontForContentSizeCategory = true
        l.numberOfLines = 2
        l.adjustsFontSizeToFitWidth = true
        l.minimumScaleFactor = 0.85
        l.textColor = KeyboardAppearance.secondaryInk
        l.textAlignment = .center
        l.text = ""
        return l
    }()

    /// 追加: 安否確認のチェックボタン。既定は非表示。押下で onCheck を呼ぶ。
    private let checkButton: UIButton = {
        let b = UIButton(type: .system)
        b.setContentHuggingPriority(.required, for: .horizontal)
        b.isHidden = true
        return b
    }()

    /// 追加: 最下層に表示する情報バー（文言ラベル + チェックボタン + 記録・情報メニュー）。入力欄には書かず表示のみ。
    private let toolsButton = UIButton(type: .system)
    private let taskCategoryButton = UIButton(type: .system)
    private let laterButton = UIButton(type: .system)
    private var categoryPromptID: UUID?
    private var categoryReceipt: (id: UUID, previous: String?)?
    private(set) var isShowingFooterQuestion = false
    var canOfferRoutineInFooter: Bool {
        toolsAvailable && surface == .typing && checkButton.isHidden && categoryPromptID == nil
    }
    private var footerSkipOption: QuestionOption?
    private var categoryMenuID = UUID()
    private var loadCategories: TaskCategoryMenu.Load?
    private var saveCategory: TaskCategoryMenu.Save?
    private var categoryHistoryReadOnly: Bool { !checkButton.isHidden || categoryPromptID != nil }
    private lazy var categoryBar: UIStackView = {
        let bar = UIStackView(arrangedSubviews: [taskCategoryButton, laterButton])
        bar.spacing = 8
        bar.isHidden = true
        taskCategoryButton.showsMenuAsPrimaryAction = true
        if #available(iOS 16.0, *) { taskCategoryButton.preferredMenuElementOrder = .fixed }
        taskCategoryButton.titleLabel?.adjustsFontSizeToFitWidth = true
        taskCategoryButton.titleLabel?.minimumScaleFactor = 0.75
        taskCategoryButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        laterButton.setTitle("あとで", for: .normal)
        laterButton.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        let minimum = laterButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 56)
        minimum.priority = UILayoutPriority(999) // allow the entire hidden stack to collapse
        minimum.isActive = true
        laterButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            if let option = self.footerSkipOption { self.onQuestionOption?(option) }
            else if self.isShowingFooterQuestion { self.onQuestionSnooze?() }
            else { self.dismissTaskCategory() }
        }, for: .touchUpInside)
        return bar
    }()
    private let overlayGlobe = OverlayGlobeButton(type: .system)
    private var displayedResult = ConversionResult.empty
    private var englishCandidates: [ConversionCandidate] = []
    var toolsAvailable = true {
        didSet {
            if !toolsAvailable { configureTaskCategories(load: nil, save: nil) }
            else { refreshToolsMenu() }
        }
    }

    private lazy var infoBar: UIStackView = {
        let s = UIStackView(arrangedSubviews: [overlayGlobe, infoLabel, categoryBar, checkButton, toolsButton])
        s.axis = .horizontal
        s.spacing = 8
        s.alignment = .center
        s.translatesAutoresizingMaskIntoConstraints = false
        return s
    }()

    /// 追加: チェックボタン押下時のコールバック。KeyboardViewController が設定する。
    var onCheck: (() -> Void)?

    /// 追加:「記録」ボタン押下時のコールバック。KeyboardViewController が手動イベントバナーを開く。
    var onRecordTap: (() -> Void)?

    /// 追加:「情報」ボタン押下時のコールバック。KeyboardViewController が Info ページを開く。
    var onInfoTap: (() -> Void)?

    // 追加: バナーのコールバックをそのまま controller へ中継する透過プロパティ群。
    //       KeyboardView は proxy を持たないため、これらは決して入力欄へ繋がらない。
    /// 追加: 選択肢タップの中継。
    var onQuestionOption: ((QuestionOption) -> Void)?
    /// 追加:「あとで」の中継。
    var onQuestionSnooze: (() -> Void)?
    /// 追加:「自由入力」開始の中継。
    var onFreeTextStart: (() -> Void)?
    /// 追加: 自由記述「決定」の中継。
    var onFreeTextCommit: (() -> Void)?
    /// 追加: 自由記述「キャンセル」の中継。
    var onFreeTextCancel: (() -> Void)?
    /// 追加: 手動イベント選択の中継。
    var onManualEvent: ((ManualEvent) -> Void)?
    /// 追加: Info ページ「閉じる」の中継。
    var onInfoClose: (() -> Void)?

    /// キー全体を縦に積む親スタック。
    private let rootStack: UIStackView = {
        let s = UIStackView()
        s.axis = .vertical
        s.distribution = .fillEqually
        s.spacing = 0
        s.translatesAutoresizingMaskIntoConstraints = false
        return s
    }()

    /// 現在配置されている FlickKeyButton 群。
    private var keyButtons: [FlickKeyButton] = []

    // MARK: - init

    override init(frame: CGRect) {
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) { return nil }

    private func setup() {
        translatesAutoresizingMaskIntoConstraints = false
        // The extension supports Japanese and Latin; don't mirror the rows
        // merely because the host application uses a right-to-left interface.
        semanticContentAttribute = .forceLeftToRight
        backgroundColor = KeyboardAppearance.canvas
        tintColor = KeyboardAppearance.accent
        KeyboardAppearance.styleButton(checkButton, title: "チェック", prominent: true, compact: true)

        overlayGlobe.isHidden = true
        overlayGlobe.setImage(UIImage(systemName: "globe"), for: .normal)
        overlayGlobe.tintColor = KeyboardAppearance.ink
        overlayGlobe.accessibilityLabel = "次のキーボード"
        overlayGlobe.advance = { [weak self] in self?.actionDelegate?.keyboardDidTapNextKeyboard() }
        overlayGlobe.addTarget(self, action: #selector(showInputModeList(_:event:)), for: .allTouchEvents)
        overlayGlobe.addAction(UIAction { [weak self] _ in
            guard let self, self.onInputModeList == nil else { return }
            self.overlayGlobe.advance?()
        }, for: .touchUpInside)

        toolsButton.tintColor = KeyboardAppearance.ink
        toolsButton.setPreferredSymbolConfiguration(UIImage.SymbolConfiguration(pointSize: 20, weight: .regular),
                                                    forImageIn: .normal)
        infoLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        // A required width on a hidden arranged subview conflicts with UIStackView's zero width.
        checkButton.setContentCompressionResistancePriority(UILayoutPriority(999), for: .horizontal)
        toolsButton.setImage(UIImage(systemName: "ellipsis.circle"), for: .normal)
        toolsButton.accessibilityLabel = "記録・情報"
        toolsButton.showsMenuAsPrimaryAction = true
        configureTaskCategories(load: nil, save: nil)
        toolsButton.widthAnchor.constraint(equalToConstant: 44).isActive = true

        candidateBar.translatesAutoresizingMaskIntoConstraints = false
        candidateList.translatesAutoresizingMaskIntoConstraints = false
        candidateList.isHidden = true

        questionBanner.translatesAutoresizingMaskIntoConstraints = false // 追加: バナーの AutoLayout 管理
        questionBanner.isHidden = true // 追加: 既定は非表示（質問なし）

        addSubview(questionBanner) // 追加: 候補バーの上へバナーを差し込む
        addSubview(candidateBar)
        addSubview(rootStack)
        addSubview(infoBar) // 追加: 最下層の情報バー
        // 追加: 候補一覧は展開時にキー領域を覆うため最前面に置く（rootStack より後に追加）。
        addSubview(candidateList)

        // Prefer 44pt accessories in portrait. In compact landscape keep
        // four rows of 44pt hit cells by compressing the two bars first.
        let globeWidth = overlayGlobe.widthAnchor.constraint(equalToConstant: 44)
        globeWidth.priority = UILayoutPriority(999)
        let footerHeight = infoBar.heightAnchor.constraint(equalToConstant: 44)
        footerHeight.priority = UILayoutPriority(775)
        let footerMinimum = infoBar.heightAnchor.constraint(greaterThanOrEqualToConstant: 34)
        footerMinimum.priority = UILayoutPriority(925)
        let candidateHeight = candidateBar.heightAnchor.constraint(equalToConstant: 44)
        candidateHeight.priority = UILayoutPriority(800)
        let candidateMinimum = candidateBar.heightAnchor.constraint(greaterThanOrEqualToConstant: 36)
        candidateMinimum.priority = UILayoutPriority(930)
        let gridMinimum = rootStack.heightAnchor.constraint(greaterThanOrEqualToConstant: 4 * 44)
        gridMinimum.priority = UILayoutPriority(900)

        checkButton.addAction(UIAction { [weak self] _ in self?.onCheck?() }, for: .touchUpInside)

        // 追加: バナーのコールバックを透過プロパティへ中継する（proxy へは一切繋がない）。
        questionBanner.onSelectOption = { [weak self] option in self?.onQuestionOption?(option) }
        questionBanner.onSnooze = { [weak self] in self?.onQuestionSnooze?() }
        questionBanner.onFreeTextStart = { [weak self] in self?.onFreeTextStart?() }
        questionBanner.onFreeTextCommit = { [weak self] in self?.onFreeTextCommit?() }
        questionBanner.onFreeTextCancel = { [weak self] in self?.onFreeTextCancel?() }
        questionBanner.onManualEvent = { [weak self] event in self?.onManualEvent?(event) }
        questionBanner.onInfoClose = { [weak self] in self?.onInfoClose?() } // 追加: Info ページ「閉じる」中継

        let selectCandidate: (ConversionCandidate) -> Void = { [weak self] candidate in
            guard let self, self.surface == .typing else { return }
            if !self.candidateList.isHidden { self.setCandidateListVisible(false) }
            self.actionDelegate?.keyboardDidSelectCandidate(id: candidate.id)
        }
        candidateBar.onSelect = selectCandidate
        candidateBar.onExpand = { [weak self] in
            guard let self else { return }
            self.setCandidateListVisible(self.candidateList.isHidden)
        }
        candidateList.onClose = { [weak self] in self?.setCandidateListVisible(false) }
        candidateList.onSelect = selectCandidate

        // 追加: バナー高さ制約を保持（既定0 = 非表示）。フル画面時は無効化する。
        let bh = questionBanner.heightAnchor.constraint(equalToConstant: 0)
        bannerHeightConstraint = bh

        // 追加: フル画面制約（バナー下端を infoBar の上まで伸ばす）。質問表示中のみ有効化するので既定は無効。
        let bf = questionBanner.bottomAnchor.constraint(equalTo: infoBar.topAnchor, constant: -3)
        bannerFullScreenConstraint = bf
        bf.isActive = false
        // Hidden views keep their constraints. Keep the hidden grid below the
        // keyboard top, not below an expanded banner (a negative-height grid).
        let normalTop = candidateBar.topAnchor.constraint(equalTo: questionBanner.bottomAnchor)
        candidateTop = normalTop
        hiddenCandidateTop = candidateBar.topAnchor.constraint(equalTo: topAnchor)

        NSLayoutConstraint.activate([
            // 追加: バナーを最上部にピン留め（候補バーの上）。
            questionBanner.topAnchor.constraint(equalTo: topAnchor),
            questionBanner.leadingAnchor.constraint(equalTo: leadingAnchor),
            questionBanner.trailingAnchor.constraint(equalTo: trailingAnchor),
            bh,

            // 変更: 候補バーの上端を topAnchor からバナーの下端へ付け替える。
            normalTop,
            candidateBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            candidateBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            candidateHeight, candidateMinimum,

            candidateList.topAnchor.constraint(equalTo: candidateBar.bottomAnchor),
            candidateList.leadingAnchor.constraint(equalTo: leadingAnchor),
            candidateList.trailingAnchor.constraint(equalTo: trailingAnchor),
            // 追加: 展開時にキー領域全体を覆うよう下端を親まで伸ばす（これが無いと高さが確保されず見えない）。
            candidateList.bottomAnchor.constraint(equalTo: infoBar.topAnchor),

            rootStack.topAnchor.constraint(equalTo: candidateBar.bottomAnchor),
            rootStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            // 変更: rootStack の下端を親からではなく infoBar の上に付け替える。
            rootStack.bottomAnchor.constraint(equalTo: infoBar.topAnchor),
            gridMinimum,

            // Preserve the original schedule, safety check and tools row beneath the keys.
            infoBar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            infoBar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            infoBar.bottomAnchor.constraint(equalTo: bottomAnchor),
            footerHeight, footerMinimum, globeWidth,
            overlayGlobe.heightAnchor.constraint(equalTo: infoBar.heightAnchor),
            toolsButton.heightAnchor.constraint(equalTo: infoBar.heightAnchor),
            categoryBar.heightAnchor.constraint(equalTo: infoBar.heightAnchor),
            checkButton.heightAnchor.constraint(equalTo: infoBar.heightAnchor),
        ])

        rebuildKeys()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if previousSize != .zero && previousSize != bounds.size { dismissKeyFeedback() }
        previousSize = bounds.size
    }

    func dismissKeyFeedback() {
        keyButtons.forEach { $0.dismissFeedback() }
    }

    var feedbackBounds: CGRect {
        let top = surface == .draft ? candidateBar.frame.minY : bounds.minY
        return CGRect(x: bounds.minX, y: top, width: bounds.width, height: max(0, bounds.maxY - top))
    }

    /// A slide may correct a QWERTY character but never trigger a different
    /// command (such as Delete, Return, or opening a research menu).
    func characterKey(at point: CGPoint) -> FlickKeyButton? {
        guard !rootStack.isHidden, candidateList.isHidden,
              let key = hitTest(point, with: nil) as? FlickKeyButton,
              key.isEnabled, case .input = key.keyDefinition.action else { return nil }
        return key
    }

    func setCursorTracking(_ tracking: Bool) {
        for key in keyButtons { key.setCursorTracking(tracking) }
    }

    private func updateOverlayGlobe() {
        overlayGlobe.isHidden = !needsGlobe || (surface != .fullScreen && candidateList.isHidden)
    }

    // MARK: - 公開 API（状態更新）

    func update(with result: ConversionResult) {
        let readingChanged = displayedResult.composition != result.composition
        displayedResult = result
        englishCandidates.removeAll()
        updateCandidates(resetScroll: readingChanged)
        updateKeyLabels()
    }

    func setEnglishSuggestions(_ words: [String]) {
        guard inputMode == .alphabet else { return }
        let candidates = words.enumerated().map {
            ConversionCandidate(id: "english:\($0.offset)", value: $0.element, reading: $0.element)
        }
        guard candidates != englishCandidates else { return }
        englishCandidates = candidates
        updateCandidates(resetScroll: true)
    }

    private func updateCandidates(resetScroll: Bool) {
        let candidates: [ConversionCandidate]
        let focused: String?
        if surface == .draft {
            // The controller appends directly to researchDraft. Don't offer
            // a stale host word or suggestion that cannot be selected here.
            candidates = []
            focused = nil
        } else if inputMode == .alphabet {
            candidates = englishCandidates
            focused = nil
        } else if inputMode == .hiragana || inputMode == .katakana {
            let result = displayedResult
            candidates = result.candidates
            focused = result.isConverting && result.segments.indices.contains(result.focusedSegment)
                ? result.segments[result.focusedSegment].selected.id : candidates.first?.id
        } else {
            candidates = []
            focused = nil
        }
        candidateBar.setCandidates(candidates, focused: focused, resetScroll: resetScroll)
        candidateList.setCandidates(candidates, focused: focused, resetScroll: resetScroll)
        if candidates.count < 2 && !candidateList.isHidden { setCandidateListVisible(false) }
    }

    private func updateKeyLabels() {
        let composing = surface != .draft && !displayedResult.composition.isEmpty
        let enterTitle = surface == .draft ? "改行" : returnTitle
        for button in keyButtons {
            switch button.keyDefinition.action {
            case let .input(text):
                button.setDisplayTitle(inputMode == .alphabet && shiftEnabled ? text.uppercased() : text)
            case .shift:
                button.setShift(enabled: shiftEnabled, locked: capsLocked)
            case .space:
                button.setDisplayTitle(composing ? "変換" : (inputMode == .alphabet ? "space" : "空白"))
            case .returnOrConfirm:
                button.isEnabled = composing || surface == .draft || returnEnabled
                button.alpha = button.isEnabled ? 1 : 0.45
                button.setReturn(title: composing ? "確定" : enterTitle,
                                 primary: button.isEnabled && (composing || enterTitle != "改行"))
            case .nextCandidate:
                button.isEnabled = composing
                button.alpha = button.isEnabled ? 1 : 0.45
            default: break
            }
        }
    }

    func setInputMode(_ mode: InputMode) {
        guard mode != inputMode else { return }
        inputMode = mode
        manualShift = false
        lastShiftTap = -.infinity
        englishCandidates.removeAll()
        setCandidateListVisible(false)
        updateCandidates(resetScroll: true)
        rebuildKeys()
    }

    /// 設定（トグル/フリックのみ/触覚）をまとめて反映する。
    func applySettings(toggleInput: Bool, flickOnly: Bool, haptics: Bool) {
        toggleInputEnabled = toggleInput
        flickOnlyEnabled = flickOnly
        hapticsEnabled = haptics
    }

    func setCandidateListVisible(_ visible: Bool) {
        let show = visible && surface == .typing
        if show { dismissKeyFeedback() }
        candidateList.isHidden = !show
        rootStack.accessibilityElementsHidden = show
        rootStack.isUserInteractionEnabled = !show
        candidateBar.setExpanded(show)
        updateOverlayGlobe()
    }

    /// Keep the history available without opening another editor over a footer prompt.
    func configureTaskCategories(load: TaskCategoryMenu.Load?, save: TaskCategoryMenu.Save?) {
        categoryMenuID = UUID()
        loadCategories = load
        saveCategory = save
        dismissTaskCategory()
        clearCategoryReceipt()
        refreshToolsMenu()
    }

    private func refreshToolsMenu() {
        let readOnly = categoryHistoryReadOnly
        var items: [UIMenuElement] = []
        if !readOnly {
            items.append(UIAction(title: "記録", image: UIImage(systemName: "square.and.pencil")) { [weak self] _ in
                guard let self, self.toolsAvailable, self.surface == .typing, !self.categoryHistoryReadOnly else { return }
                self.onRecordTap?()
            })
        }
        if let load = loadCategories, let save = saveCategory {
            let revision = categoryMenuID
            let sessions = UIDeferredMenuElement.uncached { [weak self] done in
                guard let self, self.categoryMenuID == revision, self.toolsAvailable,
                      self.surface == .typing else { done([]); return }
                load { [weak self] tasks in
                    guard let self, self.categoryMenuID == revision, self.toolsAvailable,
                          self.surface == .typing else { done([]); return }
                    done(TaskCategoryMenu.history(tasks, readOnly: readOnly || self.categoryHistoryReadOnly) { [weak self] target, code in
                        guard let self, self.categoryMenuID == revision, self.toolsAvailable,
                              self.surface == .typing, !self.categoryHistoryReadOnly else { return }
                        self.categoryResult(save(target, code), code: code, tag: target.displayTag)
                    })
                }
            }
            items.append(UIMenu(title: readOnly ? "作業の一覧" : "作業の分類",
                                image: UIImage(systemName: "tag"), children: [sessions]))
        }
        if !readOnly {
            items.append(UIAction(title: "情報", image: UIImage(systemName: "info.circle")) { [weak self] _ in
                guard let self, self.toolsAvailable, self.surface == .typing, !self.categoryHistoryReadOnly else { return }
                self.onInfoTap?()
            })
        }
        if #available(iOS 16.0, *) { toolsButton.preferredMenuElementOrder = .fixed }
        toolsButton.accessibilityLabel = readOnly ? "作業の一覧" : (loadCategories != nil ? "記録・作業の分類・情報" : "記録・情報")
        toolsButton.menu = UIMenu(children: items)
        toolsButton.isEnabled = toolsAvailable && surface == .typing && !items.isEmpty
    }

    /// The identity question is passive too. Long histories scroll in the native
    /// menu; on a compact phone the user never has to scroll just to defer.
    private func showFooterQuestion(_ question: PendingQuestion) {
        dismissTaskCategory()
        let promptID = UUID()
        categoryPromptID = promptID
        isShowingFooterQuestion = true
        let routine = question.kind == .weeklyRoutineCheck
        footerSkipOption = routine ? question.options.first(where: { $0.value == "routine_skip" }) : nil
        laterButton.setTitle(routine ? "見送る" : "あとで", for: .normal)
        refreshToolsMenu()
        UIView.performWithoutAnimation {
            taskCategoryButton.setTitle(routine ? "いつもの作業について" : "今のタスクは？", for: .normal)
            taskCategoryButton.layoutIfNeeded()
        }
        taskCategoryButton.accessibilityHint = question.prompt
        laterButton.accessibilityHint = routine ? "今回は回答しません" : "タスクの確認をあとにします"
        taskCategoryButton.menu = UIMenu(title: question.prompt, children: question.options.map { option in
            let text = TaskCategoryMenu.caption(option.label, key: option.value)
            return UIAction(title: text.title, subtitle: text.subtitle) { [weak self] _ in
                guard let self, self.categoryPromptID == promptID else { return }
                self.onQuestionOption?(option)
            }
        })
        infoLabel.isHidden = true
        categoryBar.isHidden = false
    }

    /// Only the existing footer changes. Keys, candidates, marked text and the
    /// next-keyboard switch remain usable whether or not a category is chosen.
    func offerTaskCategory(confirmed candidate: ProposalCandidate, value: String, owner: String, now: Date = Date()) {
        dismissTaskCategory()
        guard toolsAvailable, surface == .typing, checkButton.isHidden, let save = saveCategory,
              let target = TaskCategoryTarget(confirmed: candidate, value: value, owner: owner, now: now),
              let expiry = candidate.question.expiresAt else { return }
        let promptID = UUID()
        categoryPromptID = promptID
        refreshToolsMenu()
        UIView.performWithoutAnimation {
            taskCategoryButton.setTitle("作業の種類を選ぶ", for: .normal)
            taskCategoryButton.layoutIfNeeded()
        }
        taskCategoryButton.accessibilityHint = "分類はあとから変更できます"
        laterButton.accessibilityHint = "作業は未分類のまま記録されます"
        let title = "\(target.title)（\(target.displayTag)）"
        taskCategoryButton.menu = UIMenu(title: title, children: TaskCategoryMenu.choices(for: target) { [weak self] code in
            guard let self, self.categoryPromptID == promptID else { return }
            self.dismissTaskCategory()
            self.categoryResult(save(target, code), code: code, tag: target.displayTag)
        })
        infoLabel.isHidden = true
        categoryBar.isHidden = false
        DispatchQueue.main.asyncAfter(deadline: .now() + expiry.timeIntervalSince(now)) { [weak self] in
            if self?.categoryPromptID == promptID { self?.dismissTaskCategory() }
        }
    }

    func dismissTaskCategory() {
        guard categoryPromptID != nil else { return }
        categoryPromptID = nil
        isShowingFooterQuestion = false
        footerSkipOption = nil
        laterButton.setTitle("あとで", for: .normal)
        refreshToolsMenu()
        taskCategoryButton.menu = nil
        categoryBar.isHidden = true
        infoLabel.isHidden = false
    }

    private func categoryResult(_ saved: Bool, code: String, tag: String) {
        let label = ResearchActivityCatalog.categories.lazy.flatMap(\.activities).first { $0.value == code }?.label
        let success = label.map { "\($0)（\(tag)）で保存しました" } ?? "\(tag) を未分類に戻しました"
        let message = saved ? success : "分類を保存できませんでした。メニューから再試行できます"
        // A rapid second edit should replace the first receipt, not restore it
        // later as if it were the user's schedule.
        clearCategoryReceipt()
        let id = UUID()
        categoryReceipt = (id, infoLabel.text)
        infoLabel.text = message
        UIAccessibility.post(notification: .announcement, argument: message)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            if self?.categoryReceipt?.id == id { self?.clearCategoryReceipt() }
        }
    }

    private func clearCategoryReceipt() {
        guard let receipt = categoryReceipt else { return }
        categoryReceipt = nil
        infoLabel.text = receipt.previous
    }

    /// 追加: 最下層の情報バーに文言を設定する（表示のみ）。
    func setInfoText(_ text: String) {
        categoryReceipt = nil
        infoLabel.text = text
    }

    /// 追加: 安否確認のチェック表示にする（質問文 + チェックボタン表示）。
    func setCheckPrompt(_ text: String) {
        dismissTaskCategory()
        setInfoText(text)
        infoLabel.textColor = KeyboardAppearance.ink
        if checkButton.isHidden {
            checkButton.isHidden = false
            refreshToolsMenu()
        }
    }

    /// 追加: 安否確認のチェック表示を解除する（通常の情報表示へ戻す）。
    func clearCheckPrompt() {
        infoLabel.textColor = KeyboardAppearance.secondaryInk
        if !checkButton.isHidden {
            checkButton.isHidden = true
            refreshToolsMenu()
        }
    }

    func showQuestion(_ pending: PendingQuestion, isPreview: Bool = false) {
        if pending.kind == .weeklyRoutineCheck {
            // Never take over the keyboard or interrupt another prompt or safety check.
            if !isPreview && canOfferRoutineInFooter { showFooterQuestion(pending) }
            return
        }
        if !isPreview, pending.kind == .taskCheck, pending.context.externalTrigger == "server-v2",
           pending.unclassifiedTaskIDs != nil, !pending.allowFreeText, !pending.options.isEmpty,
           surface == .typing, checkButton.isHidden, saveCategory != nil {
            showFooterQuestion(pending)
            return
        }
        questionBanner.showQuestion(pending, isPreview: isPreview)
        showSurface(.fullScreen)
    }

    func showQuestionOptions(prompt: String, options: [QuestionOption], allowFreeText: Bool, showSnooze: Bool = true) {
        questionBanner.showOptions(prompt: prompt, options: options, allowFreeText: allowFreeText, showSnooze: showSnooze)
        showSurface(.fullScreen)
    }

    func hideQuestion() {
        if surface == .typing {
            // The in-progress conversion, including any expanded candidate list,
            // must survive both selection and deferral of a footer prompt.
            dismissTaskCategory()
            return
        }
        questionBanner.clear()
        showSurface(.typing)
    }

    func showManualEventPicker() {
        questionBanner.showManualEvents()
        showSurface(.fullScreen)
    }

    func showInfo(text: String) {
        questionBanner.showInfo(text: text)
        showSurface(.fullScreen)
    }

    func setResearchDraft(_ text: String) {
        questionBanner.updateFreeTextDraft(text)
    }

    func setResearchFreeTextMode(_ on: Bool) {
        questionBanner.setFreeTextMode(on)
        showSurface(on ? .draft : .fullScreen)
    }

    /// Hidden views still participate in Auto Layout. Never anchor the hidden
    /// grid below a full-height panel: that would give it a negative height.
    /// Returning from a 60pt draft also needs to reset the old height to zero.
    private func showSurface(_ next: Surface) {
        if next != .typing { dismissTaskCategory() }
        let oldShortcuts = shortcuts
        let wasDraft = surface == .draft
        surface = next
        dismissKeyFeedback()
        setCandidateListVisible(false)
        questionBanner.isHidden = next == .typing
        refreshToolsMenu()
        candidateBar.isHidden = next == .fullScreen
        rootStack.isHidden = next == .fullScreen

        if next == .fullScreen {
            candidateTop?.isActive = false
            hiddenCandidateTop?.isActive = true
            bannerHeightConstraint?.isActive = false
            bannerFullScreenConstraint?.isActive = true
        } else {
            bannerFullScreenConstraint?.isActive = false
            bannerHeightConstraint?.constant = next == .draft ? Self.bannerVisibleHeight : 0
            bannerHeightConstraint?.isActive = true
            hiddenCandidateTop?.isActive = false
            candidateTop?.isActive = true
        }
        if oldShortcuts != shortcuts { rebuildKeys() }
        if wasDraft != (next == .draft) {
            updateCandidates(resetScroll: true)
            updateKeyLabels()
        }
        onRequiredExtraHeightChanged?(next == .typing ? 0 : Self.bannerVisibleHeight)
        // Full-screen and draft have the same outer height. Invalidate the
        // container even when the host has no resize to trigger a layout pass.
        setNeedsLayout()
    }

    // MARK: - キー構築（データ駆動）

    private var usesKanaGrid: Bool { inputMode == .hiragana || inputMode == .katakana }

    /// Preserve KeyLayout as the source of all mode and input actions. Only
    /// adapt the bottom row for the host field and a system-provided globe.
    private func adaptedRow(_ row: [KeyDefinition]) -> [KeyDefinition] {
        guard row.first?.row == KeyLayout.rowCount - 1 else { return row }
        var result: [KeyDefinition] = []
        func append(_ label: String, _ action: KeyAction) {
            result.append(KeyDefinition(label: label, action: action, row: KeyLayout.rowCount - 1, column: result.count))
        }
        for key in row {
            if key.action == .nextKeyboard && !needsGlobe {
                // On a kana grid the slot can't simply disappear. Use the
                // existing symbols page, reachable in one tap instead of two.
                if usesKanaGrid { append("#+=", .setInputMode(.symbol)) }
                continue
            }
            if key.action == .returnOrConfirm {
                for text in shortcuts { append(text, .input(text)) }
            }
            append(key.label, key.action)
        }
        return result
    }

    private func keyWeight(_ def: KeyDefinition) -> CGFloat {
        if usesKanaGrid {
            return def.column == 0 || def.column == KeyLayout.columnCount - 1 ? 0.82 : 1
        }
        if def.row == 3 {
            switch def.action {
            case .space: return (needsGlobe ? 3.8 : 4.95) - CGFloat(shortcuts.count) * 0.85
            case .returnOrConfirm: return 1.95
            case .nextKeyboard: return 1.15
            case .input: return 1
            default: return 1.25
            }
        }
        if def.row == 2 && (def.column == 0 || def.action == .backspace) {
            return inputMode == .alphabet ? 1.5 : 1.2
        }
        return 1
    }

    private func rebuildKeys() {
        dismissKeyFeedback()
        rootStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        keyButtons.removeAll(keepingCapacity: true)
        let layout = KeyLayout.layout(for: inputMode)
        for row in 0..<KeyLayout.rowCount {
            let rowStack = UIStackView()
            rowStack.axis = .horizontal
            rowStack.distribution = .fill
            rowStack.spacing = 0
            rowStack.semanticContentAttribute = .forceLeftToRight
            rootStack.addArrangedSubview(rowStack)

            // The second QWERTY row sits exactly half a key in from each side.
            let indented = row == 1 && inputMode == .alphabet
            if indented { addHalfKey(to: rowStack) }
            var first: (button: FlickKeyButton, weight: CGFloat)?
            for def in adaptedRow(layout.filter { $0.row == row }) {
                let button = FlickKeyButton(keyDefinition: def)
                button.delegate = self
                button.usesCompactCaps = !usesKanaGrid
                button.hapticsEnabled = hapticsEnabled
                button.displaysKatakana = inputMode == .katakana
                button.isRepeatable = def.action == .backspace
                button.accessibilityIdentifier = "keyboard.key.\(inputMode.rawValue).\(def.row).\(def.column)"
                wireGlobe(button)
                keyButtons.append(button)
                rowStack.addArrangedSubview(button)
                let weight = keyWeight(def)
                if let first {
                    button.widthAnchor.constraint(equalTo: first.button.widthAnchor,
                                                  multiplier: weight / first.weight).isActive = true
                } else {
                    first = (button, weight)
                }
            }
            if indented { addHalfKey(to: rowStack) }
        }
        updateKeyLabels()
        // The globe and field shortcuts can change without a bounds change.
        // Ask the owner of the grid anchors to reflow the replacement rows.
        setNeedsLayout()
    }

    private func addHalfKey(to row: UIStackView) {
        let spacer = UIView()
        spacer.isUserInteractionEnabled = false
        row.addArrangedSubview(spacer)
        spacer.widthAnchor.constraint(equalTo: rootStack.widthAnchor, multiplier: 0.05).isActive = true
    }

    private func applyHapticsSetting() {
        for b in keyButtons { b.hapticsEnabled = hapticsEnabled }
        // 追加: 候補バー/一覧の選択フィードバックにも伝播（Full Access 無しのエラーログ抑制）。
        candidateBar.hapticsEnabled = hapticsEnabled
        candidateList.hapticsEnabled = hapticsEnabled
    }

    // MARK: - アクション解釈

    /// キー定義 + フリック方向を delegate 通知へ変換する。
    private func handle(_ def: KeyDefinition, direction: FlickDirection) {
        switch def.action {
        case let .kana(id):
            emitKana(kanaKeyID: id, direction: direction)

        case let .input(text):
            let output = inputMode == .alphabet && shiftEnabled ? text.uppercased() : text
            lastShiftTap = -.infinity
            if !capsLocked { shiftEnabled = false; manualShift = false }
            actionDelegate?.keyboardDidInput(kana: output)
            updateKeyLabels()

        case .shift:
            let now = ProcessInfo.processInfo.systemUptime
            if capsLocked {
                capsLocked = false
                shiftEnabled = false
                lastShiftTap = -.infinity
            } else if now - lastShiftTap < 0.35 {
                capsLocked = true
                shiftEnabled = true
                lastShiftTap = -.infinity
            } else {
                shiftEnabled.toggle()
                lastShiftTap = now
            }
            manualShift = true
            updateKeyLabels()

        case .toggleDakuten:
            actionDelegate?.keyboardDidToggleDakuten()

        case .backspace:
            actionDelegate?.keyboardDidDeleteBackward()

        case .space:
            actionDelegate?.keyboardDidInputSpace()

        case .returnOrConfirm:
            actionDelegate?.keyboardDidTapReturn()

        case .nextKeyboard:
            if onInputModeList == nil { actionDelegate?.keyboardDidTapNextKeyboard() }

        case .switchInputMode:
            let newMode = inputMode.next
            setInputMode(newMode)
            actionDelegate?.keyboardDidChangeInputMode(newMode)

        case let .setInputMode(mode):
            setInputMode(mode)
            actionDelegate?.keyboardDidChangeInputMode(mode)

        case .nextCandidate:
            actionDelegate?.keyboardDidRequestConversion()

        case .cursorLeft:
            actionDelegate?.keyboardDidMoveCursor(by: -1)

        case .cursorRight:
            actionDelegate?.keyboardDidMoveCursor(by: 1)
        }
    }

    /// かな入力を方向から文字へ解決し delegate へ通知する。
    /// トグル入力は InputState 側で行うため、ここでは方向つきの「かなキーID + 方向」を解決した文字を渡す。
    private func emitKana(kanaKeyID: String, direction: FlickDirection) {
        guard let key = KanaTable.key(for: kanaKeyID) else { return }
        var kana = key.character(for: direction) ?? key.character(for: .center) ?? ""
        if kana.isEmpty { return }
        // カタカナモードは表示・入力ともカタカナへ寄せる。
        if inputMode == .katakana {
            kana = KanaTransform.toKatakana(kana)
        }
        actionDelegate?.keyboardDidPressKey(keyID: kanaKeyID, direction: "\(direction)") // 追加: 生キー操作を通知（ログ用）
        actionDelegate?.keyboardDidInputKey(keyID: kanaKeyID, direction: direction)
    }
}

// MARK: - FlickKeyButtonDelegate

extension KeyboardView: FlickKeyButtonDelegate {

    func flickKeyButton(_ button: FlickKeyButton, didActivate direction: FlickDirection) {
        handle(button.keyDefinition, direction: direction)
    }

    func flickKeyButtonWillBeginCursorControl(_ button: FlickKeyButton) -> Bool {
        actionDelegate?.keyboardWillBeginCursorControl() ?? false
    }

    func flickKeyButton(_ button: FlickKeyButton, didMoveCursorBy offset: Int) {
        actionDelegate?.keyboardDidMoveCursor(by: offset)
    }

    func flickKeyButtonDidRepeat(_ button: FlickKeyButton) {
        // 現状はバックスペースのみリピート対象。
        if case .backspace = button.keyDefinition.action {
            actionDelegate?.keyboardDidDeleteBackward()
        }
    }
}
