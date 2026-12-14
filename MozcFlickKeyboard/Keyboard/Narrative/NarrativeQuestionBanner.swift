// NarrativeQuestionBanner.swift
// MozcFlickKeyboard — 追加: 「お天気分」micro-diary の質問／手動イベントを候補バー上部に出すバナー View。
//
// 責務:
//  - PendingQuestion を受けて質問文ラベル + 選択肢ボタン（縦スクロール）+「あとで」+「自由入力」を表示する。
//  - 自由記述モードでは researchDraft の表示 +「決定」/「キャンセル」を出す（textDocumentProxy には一切触れない）。
//  - infoBar「記録」から呼ばれる手動イベントモードでは ManualEvent.allCases のボタンを出す。
//  - 操作はすべてクロージャで KeyboardView 経由 KeyboardViewController へ通知する（proxy への配線を構造的に持たない）。
//
// 高さ制御: このバナー自身は高さを持たず、親（KeyboardView）が非表示・全面・下書きの高さを切り替える。

import UIKit // 追加: UIKit の View を構成する
import MozcFlickShared // 追加: PendingQuestion / QuestionOption / ManualEvent など共有型を使う

/// 追加: 質問・手動イベントを表示する候補バー上部バナー。
final class NarrativeQuestionBanner: UIView {

    // MARK: - コールバック（KeyboardView がまとめて受ける。proxy へは決して繋がない）

    /// 追加: 選択肢がタップされた。
    var onSelectOption: ((QuestionOption) -> Void)?
    /// 追加:「あとで」がタップされた。
    var onSnooze: (() -> Void)?
    /// 追加:「自由入力」がタップされ研究入力モードを開始する。
    var onFreeTextStart: (() -> Void)?
    /// 追加: 自由記述の「決定」がタップされた。
    var onFreeTextCommit: (() -> Void)?
    /// 追加: 自由記述の「キャンセル」がタップされた。
    var onFreeTextCancel: (() -> Void)?
    /// 追加: 手動イベントボタンがタップされた。
    var onManualEvent: ((ManualEvent) -> Void)?
    /// 追加: Info ページの「閉じる」がタップされた。
    var onInfoClose: (() -> Void)?

    // MARK: - サブビュー（質問モード）

    /// 追加: 質問文の左に出す見出しアイコン（「お天気分」らしく天気マークを大きく出す）。
    private let headerIcon: UIImageView = {
        let v = UIImageView()
        v.contentMode = .scaleAspectFit
        v.tintColor = KeyboardAppearance.accent
        return v
    }()

    private let promptLabel: UILabel = {
        let l = UILabel()
        l.font = .preferredFont(forTextStyle: .headline)
        l.adjustsFontForContentSizeCategory = true
        l.textColor = KeyboardAppearance.ink
        l.numberOfLines = 0
        l.accessibilityTraits = .header
        l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return l
    }()

    /// Manual record and information panels can always be left without
    /// choosing a response. For actual questions, use the existing snooze policy.
    private let dismissButton = UIButton(type: .system)

    /// 追加: read-only 候補を実質問と取り違えないための表示。
    private let previewBadge: UILabel = {
        let l = UILabel()
        l.text = "プレビュー"
        l.font = .systemFont(ofSize: 12, weight: .bold)
        l.textColor = .white
        l.backgroundColor = KeyboardAppearance.accentFill
        l.textAlignment = .center
        l.layer.cornerRadius = 8
        l.layer.masksToBounds = true
        l.isHidden = true
        return l
    }()

    /// 追加: 見出しアイコン + 質問文を横に並べるスタック。
    private lazy var headerStack: UIStackView = {
        let s = UIStackView(arrangedSubviews: [headerIcon, previewBadge, promptLabel, dismissButton])
        s.axis = .horizontal
        s.spacing = 10
        s.alignment = .center
        return s
    }()

    /// 変更: 選択肢ボタンを並べる ScrollView。フル画面表示なので縦スクロールにする。
    private let optionsScroll: UIScrollView = {
        let s = UIScrollView()
        s.showsHorizontalScrollIndicator = false
        s.showsVerticalScrollIndicator = true
        s.contentInsetAdjustmentBehavior = .never
        s.hideKeyboardScrollEdges()
        return s
    }()

    /// 変更: 選択肢ボタン +「あとで」+「自由入力」を並べるスタック。フル画面なので縦並び・横幅いっぱい。
    private let optionsStack: UIStackView = {
        let s = UIStackView()
        s.axis = .vertical // 変更: horizontal → vertical（フル画面で大きなボタンを縦に並べる）
        s.spacing = 6 // コンパクトな画面でも選択肢の余白を揃える
        s.alignment = .fill
        s.isLayoutMarginsRelativeArrangement = true
        s.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 8, leading: 12, bottom: 12, trailing: 12)
        return s
    }()

    // MARK: - サブビュー（自由記述モード）

    private let draftLabel: UILabel = {
        let l = UILabel()
        l.font = UIFontMetrics(forTextStyle: .body).scaledFont(
            for: .systemFont(ofSize: 17), maximumPointSize: 21)
        l.adjustsFontForContentSizeCategory = true
        l.lineBreakMode = .byTruncatingHead
        l.textColor = KeyboardAppearance.ink
        l.accessibilityHint = "回答の下書き"
        return l
    }()

    private let commitButton = UIButton(type: .system)
    private let cancelButton = UIButton(type: .system)

    /// 追加: 自由記述モードの横スタック（ラベル + 決定 + キャンセル）。
    private lazy var freeTextStack: UIStackView = {
        let s = UIStackView(arrangedSubviews: [draftLabel, commitButton, cancelButton])
        s.axis = .horizontal
        s.spacing = 8
        s.alignment = .center
        return s
    }()

    // MARK: - init

    override init(frame: CGRect) {
        super.init(frame: frame)
        setup() // 追加: サブビュー構築
    }

    required init?(coder: NSCoder) { return nil } // 追加: Storyboard 非対応

    /// 追加: サブビューと制約を構築する。
    private func setup() {
        translatesAutoresizingMaskIntoConstraints = false // 追加: AutoLayout 管理
        backgroundColor = KeyboardAppearance.surface
        tintColor = KeyboardAppearance.accent
        KeyboardAppearance.styleButton(commitButton, title: "決定", prominent: true, compact: true)
        KeyboardAppearance.styleButton(cancelButton, title: "キャンセル", compact: true)
        draftLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        draftLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for button in [commitButton, cancelButton] {
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.setContentCompressionResistancePriority(UILayoutPriority(999), for: .horizontal)
            button.heightAnchor.constraint(equalToConstant: 44).isActive = true
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        }
        dismissButton.isHidden = true
        dismissButton.setContentHuggingPriority(.required, for: .horizontal)
        dismissButton.setContentCompressionResistancePriority(UILayoutPriority(999), for: .horizontal)
        dismissButton.addAction(UIAction { [weak self] _ in self?.onInfoClose?() }, for: .touchUpInside)

        // Put the entire heading in the scrollable content. A seven-line
        // activity summary or a long question can no longer push the buttons
        // out of the available area, even at accessibility text sizes.
        optionsScroll.translatesAutoresizingMaskIntoConstraints = false
        optionsStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(optionsScroll)
        optionsScroll.addSubview(optionsStack)
        optionsStack.addArrangedSubview(headerStack)
        optionsStack.setCustomSpacing(10, after: headerStack)

        freeTextStack.translatesAutoresizingMaskIntoConstraints = false
        freeTextStack.isHidden = true
        addSubview(freeTextStack)
        commitButton.addTarget(self, action: #selector(commitTapped), for: .touchUpInside)
        cancelButton.addTarget(self, action: #selector(cancelTapped), for: .touchUpInside)

        // A hidden UIStackView child receives a required width of zero.
        let badgeWidth = previewBadge.widthAnchor.constraint(greaterThanOrEqualToConstant: 76)
        badgeWidth.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            headerIcon.widthAnchor.constraint(equalToConstant: 26),
            headerIcon.heightAnchor.constraint(equalToConstant: 26),
            badgeWidth,
            previewBadge.heightAnchor.constraint(equalToConstant: 24),
            dismissButton.heightAnchor.constraint(equalToConstant: 44),
            optionsScroll.topAnchor.constraint(equalTo: topAnchor),
            optionsScroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            optionsScroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            optionsScroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            optionsStack.leadingAnchor.constraint(equalTo: optionsScroll.contentLayoutGuide.leadingAnchor),
            optionsStack.trailingAnchor.constraint(equalTo: optionsScroll.contentLayoutGuide.trailingAnchor),
            optionsStack.topAnchor.constraint(equalTo: optionsScroll.contentLayoutGuide.topAnchor),
            optionsStack.bottomAnchor.constraint(equalTo: optionsScroll.contentLayoutGuide.bottomAnchor),
            optionsStack.widthAnchor.constraint(equalTo: optionsScroll.frameLayoutGuide.widthAnchor),
            freeTextStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            freeTextStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            freeTextStack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    // MARK: - 公開 API

    func showQuestion(_ pending: PendingQuestion, isPreview: Bool = false) {
        setFreeTextMode(false)
        previewBadge.isHidden = !isPreview
        dismissButton.isHidden = true
        promptLabel.text = pending.prompt
        headerIcon.image = UIImage(systemName: headerIconName(for: pending.kind))
        rebuildOptionButtons(options: pending.options, allowFreeText: pending.allowFreeText && !isPreview,
                             showSnooze: true)
    }

    func showOptions(prompt: String, options: [QuestionOption], allowFreeText: Bool, showSnooze: Bool) {
        setFreeTextMode(false)
        dismissButton.isHidden = true
        promptLabel.text = prompt
        rebuildOptionButtons(options: options, allowFreeText: allowFreeText && previewBadge.isHidden,
                             showSnooze: showSnooze)
    }

    func showManualEvents() {
        setFreeTextMode(false)
        previewBadge.isHidden = true
        promptLabel.text = "記録する行動を選んでください"
        headerIcon.image = UIImage(systemName: "square.and.pencil")
        KeyboardAppearance.styleButton(dismissButton, title: "キャンセル", compact: true)
        dismissButton.isHidden = false
        rebuildManualButtons()
    }

    func showInfo(text: String) {
        setFreeTextMode(false)
        previewBadge.isHidden = true
        promptLabel.text = "活動情報"
        headerIcon.image = UIImage(systemName: "figure.walk")
        KeyboardAppearance.styleButton(dismissButton, title: "閉じる", compact: true)
        dismissButton.isHidden = false
        clearOptionButtons()

        let summary = UILabel()
        summary.text = text
        summary.font = .preferredFont(forTextStyle: .body)
        summary.adjustsFontForContentSizeCategory = true
        summary.numberOfLines = 0
        summary.lineBreakMode = .byCharWrapping
        summary.textColor = KeyboardAppearance.ink
        optionsStack.addArrangedSubview(summary)
    }

    func setFreeTextMode(_ on: Bool) {
        optionsScroll.isHidden = on
        freeTextStack.isHidden = !on
        if !on {
            draftLabel.text = nil
            draftLabel.accessibilityLabel = nil
        }
    }

    func updateFreeTextDraft(_ text: String) {
        // Keep the most recently typed end visible; the stored text is unchanged.
        draftLabel.textColor = text.isEmpty ? KeyboardAppearance.secondaryInk : KeyboardAppearance.ink
        draftLabel.text = text.isEmpty ? "入力してください" : text.replacingOccurrences(of: "\n", with: "↵")
        draftLabel.accessibilityLabel = text.isEmpty ? "入力してください" : text
    }

    func clear() {
        promptLabel.text = nil
        headerIcon.image = nil
        previewBadge.isHidden = true
        dismissButton.isHidden = true
        setFreeTextMode(false)
        clearOptionButtons()
    }

    // MARK: - ボタン構築（動的）

    private func clearOptionButtons() {
        for view in optionsStack.arrangedSubviews where view !== headerStack {
            view.removeFromSuperview()
        }
        optionsScroll.setContentOffset(.zero, animated: false)
    }

    /// 追加: 選択肢ボタン群 +「あとで」+（許可時）「自由入力」を作る。
    private func rebuildOptionButtons(options: [QuestionOption], allowFreeText: Bool, showSnooze: Bool) {
        clearOptionButtons() // 追加: 既存を撤去
        for option in options { // 追加: 選択肢ごとにボタンを作る
            // 追加: 気分・評価の選択肢なら天気マークを添える（「お天気分」の気分表現）。
            let b = makeButton(title: option.label, iconName: weatherIconName(for: option.value))
            b.addAction(UIAction { [weak self] _ in self?.onSelectOption?(option) }, for: .touchUpInside) // 追加: value ごと通知
            optionsStack.addArrangedSubview(b)
        }
        if allowFreeText { // 追加: 自由記述可なら「自由入力」ボタン
            let b = makeButton(title: "自由入力", iconName: "square.and.pencil") // 追加: 記入アイコン
            b.addAction(UIAction { [weak self] _ in self?.onFreeTextStart?() }, for: .touchUpInside)
            optionsStack.addArrangedSubview(b)
        }
        if showSnooze { // 追加:「あとで」ボタン
            let b = makeButton(title: "あとで", iconName: "clock.fill") // 追加: 時計アイコン
            b.addAction(UIAction { [weak self] _ in self?.onSnooze?() }, for: .touchUpInside)
            optionsStack.addArrangedSubview(b)
        }
    }

    /// 追加: 手動イベント4ボタン（ManualEvent.allCases）を作る。
    private func rebuildManualButtons() {
        clearOptionButtons() // 追加: 既存を撤去
        for event in ManualEvent.allCases { // 追加: 4種のイベントボタン
            let b = makeButton(title: event.displayName, iconName: manualIconName(for: event)) // 追加: 行動アイコン
            b.addAction(UIAction { [weak self] _ in self?.onManualEvent?(event) }, for: .touchUpInside)
            optionsStack.addArrangedSubview(b)
        }
    }

    /// 追加: 手動イベントごとのアイコン（起床＝日の出 / 外出＝歩行 / 帰宅＝家 / 就寝＝月）。
    private func manualIconName(for event: ManualEvent) -> String {
        switch event {
        case .wakeUp: return "sunrise.fill"      // 追加: 起きた
        case .outing: return "figure.walk"       // 追加: 外出した
        case .returnHome: return "house.fill"    // 追加: 帰宅した
        case .sleep: return "moon.stars.fill"    // 追加: 寝る
        }
    }

    /// 変更: 共通のボタン外観を作るヘルパ。フル画面表示なので大きく・アイコンも大きくする。
    private func makeButton(title: String, iconName: String? = nil) -> UIButton {
        let b = UIButton(type: .system) // 追加: system ボタン
        KeyboardAppearance.styleButton(b, title: title, symbol: iconName)
        b.contentHorizontalAlignment = .left
        b.titleLabel?.numberOfLines = 0
        b.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
        return b
    }

    // MARK: - 天気マーク（「お天気分」の気分表現）

    /// 追加: 選択肢の value を天気マーク（SF Symbols 名）へ対応づける。
    /// 「お天気分」は気分を天気で表す考え方なので、良い＝晴れ / 普通＝晴れ時々曇り / 疲れ＝曇り / 悪い＝雨 とする。
    /// 天気で表せない選択肢（外出先など）はその行動を表すアイコンを割り当て、全ボタンにアイコンを出す。
    private func weatherIconName(for value: String) -> String? {
        switch value {
        // --- 気分・評価（天気マーク） ---
        case "happy", "good", "helpful", "yes": return "sun.max.fill"          // 追加: 晴れ（良い）
        case "normal", "neutral": return "cloud.fill"             // 追加: 晴れ時々曇り（普通）
        case "slightly_tired": return "cloud.fill"                    // 追加: 曇り（少し疲れた）
        case "tired": return "cloud.drizzle.fill"                     // 追加: 小雨（疲れた）
        case "sad", "bad", "not_helpful": return "cloud.rain.fill"           // 追加: 雨（悪い）
        case "angry", "difficult": return "cloud.bolt.rain.fill"               // 追加: 荒天（大変だった）
        case "no": return "xmark.circle.fill"                         // 追加: いいえ
        // --- 行動・場所（天気ではないが統一感のためアイコンを出す） ---
        case "work", "working": return "briefcase.fill"               // 追加: 仕事
        case "rest", "break": return "moon.zzz.fill"                  // 追加: 休息・休憩
        case "going_out": return "figure.walk"                        // 追加: 外出
        case "shopping": return "cart.fill"                           // 追加: 買い物
        case "walk": return "figure.walk.motion"                      // 追加: 散歩
        case "meal": return "fork.knife"                              // 追加: 食事
        case "hospital": return "cross.case.fill"                     // 追加: 病院
        case "family": return "person.2.fill"                         // 追加: 家族
        case "other": return "ellipsis.circle.fill"                   // 追加: その他
        default: return "circle.fill"                                 // 追加: 未定義の選択肢にも小さな印を出す
        }
    }

    /// 追加: 質問の種類に応じた見出しアイコン。「お天気分」の主目的である気分・振り返りには天気マークを出す。
    private func headerIconName(for kind: QuestionKind) -> String {
        switch kind {
        case .morningMood: return "sun.horizon.fill"      // 追加: 朝の気分＝日の出
        case .nightReflection: return "moon.stars.fill"   // 追加: 夜の振り返り＝夜空
        case .outingDestination: return "figure.walk"     // 追加: 外出先
        case .outingEvaluation: return "house.fill"       // 追加: 帰宅後の評価
        case .fatigueCheck, .breakCheck, .workState: return "cloud.sun.fill" // 追加: 体調・作業状態
        default: return "cloud.sun.fill"                  // 追加: 既定は天気マーク
        }
    }

    // MARK: - アクション（自由記述）

    /// 追加:「決定」→ 選択済み value（あれば）+ 下書きを親へ通知する経路。実データ確定は controller 側で行う。
    @objc private func commitTapped() {
        onFreeTextCommit?() // 追加: controller が researchDraft を読んで保存する
    }

    /// 追加:「キャンセル」→ 研究入力モードを抜ける通知。
    @objc private func cancelTapped() {
        onFreeTextCancel?()
    }
}
