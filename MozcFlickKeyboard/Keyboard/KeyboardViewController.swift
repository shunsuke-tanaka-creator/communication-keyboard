// KeyboardViewController.swift
// MozcFlickKeyboard — Custom Keyboard Extension の基盤 UIInputViewController。
//
// 責務:
//  - 12キーフリック UI（KeyboardView）を container view に差し込む。
//  - KeyboardView から届く入力イベント（KeyboardActionDelegate 経由）を InputState / 変換エンジンで処理し、
//    確定文字列を UITextDocumentProxy へ反映する。
//  - 地球儀キーによるキーボード切替。入力・変換は Full Access 不要。
//    変更: 入力ログ・学習・ユーザー辞書・お天気分・触覚・研究サーバー送信は Full Access 有効時のみ動く。
//
// 未確定文字列の扱い:
//  - 変更: UITextDocumentProxy には marked text 相当の API が無いため、未確定よみ（変換中は選択中の文節列）を
//    syncInline で入力欄へ実際に挿入し、変化のたびに差分だけ deleteBackward / insertText する（擬似インライン表示）。
//    確定時は挿入済みの未確定分を消してから確定文字列を insertText する。
//    詳細は docs/ios-keyboard-limitations.md 参照。

import UIKit
import MozcFlickShared // 追加: 共有フレームワークの型（InputState/エンジン/AppConfig 等）を利用

/// App Group の UserDefaults に保存する設定値のキーを集約する。
/// ホストアプリ側の SettingsViewController と同じ文字列を用いること。
enum SettingsKeys {
    static let toggleInputEnabled = "toggleInputEnabled"
    static let flickOnlyEnabled = "flickOnlyEnabled"
    static let learningEnabled = "learningEnabled"
    static let privateModeEnabled = "privateModeEnabled"
    static let schedules = "schedules"         // 変更: 予定の配列。各要素は TSV "HH:mm\t文言\tチェック要否(0/1)\t曜日ビット7桁"（旧 "HH:mm\t文言" も読める）。
}

final class KeyboardViewController: UIInputViewController {

    // MARK: - 状態

    /// 変換状態管理。エンジンを注入して駆動する。
    /// 既定は Mozc 未リンクでも動作する LocalStubEngine。MOZC_AVAILABLE 時は MozcConversionEngine を使う。
    private lazy var inputState: InputState = {
        let engine: JapaneseConversionEngine
        #if MOZC_AVAILABLE
        let mozc = MozcConversionEngine()
        engine = mozc.isMozcAvailable ? mozc : LocalStubEngine()
        NSLog("[MFK] engine = MozcConversionEngine (MOZC_AVAILABLE=ON) isMozcAvailable=\((engine as? MozcConversionEngine)?.isMozcAvailable ?? false)") // 追加: エンジン種別のデバッグ
        #else
        engine = LocalStubEngine()
        NSLog("[MFK] engine = LocalStubEngine (MOZC_AVAILABLE=OFF)") // 追加: エンジン種別のデバッグ
        #endif
        let personalized = PersonalizedConversionEngine(base: engine,
            dictionaryEntries: { [weak self] reading in
                self?.userDictionary?.search(prefix: reading, enabledOnly: true) ?? []
            }, learningScores: { [weak self] reading in
                guard let store = self?.learningStore, store.isLearningEnabled, !store.isPrivateMode else { return [:] }
                return store.scores(forReading: reading)
            }, recordSelection: { [weak self] reading, word in
                guard let self else { return }
                do {
                    try self.learningStore?.recordSelection(reading: reading, word: word,
                        isSecureInput: self.textDocumentProxy.isSecureTextEntry ?? false)
                } catch { NSLog("[MFK] Could not save candidate learning: %@", String(describing: error)) }
            })
        return InputState(engine: personalized)
    }()

    private var userDictionary: UserDictionaryStore?
    private var learningStore: LearningStore?

    /// 12キー UI 本体。
    private let keyboardView = KeyboardView()

    /// App Group 共有の UserDefaults。設定値の参照に使う。
    private let sharedDefaults = UserDefaults(suiteName: AppConfig.appGroupID)

    /// 追加: いま入力欄へインライン挿入している未確定文字列（擬似 marked text）。
    /// UIKit の marked text に対応する現在の表示文字列。確定時は unmarkText する。
    private var pendingComposition = ""

    /// 追加: 入力イベントをセッション単位で記録するロガー。
    private let sessionLogger = SessionLogger()

    /// 追加: このセッションの変換要求回数（メタ情報）。
    private var conversionCount = 0

    /// 追加: いま表示中の安否確認チェック対象（押下時にログへ記録する）。
    private var pendingCheck: ScheduleItem?

    /// 追加: 1分間隔で予定を再判定するタイマー。表示中のみ稼働。
    private var checkTimer: Timer?

    // MARK: - お天気分（Narrative）状態

    /// 追加: 出題制御の状態ストア（App Group UserDefaults）。
    private let narrativeState = NarrativeState()

    /// 追加: Trigger 評価の司令塔（makeDefault で構築）。
    private lazy var narrativeEngine: TriggerEngine = TriggerEngine.makeDefault(state: narrativeState)

    /// 変更: NarrativeEvent / ContextEvent の唯一の保存入口（ローカル必須 + v0.1 サーバーへ best-effort 送信）。
    private var narrativeRepo: NarrativeRepositoryHub { NarrativeRepositoryHub(baseURL: narrativeState.backendBaseURL) }

    /// 追加: 打鍵特徴の集計器（本文は渡さず時刻・回数のみ）。
    private let typingMetrics = TypingMetrics()

    /// 追加: 研究用端末Contextと端末IDの共有ストア（親アプリが書き、ここで送信時に読む）。
    private let researchContextStore = ResearchContextStore()

    /// 追加: 回答の解析器（Mock、ルールベース）。
    private let narrativeAnalyzer = MockNarrativeAnalyzer()

    /// 追加: PMTT ノード対応付け（Mock、同期）。
    private let narrativePMTT = MockPMTTAdapter()

    /// 追加: いまバナーに表示中の質問（回答保存で参照）。
    private var currentCandidate: ProposalCandidate?
    private var presentationSession = UUID()
    private var questionServer: String?
    private var weeklyValidation: UUID?
    private var weeklySelectionInFlight = false
    private var weeklyVerifiedAt: Date?
    private var currentPending: PendingQuestion? { currentCandidate?.question }
    private var assessmentStartedAt: Date?
    private var assessmentIntervals: [(Date, Date)] = []

    /// 追加: 研究入力モード（自由記述）中か。true の間は通常入力を proxy へ流さない。
    private var researchInputMode = false

    /// 追加: 研究入力モードの下書きバッファ（本文はここだけに溜め、proxy には出さない）。
    private var researchDraft = ""

    /// 追加: 自由入力に入る直前に選ばれていた選択肢 value（未選択なら nil）。決定時に answer.label へ入れる。
    private var researchChosenOptionValue: String?

    /// 追加: 活動質問の2段階選択で、現在開いている大分類。
    private var selectedActivityCategory: ResearchActivityCategory?

    /// 追加: 夜の5段階振り返りで集めた回答と、いま何項目目か。
    private var dailyScaleAnswers: [String: Int] = [:]
    private var dailyScaleIndex = 0

    /// 追加: 夜の振り返り5項目（key / 質問文 / 1の意味 / 5の意味）。
    private let dailyScaleItems: [(key: String, prompt: String, low: String, high: String)] = [
        ("mood", "今日の気分は？", "とても悪い", "とても良い"),
        ("fatigue", "今日の疲労は？", "まったくない", "とても強い"),
        ("stress", "今日のストレスは？", "まったくない", "とても強い"),
        ("concentration", "今日の集中度は？", "とても低い", "とても高い"),
        ("sleepiness", "今日の眠気は？", "まったくない", "とても強い"),
    ]

    // MARK: - ライフサイクル

    override func viewDidLoad() {
        super.viewDidLoad()
        NSLog("[MFK] viewDidLoad KeyboardViewController loaded") // 追加: 拡張起動確認のデバッグ
        print("[MFK-print] viewDidLoad KeyboardViewController loaded") // 追加: NSLogが出ない場合の確認用 print
        view.backgroundColor = KeyboardAppearance.canvas // キー領域と Safe Area の色を統一
        setupKeyboardView()
        // 追加: 安否確認チェックボタン押下時の処理を配線する。
        keyboardView.onCheck = { [weak self] in self?.didTapSafetyCheck() }
        wireNarrativeCallbacks() // 追加: お天気分バナーのコールバックを配線する
        // 追加: セッション終了（非表示 or 60秒無入力）で送信キューへ積む。
        sessionLogger.onSessionClosed = { [weak self] session in
            self?.uploadClosedSession(session)
        }
        applySettings()
        enableLoggingIfAllowed() // 追加: viewWillAppear が呼ばれない場合に備え、ここでも記録を有効化。
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        // Face ID iPhones can supply a system globe outside the extension.
        keyboardView.setNeedsInputModeSwitchKey(needsInputModeSwitchKey)
        let landscape = view.window?.windowScene?.interfaceOrientation.isLandscape
            ?? (traitCollection.verticalSizeClass == .compact)
        let height: CGFloat = landscape ? 250 : 290
        if keyboardBaseHeight != height {
            let extra = (keyboardHeightConstraint?.constant ?? keyboardBaseHeight) - keyboardBaseHeight
            keyboardBaseHeight = height
            keyboardHeightConstraint?.constant = height + max(0, extra)
        }
    }

    // 変更: キーボードを開いたときに「次の予定」を1回だけ表示する（時刻トリガーはやめた）。
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        applySettings()
        refreshInputTraits()
        if let pending = currentPending,
           (pending.expiresAt.map { $0 <= Date() } ?? false) ||
           (currentCandidate?.isPreview == false && !canAnswerServerQuestion(pending)) {
            dismissBanner()
        }
        updateInfoBar()
        startCheckTimer() // 追加: 表示中は1分間隔で予定を再判定する。
        // 追加: セッション記録を有効化（プライベートモード ON のときは記録しない）。
        let started = enableLoggingIfAllowed()
        if started {
            // セッション開始時のメタ情報（入力欄の種別など取得可能なものを記録）。
            sessionLogger.log(type: "meta", data: [
                "keyboardType": "\(textDocumentProxy.keyboardType?.rawValue ?? -1)",
                "returnKeyType": "\(textDocumentProxy.returnKeyType?.rawValue ?? -1)",
                "hasFullAccess": "\(hasFullAccess)",
                "inputMode": "\(inputState.inputMode)",
            ])
        }
        NSLog("[MFK] viewWillAppear session started=\(started)") // 追加: セッション開始のデバッグ
        if hasFullAccess {
            narrativeRepo.flushUnsent()
            ResearchAPIClient(baseURL: narrativeState.backendBaseURL).flushPendingSessions()
        }
        evaluateNarrativeTriggers() // 変更: サーバー最新質問を優先し、URL未設定時のみローカルTriggerを利用
    }

    /// 追加: プライベートモード OFF のときだけ記録を有効化する共通ヘルパ。
    /// - Returns: 有効化した(=記録する)なら true。
    @discardableResult
    private func enableLoggingIfAllowed() -> Bool {
        let isPrivate = sharedDefaults?.bool(forKey: SettingsKeys.privateModeEnabled) ?? false
        guard hasFullAccess, !isPrivate else { return false } // 変更: Full Access が無ければ記録しない
        conversionCount = 0
        sessionLogger.enable()
        return true
    }

    /// 追加: キーボードが閉じたらセッションを終了しファイルを閉じる。
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        presentationSession = UUID()
        weeklyValidation = nil
        weeklySelectionInFlight = false
        weeklyVerifiedAt = nil
        keyboardView.configureTaskCategories(load: nil, save: nil)
        keyboardView.dismissKeyFeedback()
        abandonComposition()
        stopCheckTimer() // 追加: 表示中のみ稼働するタイマーを止める。
        sessionLogger.log(type: "meta", data: ["conversionCount": "\(conversionCount)"])
        sessionLogger.stop(reason: "keyboard_hidden") // 変更: 終了理由を付けて閉じる（送信コールバックが走る）
        NSLog("[MFK] viewDidDisappear session stopped conversionCount=\(conversionCount)") // 追加: セッション終了のデバッグ
    }

    /// 追加: 終了セッションへ打鍵特徴と親アプリ由来Contextを付け、再送キュー経由で送る。
    private func uploadClosedSession(_ session: LoggedSession) {
        let typing = typingMetrics.snapshot(now: session.endedAt)
        typingMetrics.reset()
        let payload = ResearchSessionUpload(sessionID: session.sessionID,
                                            participantID: narrativeState.participantID,
                                            deviceID: researchContextStore.deviceID,
                                            startedAt: session.startedAt,
                                            endedAt: session.endedAt,
                                            closeReason: session.closeReason,
                                            events: ResearchSessionEvents.markAssessments(session.events, intervals: assessmentIntervals, activeStart: assessmentStartedAt),
                                            typing: typing,
                                            context: researchContextStore.load())
        NSLog("[MFK-Research] session closed id=\(session.sessionID) reason=\(session.closeReason) events=\(session.events.count)") // 追加: デバッグ
        assessmentIntervals.removeAll { $0.1 < session.startedAt }
        if !ResearchAPIClient(baseURL: narrativeState.backendBaseURL).upload(payload) {
            NSLog("[MFK-Research] session queue save failed; local session log retained")
        }
    }

    /// 変更: 予定配列から表示内容を決める。判定順は「安否確認チェック対象 → 次の予定」。
    /// チェック対象（needsCheck かつ 当日曜日 かつ 5分前〜+30分 かつ 当日未チェック）があれば
    /// 時刻が早い1件を質問文 + チェックボタンで表示する。無ければ従来どおり「次の予定」を表示する。
    private func updateInfoBar() {
        let list = sharedDefaults?.stringArray(forKey: SettingsKeys.schedules) ?? []
        let items = ScheduleItem.parse(list)
        let now = Date()
        let cal = Calendar.current
        let nowMinutes = cal.component(.hour, from: now) * 60 + cal.component(.minute, from: now)

        // 追加: 安否確認チェック対象を最優先で判定する。
        let checked = SafetyCheckLog.checkedKeys(on: now)
        let target = items
            .filter { $0.needsCheck && $0.isActive(on: now) && $0.isInWindow(nowMinutes: nowMinutes) && !checked.contains($0.logKey) }
            .sorted { ($0.minutes ?? 0) < ($1.minutes ?? 0) }
            .first

        if let t = target {
            pendingCheck = t
            keyboardView.setCheckPrompt(t.text.isEmpty ? "確認してください" : t.text)
            return
        }

        // チェック対象なし → 従来の「次の予定」表示に戻す。
        pendingCheck = nil
        keyboardView.clearCheckPrompt()
        // The same, unexpired question can resume after the keyboard was hidden
        // or a safety check took the footer. It is not a new display or budget slot.
        if let q = currentPending, q.kind == .taskCheck, q.unclassifiedTaskIDs != nil,
           currentCandidate?.isPreview == false {
            if !canAnswerServerQuestion(q) { dismissBanner() }
            else if !keyboardView.isShowingFooterQuestion { keyboardView.showQuestion(q) }
        }
        var next: ScheduleItem?
        for item in items {
            guard let m = item.minutes, m >= nowMinutes else { continue } // 過去はスキップ
            if next == nil || m < (next?.minutes ?? Int.max) {
                next = item
            }
        }
        if let n = next {
            keyboardView.setInfoText("次の予定 \(n.time) \(n.text)")
        } else {
            keyboardView.setInfoText("")
        }
    }

    /// 追加: 安否確認のチェックボタンが押されたときの処理。ログへ記録し表示を消す。
    private func didTapSafetyCheck() {
        guard let item = pendingCheck else { return }
        SafetyCheckLog.append(item)
        sessionLogger.log(type: "safetyCheck", data: ["scheduled": item.time, "question": item.text])
        pendingCheck = nil
        keyboardView.clearCheckPrompt() // 追加: 押したら即座に表示を消す
        updateInfoBar() // 次の対象へ切替（無ければ「次の予定」表示に戻る）
    }

    /// 追加: 1分間隔で updateInfoBar を呼ぶタイマーを開始する。
    private func startCheckTimer() {
        stopCheckTimer()
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateInfoBar()
                self?.evaluateNarrativeTriggers()
            }
        }
        checkTimer = timer
        RunLoop.main.add(timer, forMode: .default)
    }

    /// 追加: タイマーを停止する。
    private func stopCheckTimer() {
        checkTimer?.invalidate()
        checkTimer = nil
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        if let document = compositionDocumentID, document != currentDocumentID { abandonComposition() }
        refreshInputTraits()
    }

    private var englishSuggestions: [String] = []
    private var englishSuggestionPrefix = ""
    private func refreshEnglishSuggestions() {
        englishSuggestions = []
        englishSuggestionPrefix = ""
        guard keyboardView.inputMode == .alphabet else { return }
        guard !researchInputMode, textDocumentProxy.keyboardType != .emailAddress,
              textDocumentProxy.keyboardType != .URL,
              let context = textDocumentProxy.documentContextBeforeInput else {
            keyboardView.setEnglishSuggestions([]); return
        }
        let word = String(context.reversed().prefix { $0.isASCII && ($0.isLetter || $0 == "'") }.reversed())
        englishSuggestionPrefix = word
        if word.count >= 2 {
            let checker = UITextChecker()
            let range = NSRange(location: 0, length: (word as NSString).length)
            let guesses = checker.completions(forPartialWordRange: range, in: word, language: "en_US") ?? []
            var seen = Set<String>()
            englishSuggestions = Array(guesses.filter { $0 != word && seen.insert($0).inserted }.prefix(8))
        }
        keyboardView.setEnglishSuggestions(englishSuggestions)
    }

    private var traitsDocumentID: UUID?
    private var traitsKeyboardType: UIKeyboardType?
    private func refreshInputTraits() {
        let document = currentDocumentID
        let type = textDocumentProxy.keyboardType ?? .default
        // Some hosts supply no document identifier or reuse one across fields.
        // Never force a user back into the default mode on every keystroke.
        if !researchInputMode && (traitsDocumentID != document || traitsKeyboardType != type) {
            traitsDocumentID = document
            traitsKeyboardType = type
            keyboardView.setKeyboardType(type)
            let mode: InputMode?
            switch type {
            case .emailAddress, .URL, .asciiCapable, .twitter, .webSearch: mode = .alphabet
            case .numberPad, .decimalPad, .phonePad, .asciiCapableNumberPad, .numbersAndPunctuation: mode = .number
            default: mode = nil
            }
            if let mode {
                if !pendingComposition.isEmpty { abandonComposition() }
                keyboardView.setInputMode(mode)
                inputState.setInputMode(mode)
            }
        }
        refreshEnglishSuggestions()
        let titles: [UIReturnKeyType: String] = [
            .search: "検索", .google: "検索", .yahoo: "検索", .send: "送信", .go: "開く",
            .done: "完了", .next: "次へ", .join: "接続", .route: "経路", .continue: "続ける"
        ]
        keyboardView.returnTitle = titles[textDocumentProxy.returnKeyType ?? .default] ?? "改行"
        keyboardView.returnEnabled = textDocumentProxy.enablesReturnKeyAutomatically != true || textDocumentProxy.hasText
        // Include the safe-area surround and honor an explicitly light host in dark mode.
        switch textDocumentProxy.keyboardAppearance ?? .default {
        case .dark: view.overrideUserInterfaceStyle = .dark
        case .light: view.overrideUserInterfaceStyle = .light
        default: view.overrideUserInterfaceStyle = .unspecified
        }
        let defaults = UserDefaults(suiteName: AppConfig.appGroupID)
        guard defaults?.object(forKey: "englishAutoCapitalizationEnabled") as? Bool ?? true else {
            keyboardView.updateCapitalization(false); return
        }
        let context = researchInputMode ? researchDraft : (textDocumentProxy.documentContextBeforeInput ?? "")
        if type == .emailAddress || type == .URL { keyboardView.updateCapitalization(false); return }
        let capitalization = textDocumentProxy.autocapitalizationType ?? .sentences
        let trimmed = context.trimmingCharacters(in: .whitespaces)
        let upper: Bool
        switch capitalization {
        case .allCharacters: upper = true
        case .words: upper = context.isEmpty || context.last?.isWhitespace == true
        case .sentences: upper = context.isEmpty || trimmed.isEmpty || trimmed.last == "\n" ||
            (context.last?.isWhitespace == true && [".", "!", "?"].contains(String(trimmed.last ?? " ")))
        default: upper = false
        }
        keyboardView.updateCapitalization(upper)
    }

    private func correctEnglishWordIfEnabled() {
        let defaults = UserDefaults(suiteName: AppConfig.appGroupID)
        guard defaults?.bool(forKey: "englishAutocorrectionEnabled") == true,
              textDocumentProxy.autocorrectionType != .no,
              textDocumentProxy.keyboardType != .emailAddress, textDocumentProxy.keyboardType != .URL,
              let context = textDocumentProxy.documentContextBeforeInput else { return }
        let word = String(context.reversed().prefix { $0.isASCII && ($0.isLetter || $0 == "'") }.reversed())
        guard word.count > 1, word != word.uppercased() else { return }
        let checker = UITextChecker()
        let range = NSRange(location: 0, length: (word as NSString).length)
        let misspelled = checker.rangeOfMisspelledWord(in: word, range: range, startingAt: 0, wrap: false, language: "en_US")
        guard misspelled == range, let replacement = checker.guesses(forWordRange: range, in: word, language: "en_US")?.first else { return }
        for _ in word { textDocumentProxy.deleteBackward() }
        textDocumentProxy.insertText(replacement)
    }

    // MARK: - UI 構築

    private func setupKeyboardView() {
        keyboardView.translatesAutoresizingMaskIntoConstraints = false
        keyboardView.actionDelegate = self
        keyboardView.onInputModeList = { [weak self] sender, event in
            self?.handleInputModeList(from: sender, with: event)
        }
        view.addSubview(keyboardView)

        let guide = view.safeAreaLayoutGuide // SafeArea 考慮
        NSLayoutConstraint.activate([
            keyboardView.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            keyboardView.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            keyboardView.topAnchor.constraint(equalTo: guide.topAnchor),
            keyboardView.bottomAnchor.constraint(equalTo: guide.bottomAnchor),
        ])
        // UIKit may temporarily impose a different height during presentation
        // or rotation. Prefer the requested deck height without fighting it.
        let hc = keyboardView.heightAnchor.constraint(equalToConstant: keyboardBaseHeight)
        hc.priority = UILayoutPriority(999)
        hc.isActive = true
        keyboardHeightConstraint = hc // 追加: バナー表示で更新するため保持
        // 追加: バナー高さ変化をキーボード全体の高さへ反映する（キーを縮めずバナー分だけ背を高くする）。
        keyboardView.onRequiredExtraHeightChanged = { [weak self] extra in
            guard let self = self else { return }
            self.keyboardHeightConstraint?.constant = self.keyboardBaseHeight + extra // 追加: ベース + バナー分
        }
    }

    /// 追加: キーボード全体の高さ制約。バナー表示時に定数を増やす。
    private var keyboardHeightConstraint: NSLayoutConstraint?
    /// 追加: バナー非表示時の基準高さ。
    private var keyboardBaseHeight: CGFloat = 290

    /// App Group の設定を UI / 状態へ反映する。
    private func applySettings() {
        let d = sharedDefaults
        // 追加: 既定値はトグルON、フリックのみON、学習ON。保存済み設定を優先する。
        let toggle = d?.object(forKey: SettingsKeys.toggleInputEnabled) as? Bool ?? true
        let flickOnly = d?.object(forKey: SettingsKeys.flickOnlyEnabled) as? Bool ?? true
        inputState.toggleInputEnabled = toggle
        inputState.flickOnlyEnabled = flickOnly
        let learning = d?.object(forKey: SettingsKeys.learningEnabled) as? Bool ?? true
        let isPrivate = d?.bool(forKey: SettingsKeys.privateModeEnabled) ?? false
        // Reload when the extension reappears so host-app dictionary changes are visible.
        userDictionary = hasFullAccess ? try? UserDictionaryStore() : nil
        learningStore = hasFullAccess ? try? LearningStore() : nil
        learningStore?.isLearningEnabled = learning
        learningStore?.isPrivateMode = isPrivate
        inputState.setLearningEnabled(learning && !isPrivate && hasFullAccess)
        // 追加: Full Access 無しの Keyboard Extension は触覚フィードバックがサンドボックスで
        // 使えず AVAudioSession/CHHapticEngine のエラーログを吐き続ける。hasFullAccess で抑制する。
        let haptics = hasFullAccess
        keyboardView.toolsAvailable = hasFullAccess
        configureTaskCategories()
        NSLog("[MFK] applySettings hasFullAccess=\(hasFullAccess) haptics=\(haptics)") // 追加: Full Access 判定のデバッグ
        keyboardView.applySettings(toggleInput: toggle, flickOnly: flickOnly, haptics: haptics)
    }

    private var taskCategoriesEnabled: Bool {
        hasFullAccess && narrativeState.narrativeEnabled && narrativeState.proposalDataSource == .actual
            && !(sharedDefaults?.bool(forKey: SettingsKeys.privateModeEnabled) ?? false)
            && TaskCategoryTarget.validOwner(narrativeState.participantID)
    }

    private var weeklyRoutineEnabled: Bool {
        taskCategoriesEnabled && WorkflowPreferences.current.interventionsEnabled
    }

    private func canAnswerServerQuestion(_ q: PendingQuestion) -> Bool {
        if q.kind == .weeklyRoutineCheck {
            return weeklyRoutineEnabled && questionServer == narrativeState.backendBaseURL
                && !narrativeState.hasAnsweredRequest(q.id)
                && WeeklyRoutineCheck.isOpen(q, participantID: narrativeState.participantID, now: Date())
        }
        return q.kind != .taskCheck || (taskCategoriesEnabled && !q.isStaleTaskCheck(in: narrativeState)
                                 && questionServer == narrativeState.backendBaseURL)
    }

    private func configureTaskCategories() {
        let owner = narrativeState.participantID
        let base = narrativeState.backendBaseURL
        guard taskCategoriesEnabled, ResearchAPIClient(baseURL: base).isConfigured else {
            keyboardView.configureTaskCategories(load: nil, save: nil)
            return
        }
        let canRead = { [weak self] in
            guard let self else { return false }
            return self.taskCategoriesEnabled && self.narrativeState.participantID == owner
                && self.narrativeState.backendBaseURL == base && !self.researchInputMode
        }
        keyboardView.configureTaskCategories(load: { done in
            guard canRead() else { done(nil); return }
            ResearchAPIClient(baseURL: base).fetchTaskCategories(participantID: owner) { tasks in
                done(canRead() ? tasks : nil)
            }
        }, save: { [weak self] task, code in
            guard let self, canRead(), self.pendingCheck == nil, self.currentPending == nil,
                  task.participantID == owner else { return false }
            return task.save(activity: code, server: base)
        })
    }

    // MARK: - 反映ヘルパ

    /// Keep Japanese preedit in the host's marked range; never erase surrounding text
    /// by guessing its length. UIKit ranges use UTF-16, not Swift Character counts.
    private var isUpdatingMarkedText = false
    private var compositionDocumentID: UUID?
    // 追加: documentIdentifier は Swift では非Optional だが、ホストが nil を返すと UUID へのブリッジで落ちるため KVC で Optional として読む
    private var currentDocumentID: UUID? {
        (textDocumentProxy as? NSObject)?.value(forKey: "documentIdentifier") as? UUID // 追加
    }

    private func syncInline(_ result: ConversionResult) {
        let text = result.isConverting && !result.segments.isEmpty
            ? result.segments.map { $0.selected.value }.joined() : result.composition
        isUpdatingMarkedText = true
        defer { isUpdatingMarkedText = false }
        compositionDocumentID = currentDocumentID
        pendingComposition = text
        textDocumentProxy.setMarkedText(text, selectedRange: NSRange(location: text.utf16.count, length: 0))
        if text.isEmpty { textDocumentProxy.unmarkText(); compositionDocumentID = nil }
        keyboardView.update(with: result)
    }

    private func commitAndInsert() {
        guard compositionDocumentID == nil || compositionDocumentID == currentDocumentID else {
            abandonComposition(); return
        }
        let text = inputState.commit()
        isUpdatingMarkedText = true
        defer { isUpdatingMarkedText = false }
        if !pendingComposition.isEmpty || !text.isEmpty {
            textDocumentProxy.setMarkedText(text, selectedRange: NSRange(location: text.utf16.count, length: 0))
            textDocumentProxy.unmarkText()
        }
        pendingComposition = ""
        compositionDocumentID = nil
        sessionLogger.log(type: "commit", data: ["text": text])
        logContext()
        keyboardView.update(with: .empty)
    }

    /// External cursor/field changes end the old composition without deleting text.
    private func abandonComposition() {
        guard !isUpdatingMarkedText else { return }
        isUpdatingMarkedText = true
        defer { isUpdatingMarkedText = false }
        if compositionDocumentID == currentDocumentID { textDocumentProxy.unmarkText() }
        inputState.reset()
        pendingComposition = ""
        compositionDocumentID = nil
        keyboardView.update(with: .empty)
    }

    override func selectionWillChange(_ textInput: UITextInput?) {
        super.selectionWillChange(textInput)
        if !pendingComposition.isEmpty { abandonComposition() }
    }

    /// 追加: カーソル付近の文脈（前後テキスト・選択テキスト）をログへ記録するヘルパ。
    private func logContext() {
        sessionLogger.log(type: "context", data: [
            "before": textDocumentProxy.documentContextBeforeInput ?? "",
            "after": textDocumentProxy.documentContextAfterInput ?? "",
            "selected": textDocumentProxy.selectedText ?? "",
        ])
    }

    // MARK: - お天気分（Narrative）配線・出題

    /// 追加: KeyboardView のバナーコールバックを controller の処理へ配線する。
    ///       これらの経路は textDocumentProxy を一切呼ばない（回答は研究データとしてのみ保存）。
    private func wireNarrativeCallbacks() {
        keyboardView.onRecordTap = { [weak self] in self?.showManualEventPicker() } // 追加:「記録」→ 手動イベント展開
        keyboardView.onQuestionOption = { [weak self] option in self?.handleOptionSelected(option) } // 追加: 選択肢回答
        keyboardView.onQuestionSnooze = { [weak self] in self?.handleSnooze() } // 追加:「あとで」
        keyboardView.onFreeTextStart = { [weak self] in self?.enterResearchInputMode() } // 追加:「自由入力」開始
        keyboardView.onFreeTextCommit = { [weak self] in self?.commitResearchText() } // 追加: 自由記述「決定」
        keyboardView.onFreeTextCancel = { [weak self] in self?.cancelResearchInputMode() } // 追加: 自由記述「キャンセル」
        keyboardView.onManualEvent = { [weak self] event in self?.handleManualEvent(event) } // 追加: 手動イベント選択
        keyboardView.onInfoTap = { [weak self] in self?.showInfoPage() } // 追加:「情報」→ Info ページ展開
        keyboardView.onInfoClose = { [weak self] in self?.keyboardView.hideQuestion() } // 追加: Info ページ「閉じる」
    }

    /// 変更: 出題判定。サーバー（v0.1）の最新質問を優先し、URL未設定時のみローカル Trigger を利用する。
    ///       安否確認が出ている間・機能OFF・既に質問表示中・Full Access 無しは何もしない（同時1問）。
    private func evaluateNarrativeTriggers() {
        if hasFullAccess { clientObservation() }
        if let q = currentPending, q.kind == .weeklyRoutineCheck {
            guard canAnswerServerQuestion(q) else { dismissBanner(); return }
            if pendingCheck == nil { refreshWeeklyFooter(q) }
            return
        }
        guard narrativeState.narrativeEnabled else { return } // 追加: 機能OFFなら早期リターン
        guard hasFullAccess else { return } // 追加: 研究機能は Full Access 必須
        guard pendingCheck == nil else { return } // 追加: 安否確認が出ている間は Narrative 質問を出さない
        guard currentPending == nil else { return } // 追加: 既に質問表示中なら二重表示しない
        guard !researchInputMode else { return } // 追加: 研究入力中は判定しない

        // 追加: Backend URL 未設定ならローカルのみ。
        let client = ResearchAPIClient(baseURL: narrativeState.backendBaseURL)
        guard client.isConfigured else {
            evaluateLocalNarrativeTriggers()
            return
        }
        // 追加: サーバーの最新質問1件を取りに行く（応答は main で返る）。
        let session = presentationSession
        let owner = narrativeState.participantID
        let source = narrativeState.proposalDataSource
        let base = narrativeState.backendBaseURL
        client.fetchProposal(participantID: owner, source: source,
                             weeklyRoutine: weeklyRoutineEnabled && keyboardView.canOfferRoutineInFooter) { [weak self] candidate in
            guard let self, self.presentationSession == session,
                  self.narrativeState.participantID == owner, self.narrativeState.proposalDataSource == source,
                  self.narrativeState.backendBaseURL == base, self.narrativeState.narrativeEnabled,
                  self.hasFullAccess, self.pendingCheck == nil else { return }
            guard self.currentPending == nil, !self.researchInputMode else { return } // 追加: 待っている間に表示された場合は出さない
            if let candidate {
                let now = Date()
                // 追加: プレビューはサーバー評価済みなので実質問用の端末内ゲートを再適用しない。
                if candidate.isPreview || self.canShowServerQuestion(candidate.question, now: now) {
                    self.presentQuestion(candidate, now: now)
                }
            } else {
                // A configured server owns the shared budget. No competing fallback questions.
            }
        }
    }

    /// 追加: サーバー実質問にも、回答済みID・種別snooze・現在状態の3時間抑止を適用する。
    private func canShowServerQuestion(_ question: PendingQuestion, now: Date) -> Bool {
        guard !narrativeState.hasAnsweredRequest(question.id) else { return false }
        if question.kind == .weeklyRoutineCheck,
           !weeklyRoutineEnabled || !keyboardView.canOfferRoutineInFooter ||
            !WeeklyRoutineCheck.isOpen(question, participantID: narrativeState.participantID, now: now) { return false }
        if question.kind == .taskCheck,
           !taskCategoriesEnabled || question.isStaleTaskCheck(in: narrativeState, now: now) { return false }
        if let until = narrativeState.snoozeUntil(kind: question.kind), now < until { return false }
        let isLastCurrentState = question.kind == .currentState && narrativeState.lastRequestID == question.id
        if question.kind == .currentState, !question.isAdaptiveSupport, !isLastCurrentState,
           let last = narrativeState.lastShown(kind: .currentState),
           now.timeIntervalSince(last) < QuestionCatalog.template(for: .currentState).cooldown {
            return false
        }
        // 変更: 直前の未回答currentStateは前回表示の続きとして扱い、表示予算を再消費しない。
        let resumeWeekly = question.kind == .weeklyRoutineCheck && narrativeState.lastRequestID == question.id
        return ResearchPresentation.canShow(question, now: now, allowingRedisplay: isLastCurrentState || resumeWeekly,
                                            continuingScheduledTask: true)
    }

    /// 追加: Full Access時に、プライベートモードと質問設定を観測報告する。
    private func clientObservation() {
        let isPrivate = sharedDefaults?.bool(forKey: SettingsKeys.privateModeEnabled) ?? false
        ResearchAPIClient(baseURL: narrativeState.backendBaseURL).sendObservation(
            participantID: narrativeState.participantID, source: "keyboard",
            loggingEnabled: hasFullAccess && !isPrivate, questionsEnabled: narrativeState.narrativeEnabled)
    }

    /// 追加: Backend URL未設定時に、ローカルTriggerによる出題を判定する。
    private func evaluateLocalNarrativeTriggers() {
        guard narrativeState.narrativeEnabled,
              pendingCheck == nil,
              currentPending == nil,
              !researchInputMode else { return }

        let now = Date() // 追加: 評価基準時刻
        let isFirst = narrativeState.markKeyboardUse(at: now) // 追加: 当日初回か（朝トリガー用）
        let typing = typingMetrics.snapshot(now: now) // 追加: 現在の打鍵特徴（本文なし）

        guard let pending = narrativeEngine.nextQuestion(now: now, isFirstKeyboardUseToday: isFirst, typing: typing) else { return } // 追加: 出題なし
        if ResearchPresentation.canShow(pending, now: now) {
            presentQuestion(ProposalCandidate(question: pending, isPreview: false), now: now)
        }
    }

    /// 追加: 質問をバナーへ提示し、表示済みとして記録する。
    private func presentQuestion(_ candidate: ProposalCandidate, now: Date) {
        if candidate.question.kind == .weeklyRoutineCheck {
            guard !candidate.isPreview, weeklyRoutineEnabled, keyboardView.canOfferRoutineInFooter,
                  WeeklyRoutineCheck.isOpen(candidate.question, participantID: narrativeState.participantID, now: now)
            else { return }
            weeklyVerifiedAt = now
        }
        var p = candidate.question // 追加: questionShownAt を埋めるため可変にする
        if p.expiresAt == nil { p.expiresAt = now.addingTimeInterval(3600) }
        p.questionShownAt = now // 追加: 表示時刻
        if !candidate.isPreview {
            narrativeState.lastRequestID = p.id
            ResearchPresentation.record(p, now: now)
            if p.context.externalTrigger == "server-v2" { ResearchWorkflow.questionState(p, "shown") }
            if p.adaptiveAssessmentTitle == nil { narrativeState.markShown(kind: p.kind, at: now) }
        }
        questionServer = (p.kind == .taskCheck || p.kind == .weeklyRoutineCheck) && !candidate.isPreview ? narrativeState.backendBaseURL : nil
        currentCandidate = ProposalCandidate(question: p, isPreview: candidate.isPreview)
        keyboardView.showQuestion(p, isPreview: candidate.isPreview) // 追加: プレビュー表示を明示
        NSLog("[MFK-Narrative] question shown kind=\(p.kind.rawValue) eventType=\(p.eventType)") // 追加: デバッグ
    }

    /// 追加: 選択肢が回答された。回答を保存し、必要なら手動イベントを消費してバナーを閉じる。
    private func handleOptionSelected(_ option: QuestionOption) {
        guard let pending = currentPending else { return } // 追加: 質問が無ければ無視
        if pending.expiresAt.map({ $0 <= Date() }) ?? false { dismissBanner(); evaluateNarrativeTriggers(); return }
        if currentCandidate?.isPreview == true {
            dismissBanner()
            return
        }
        if pending.kind == .weeklyRoutineCheck {
            guard weeklyRoutineEnabled, keyboardView.isShowingFooterQuestion, pendingCheck == nil,
                  pending.options.contains(where: { $0.value == option.value }) else { return }
            refreshWeeklyFooter(pending, selection: option.value)
            return
        }
        // 追加: 活動質問は2段階、夜の振り返りは5尺度を順に聞く。
        if pending.kind == .activityCheck {
            handleActivityOption(option, pending: pending)
            return
        }
        if pending.kind == .nightReflection || pending.kind == .currentState {
            handleDailyReflectionOption(option, pending: pending)
            return
        }
        let answer = QuestionAnswer(label: option.value, freeText: nil) // 追加: value を保存（label 仕様に合わせる）
        saveAnswer(pending: pending, answer: answer) // 追加: 保存フロー
    }

    /// Refresh on return and each visible minute. A delayed observation can make
    /// an earlier prompt obsolete. Exact-ID lookups never compete with other questions.
    private func refreshWeeklyFooter(_ question: PendingQuestion, selection: String? = nil) {
        guard canAnswerServerQuestion(question) else { dismissBanner(); return }
        if weeklySelectionInFlight || (selection == nil && weeklyValidation != nil) { return }
        let token = UUID()
        weeklyValidation = token
        weeklySelectionInFlight = selection != nil
        let session = presentationSession
        let api = ResearchAPIClient(baseURL: narrativeState.backendBaseURL)
        api.recheckWeeklyRoutine(participantID: question.participantID, questionID: question.id) { [weak self] result in
            guard let self, self.weeklyValidation == token, self.presentationSession == session,
                  self.currentPending?.id == question.id else { return }
            self.weeklyValidation = nil
            self.weeklySelectionInFlight = false
            guard self.canAnswerServerQuestion(question), self.pendingCheck == nil, !self.researchInputMode else {
                self.dismissBanner(); return
            }
            let now = Date()
            switch result {
            case .withdrawn:
                self.dismissBanner()
            case .unavailable:
                // A just-displayed prompt may be answered offline. Its reply is
                // a self-report about that prompt, never a target detection.
                if let selection, self.keyboardView.isShowingFooterQuestion, let verified = self.weeklyVerifiedAt,
                   (0..<60).contains(now.timeIntervalSince(verified)) {
                    self.saveAnswer(pending: question, answer: QuestionAnswer(label: selection))
                } else {
                    self.keyboardView.dismissTaskCategory()
                    if selection != nil { self.keyboardView.setInfoText("接続できなかったため、回答は保存していません") }
                }
            case .current(var latest):
                guard WeeklyRoutineCheck.isOpen(latest, participantID: self.narrativeState.participantID, now: now),
                      latest.prompt == question.prompt, latest.eventType == question.eventType,
                      latest.detectedAt == question.detectedAt,
                      latest.options.map(\.value) == question.options.map(\.value),
                      latest.options.map(\.label) == question.options.map(\.label) else {
                    self.dismissBanner(); return
                }
                latest.questionShownAt = question.questionShownAt
                self.weeklyVerifiedAt = now
                self.currentCandidate = ProposalCandidate(question: latest, isPreview: false)
                if let selection { self.saveAnswer(pending: latest, answer: QuestionAnswer(label: selection)) }
                else if self.keyboardView.canOfferRoutineInFooter { self.keyboardView.showQuestion(latest) }
            }
        }
    }

    /// 追加: 現在活動を「大分類→詳細活動」の2段階で選ぶ。「その他」は自由入力へ進む。
    private func handleActivityOption(_ option: QuestionOption, pending: PendingQuestion) {
        if option.value.hasPrefix("category:") {
            // 追加: 1段目 → 大分類を覚えて詳細活動の選択肢へ切り替える。
            let value = String(option.value.dropFirst("category:".count))
            guard let category = ResearchActivityCatalog.category(value: value) else { return }
            selectedActivityCategory = category
            keyboardView.showQuestionOptions(prompt: "\(category.label)のうち、どれですか？",
                                             options: ResearchActivityCatalog.activityOptions(for: category),
                                             allowFreeText: false)
            return
        }
        if option.value == ResearchActivityCatalog.otherFreeTextValue {
            // 追加: その他 → 大分類を選んでいれば "other:<大分類>" として自由入力へ。
            researchChosenOptionValue = selectedActivityCategory.map { "other:\($0.value)" } ?? "other"
            researchDraft = ""
            researchInputMode = true
            assessmentStartedAt = Date()
            keyboardView.setResearchFreeTextMode(true)
            keyboardView.setResearchDraft(researchDraft)
            return
        }
        // 追加: 2段目 → 詳細活動の value を保存する。
        saveAnswer(pending: pending, answer: QuestionAnswer(label: option.value, freeText: nil))
    }

    /// 追加: 夜の振り返りを5項目×5段階で進め、最後に JSON（{"mood":3,...}）を free_text として保存する。
    private func handleDailyReflectionOption(_ option: QuestionOption, pending: PendingQuestion) {
        if option.value == "start_daily_reflection" || option.value == "start_current_state" {
            dailyScaleAnswers.removeAll()
            dailyScaleIndex = 0
            showCurrentDailyScale()
            return
        }
        // 追加: value は "scale:<key>:<1-5>"。
        let parts = option.value.split(separator: ":")
        guard parts.count == 3,
              parts[0] == "scale",
              StateAssessment.keys.contains(String(parts[1])) else { return }
        if let score = Int(parts[2]), (1...5).contains(score) { dailyScaleAnswers[String(parts[1])] = score }
        dailyScaleIndex += 1
        if dailyScaleIndex < dailyScaleItems.count {
            showCurrentDailyScale()
            return
        }
        let jsonData = try? JSONSerialization.data(withJSONObject: dailyScaleAnswers, options: [.sortedKeys])
        let json = jsonData.flatMap { String(data: $0, encoding: .utf8) }
        saveAnswer(pending: pending,
                   answer: QuestionAnswer(label: pending.kind == .currentState ? "current_state" : "daily_reflection", freeText: json))
    }

    /// 追加: 夜の振り返りの現在項目を 1〜5 の選択肢で表示する（途中は「あとで」を出さない）。
    private func showCurrentDailyScale() {
        guard dailyScaleIndex < StateAssessment.keys.count else { return }
        keyboardView.showQuestionOptions(
            prompt: (currentPending?.adaptiveAssessmentTitle.map { $0 + "：" } ?? "") + StateAssessment.prompt(index: dailyScaleIndex, daily: currentPending?.kind == .nightReflection),
            options: StateAssessment.options(index: dailyScaleIndex), allowFreeText: false)
    }

    /// 追加:「あとで」。種別を snoozeInterval 後まで再表示しないよう記録してバナーを閉じる。
    private func handleSnooze() {
        guard let pending = currentPending else { return } // 追加: 質問が無ければ無視
        if currentCandidate?.isPreview == true {
            NSLog("[MFK-Narrative] preview dismissed locally id=\(pending.id)") // 追加: プレビューは端末状態も変更しない
            dismissBanner()
            return
        }
        guard canAnswerServerQuestion(pending) else { dismissBanner(); return }
        let now = Date() // 追加: 基準時刻
        narrativeState.markSnoozed(kind: pending.kind, until: now.addingTimeInterval(NarrativeConfig.snoozeInterval)) // 追加: snooze 記録
        NSLog("[MFK-Narrative] snooze kind=\(pending.kind.rawValue)") // 追加: デバッグ
        if pending.context.externalTrigger == "server-v2" { ResearchWorkflow.questionState(pending, "deferred") }
        dismissBanner() // 追加: バナーを閉じる
    }

    /// 追加: 回答保存フロー。NarrativeEvent を作り、解析（Mock）→ PMTT → repo.save → 状態更新までを行う。
    ///       この経路は textDocumentProxy を一切呼ばない。
    private func saveAnswer(pending: PendingQuestion, answer: QuestionAnswer) {
        if currentCandidate?.isPreview == true {
            NSLog("[MFK-Narrative] preview answer discarded locally id=\(pending.id)") // 追加: 保存・送信・セッション状態更新なし
            dismissBanner()
            return
        }
        guard canAnswerServerQuestion(pending) else { dismissBanner(); return }
        let now = Date() // 追加: 回答時刻
        if pending.kind == .weeklyRoutineCheck {
            guard let label = answer.label, answer.freeText == nil,
                  let event = WeeklyRoutineCheck.answer(label, for: pending, participantID: narrativeState.participantID, now: now)
            else { dismissBanner(); return }
            guard narrativeRepo.save(event) else { showResearchSaveFailure(); return }
            narrativeState.markAnsweredRequest(pending.id)
            narrativeState.markAnswered(kind: pending.kind, on: now)
            dismissBanner()
            return
        }
        let typing = typingMetrics.snapshot(now: now) // 追加: 打鍵特徴（本文なし）
        var event = NarrativeEvent.make(from: pending, answer: answer, typing: typing, answeredAt: now) // 追加: イベント生成

        // 追加: 解析は Mock（同期的に emotion/experienceType を算出）。UI を止めない軽量処理。
        let value = answer.label ?? answer.freeText // 追加: 判定入力
        let experience = narrativeAnalyzer.experienceClass(for: value, kind: pending.kind) // 追加: 経験タイプ
        let emotion = narrativeAnalyzer.emotionClass(for: value) // 追加: 感情ラベル
        event.narrative = NarrativeEvent.Narrative(summary: event.narrative?.summary, emotion: emotion, experienceType: experience) // 追加: 解析結果を反映
        event.pmtt = narrativePMTT.link(event: event) // 追加: PMTT ノード対応付け

        guard (answer.label.map { ResearchWorkflow.annotate(pending, value: $0) } ?? true),
              narrativeRepo.save(event) else {
            showResearchSaveFailure()
            return
        }
        narrativeState.markAnsweredRequest(pending.id)
        narrativeState.markAnswered(kind: pending.kind, on: now) // 追加: 当日回答済み・1日上限に反映
        narrativeState.updateTypingBaseline(with: typing) // 追加: 打鍵ベースライン更新

        consumeManualEventsIfNeeded(for: pending) // 追加: 外出/帰宅由来なら手動イベントを消費
        let confirmed = currentCandidate
        dismissBanner() // Restore typing first, regardless of classification.
        if pending.kind == .taskCheck, let confirmed, confirmed.question.id == pending.id,
           let value = answer.label, taskCategoriesEnabled, pendingCheck == nil {
            keyboardView.offerTaskCategory(confirmed: confirmed, value: value,
                                           owner: narrativeState.participantID, now: now)
        }
    }

    private func showResearchSaveFailure() {
        let alert = UIAlertController(title: "回答を保存できませんでした", message: "空き容量とApp Group設定を確認して、もう一度保存してください。", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "閉じる", style: .cancel))
        present(alert, animated: true)
    }

    /// 変更: 外出先/外出評価の回答を保存したら手動イベントを、センサー由来なら保留質問キューを取り除く（二重処理防止）。
    private func consumeManualEventsIfNeeded(for pending: PendingQuestion) {
        // 追加: センサー由来（sensor_pending）は保留質問キューを消費する。
        if pending.eventType == "sensor_pending" {
            _ = narrativeState.dequeuePendingKinds() // 追加: 消費して次回の再出題を防ぐ
            NSLog("[MFK-Narrative] pending kinds dequeued after \(pending.kind.rawValue)") // 追加: デバッグ
            return
        }
        guard pending.kind == .outingDestination || pending.kind == .outingEvaluation else { return } // 追加: 対象外は消費しない
        _ = narrativeState.dequeueAllManualEvents() // 追加: 消費して次回の再出題を防ぐ
        NSLog("[MFK-Narrative] manual events dequeued after \(pending.kind.rawValue)") // 追加: デバッグ
    }

    /// 追加: バナーを閉じて表示状態を初期化する。
    private func dismissBanner() {
        if let start = assessmentStartedAt { assessmentIntervals.append((start, Date())) }
        assessmentStartedAt = nil
        questionServer = nil
        weeklyValidation = nil
        weeklySelectionInFlight = false
        weeklyVerifiedAt = nil
        currentCandidate = nil // 追加: 表示中質問とプレビュー性を解除
        researchInputMode = false // 追加: 研究入力を確実に解除
        researchDraft = "" // 追加: 下書きを消す
        researchChosenOptionValue = nil // 追加: 選択退避を消す
        selectedActivityCategory = nil // 追加: 活動2段階の状態を消す
        dailyScaleAnswers.removeAll() // 追加: 夜5尺度の途中回答を消す
        dailyScaleIndex = 0
        keyboardView.hideQuestion() // 追加: 高さ0 + 非表示
    }

    // MARK: - 研究入力モード（自由記述）

    /// 追加:「自由入力」開始。研究入力モードへ入り、以降のフリック入力を researchDraft へ流す。
    private func enterResearchInputMode() {
        guard let pending = currentPending else { return } // 追加: 質問が無ければ無視
        // 変更: 活動質問で大分類を選んでいれば "other:<大分類>" を label に残す。
        if pending.kind == .activityCheck {
            researchChosenOptionValue = selectedActivityCategory.map { "other:\($0.value)" } ?? "other"
        } else {
            researchChosenOptionValue = nil // 追加: 選択肢は未選択（自由記述のみ）
        }
        researchDraft = "" // 追加: 下書き初期化
        researchInputMode = true
        assessmentStartedAt = Date() // 追加: モード ON（入力ハンドラの分岐に使う）
        keyboardView.setResearchFreeTextMode(true) // 追加: バナーを自由記述 UI へ
        keyboardView.setResearchDraft(researchDraft) // 追加: 空の下書きを表示
        NSLog("[MFK-Narrative] research-mode enter kind=\(pending.kind.rawValue)") // 追加: デバッグ
    }

    /// 追加: 自由記述「決定」。researchDraft を answer.freeText として保存する。
    private func commitResearchText() {
        guard let pending = currentPending else { return } // 追加: 質問が無ければ無視
        let trimmed = researchDraft.trimmingCharacters(in: .whitespacesAndNewlines) // 追加: 前後空白を除去
        let answer = QuestionAnswer(label: researchChosenOptionValue, freeText: trimmed.isEmpty ? nil : trimmed) // 追加: 回答生成
        NSLog("[MFK-Narrative] research-mode exit(commit) length=\(trimmed.count)") // 追加: デバッグ（本文は出さない）
        saveAnswer(pending: pending, answer: answer) // 追加: 保存フロー（内部で dismiss）
    }

    /// 追加: 自由記述「キャンセル」。保存せず選択肢表示へ戻す（質問は残す）。
    private func cancelResearchInputMode() {
        if let start = assessmentStartedAt { assessmentIntervals.append((start, Date())) }
        assessmentStartedAt = nil
        researchInputMode = false // 追加: モード OFF
        researchDraft = "" // 追加: 下書き破棄
        researchChosenOptionValue = nil // 追加: 選択退避破棄
        keyboardView.setResearchFreeTextMode(false) // 追加: 選択肢 UI へ戻す
        NSLog("[MFK-Narrative] research-mode exit(cancel)") // 追加: デバッグ
    }

    /// 追加: 研究入力中の下書きへ文字を追記してバナー表示を更新する（proxy には出さない）。
    private func appendResearchText(_ text: String) {
        researchDraft.append(text) // 追加: 下書きに追記
        keyboardView.setResearchDraft(researchDraft) // 追加: バナー表示更新
    }

    /// 追加: 研究入力中の下書きから1文字削除してバナー表示を更新する。
    private func deleteResearchText() {
        if !researchDraft.isEmpty { researchDraft.removeLast() } // 追加: 末尾1文字削除
        keyboardView.setResearchDraft(researchDraft) // 追加: バナー表示更新
    }

    // MARK: - 手動イベント（infoBar「記録」）

    /// 追加:「記録」→ 手動イベント4ボタンをバナーへ展開する。
    private func showManualEventPicker() {
        guard hasFullAccess else { return } // 追加: 研究イベント記録は Full Access 必須
        guard currentPending == nil, !researchInputMode else { return } // 追加: 質問表示中/研究入力中は開かない（同時1問）
        keyboardView.showManualEventPicker() // 追加: 手動イベントボタン表示
        NSLog("[MFK-Narrative] manual picker shown") // 追加: デバッグ
    }

    /// 追加:「情報」→ 親アプリが集めた HealthKit 活動量サマリーをバナーへ全画面表示する。
    /// App Group 共有の値を読むだけ（キーボードは HealthKit を直接読めない）。
    private func showInfoPage() {
        guard hasFullAccess else { return } // 追加: App Group 読み取りは Full Access 前提（記録ボタンと揃える）
        guard currentPending == nil, !researchInputMode else { return } // 追加: 質問表示中/研究入力中は開かない（同時1問）
        let context = researchContextStore.load() // 追加: 最新 Context（未保存なら nil）
        keyboardView.showInfo(text: Self.infoText(from: context)) // 追加: 7項目を整形して表示
    }

    /// 追加: Context を Info ページ用の複数行テキストへ整形する。値が無い項目は「--」。
    private static func infoText(from c: ResearchDeviceContext?) -> String {
        func line(_ title: String, _ value: Double?, scale: Double, unit: String, digits: Int) -> String {
            guard let v = value else { return "\(title)：--" } // 追加: nil は「--」
            let scaled = v / scale
            let num = String(format: "%.\(digits)f", scaled)
            return "\(title)：\(num) \(unit)"
        }
        return [
            line("歩数", c?.stepCount, scale: 1, unit: "歩", digits: 0),
            line("歩行距離", c?.walkingDistanceM, scale: 1000, unit: "km", digits: 2), // m → km
            line("登った階段", c?.flightsClimbed, scale: 1, unit: "階", digits: 0),
            line("活動エネルギー", c?.activeEnergyKcal, scale: 1, unit: "kcal", digits: 0),
            line("歩行速度", c?.walkingSpeedMps, scale: 1.0 / 3.6, unit: "km/h", digits: 1), // m/s → km/h（÷(1/3.6)=×3.6）
            line("歩幅", c?.walkingStepLengthM, scale: 0.01, unit: "cm", digits: 0),        // m → cm
            line("歩行非対称性", c?.walkingAsymmetryPct, scale: 1, unit: "%", digits: 1),
        ].joined(separator: "\n")
    }

    /// 追加: 手動イベントが選ばれた。起床は即記録、外出/帰宅/就寝はキューへ積んで再評価する。
    private func handleManualEvent(_ event: ManualEvent) {
        let now = Date() // 追加: 基準時刻
        switch event {
        case .wakeUp:
            // 追加: 起床は質問を伴わない ContextEvent として即保存（キューには積まない）。
            let snapshot = ContextSnapshot(timeOfDay: TimeOfDay.label(for: now),
                                           typingActive: false,
                                           calendarBusy: false,
                                           externalTrigger: "manual_wake_up") // 追加: 起床の文脈
            let ctx = ContextEvent(participantID: narrativeState.participantID,
                                   eventType: "wake_up",
                                   detectedAt: now,
                                   source: "keyboard",
                                   context: snapshot) // 追加: 文脈イベント生成
            narrativeRepo.saveContext(ctx) // 追加: 保存（throw しない）
            NSLog("[MFK-Narrative] manual event handled wake_up") // 追加: デバッグ
        case .outing, .returnHome, .sleep:
            // 追加: 外出/帰宅は質問トリガーの契機、就寝は夜の振り返りを可能にするためキューへ積む。
            narrativeState.enqueueManualEvent(event, at: now) // 追加: キュー投入
            NSLog("[MFK-Narrative] manual event handled \(event.rawValue)") // 追加: デバッグ
        }
        keyboardView.hideQuestion() // 追加: ピッカーを閉じる
        evaluateLocalNarrativeTriggers() // 変更: 手動イベント由来の質問はローカルで即座に出す
    }
}

// MARK: - KeyboardActionDelegate（KeyboardView からの入力を InputState / proxy へ反映）

extension KeyboardViewController: KeyboardActionDelegate {

    func keyboardDidInputKey(keyID: String, direction: FlickDirection) {
        guard let key = KanaTable.key(for: keyID), let text = key.character(for: direction) else { return }
        if researchInputMode {
            appendResearchText(keyboardView.inputMode == .katakana ? KanaTransform.toKatakana(text) : text)
            return
        }
        typingMetrics.recordKeystroke(at: Date())
        if inputState.currentResult.isConverting { commitAndInsert() }
        let result = inputState.input(kanaKeyID: keyID, direction: direction)
        sessionLogger.log(type: "kana", data: ["kana": text, "input_mode": String(describing: keyboardView.inputMode), "composition": result.composition,
                                             "candidates": "\(result.candidates.count)"])
        syncInline(result)
    }

    func keyboardDidInput(kana: String) {
        // 追加: 研究入力モード中は本文を researchDraft へ流し、proxy / inputState には一切触れない。
        if researchInputMode {
            appendResearchText(kana) // 追加: 下書きへ追記
            return // 追加: 通常入力経路へ進ませない
        }
        if keyboardView.inputMode == .alphabet || keyboardView.inputMode == .number || keyboardView.inputMode == .symbol {
            typingMetrics.recordKeystroke(at: Date())
            if !inputState.currentResult.composition.isEmpty { commitAndInsert() }
            textDocumentProxy.insertText(kana)
            sessionLogger.log(type: "kana", data: ["kana": kana, "input_mode": String(describing: keyboardView.inputMode)])
            sessionLogger.log(type: "commit", data: ["text": kana, "input_mode": String(describing: keyboardView.inputMode)])
            logContext()
            refreshInputTraits()
            return
        }
        typingMetrics.recordKeystroke(at: Date()) // 追加: 打鍵を集計（本文は渡さず時刻のみ）
        if inputState.currentResult.isConverting { commitAndInsert() }
        let result = inputState.input(fixed: kana)
        // 追加: 入力かなと未確定よみ・候補数を記録。
        sessionLogger.log(type: "kana", data: [
            "kana": kana,
            "input_mode": String(describing: keyboardView.inputMode),
            "composition": result.composition,
            "candidates": "\(result.candidates.count)",
        ])
        syncInline(result) // 変更: 未確定を入力欄へインライン反映
    }

    // 追加: 押された生のキー操作（キーID・フリック方向）を記録する。
    func keyboardDidPressKey(keyID: String, direction: String) {
        guard !researchInputMode else { return }
        sessionLogger.log(type: "key", data: ["keyID": keyID, "direction": direction])
    }

    func keyboardDidDeleteBackward() {
        defer { refreshInputTraits() }
        // 追加: 研究入力モード中は researchDraft を1文字削るだけ（proxy / inputState には触れない）。
        if researchInputMode {
            deleteResearchText() // 追加: 下書き末尾を削除
            return // 追加: 通常削除経路へ進ませない
        }
        if inputState.currentResult.composition.isEmpty {
            // 未確定が無ければ実テキストを削除。
            NSLog("[MFK] keyboardDidDeleteBackward -> proxy.deleteBackward (composition empty)") // 追加: 削除経路のデバッグ
            sessionLogger.log(type: "delete", data: ["target": "text", "input_mode": String(describing: keyboardView.inputMode)]) // 追加: 実テキスト削除を記録
            typingMetrics.recordBackspace(at: Date()) // 追加: backspace を集計（時刻のみ）
            textDocumentProxy.deleteBackward()
            logContext() // 追加: 実テキスト削除後のカーソル付近文脈を記録
        } else {
            typingMetrics.recordBackspace(at: Date())
            let result = inputState.deleteBackward()
            sessionLogger.log(type: "delete", data: ["target": "composition", "input_mode": String(describing: keyboardView.inputMode), "composition": result.composition]) // 追加: 未確定削除を記録
            syncInline(result) // 変更: 未確定を入力欄へインライン反映
        }
    }

    func keyboardDidToggleDakuten() {
        if researchInputMode {
            if let last = researchDraft.last { deleteResearchText(); appendResearchText(KanaTransform.cycled(String(last))) }
            return
        }
        if inputState.currentResult.isConverting { syncInline(inputState.cancelConversion()); return }
        let result = inputState.toggleDakuten()
        sessionLogger.log(type: "dakuten", data: ["composition": result.composition]) // 追加: 濁点トグルを記録
        syncInline(result) // 変更: 未確定を入力欄へインライン反映
    }

    func keyboardDidRequestConversion() {
        guard !researchInputMode, !inputState.currentResult.composition.isEmpty else { return }
        let result = inputState.requestConversion()
        conversionCount += 1 // 追加: 変換回数カウント
        // 追加: 変換要求とその結果（候補一覧・文節）を記録。
        sessionLogger.log(type: "conversion", data: [
            "composition": result.composition,
            "candidates": result.candidates.map { $0.value }.joined(separator: "|"),
            "segments": result.segments.map { $0.reading }.joined(separator: "|"),
            "count": "\(conversionCount)",
        ])
        syncInline(result) // 変更: 未確定を入力欄へインライン反映
    }

    func keyboardDidSelectCandidate(id: String) {
        if keyboardView.inputMode == .alphabet {
            guard !researchInputMode, id.hasPrefix("english:"), let index = Int(id.dropFirst(8)),
                  englishSuggestions.indices.contains(index), !englishSuggestionPrefix.isEmpty,
                  textDocumentProxy.documentContextBeforeInput?.hasSuffix(englishSuggestionPrefix) == true else { return }
            let word = englishSuggestions[index]
            for _ in englishSuggestionPrefix { textDocumentProxy.deleteBackward() }
            textDocumentProxy.insertText(word)
            sessionLogger.log(type: "candidate", data: ["id": id, "selected": word, "input_mode": "alphabet"])
            sessionLogger.log(type: "commit", data: ["text": word, "replaces": englishSuggestionPrefix, "input_mode": "alphabet"])
            refreshInputTraits()
            return
        }
        guard !researchInputMode, inputState.currentResult.candidates.contains(where: { $0.id == id }) else { return }
        // 候補選択 → その状態で確定して proxy へ挿入。
        let result = inputState.selectCandidate(id: id)
        // 追加: 選択された候補を記録。
        sessionLogger.log(type: "candidate", data: [
            "id": id,
            "selected": result.segments.map { $0.selected.value }.joined(),
        ])
        commitAndInsert()
    }

    func keyboardDidCommit() {
        commitAndInsert()
    }

    func keyboardDidCancelConversion() {
        let result = inputState.cancelConversion()
        sessionLogger.log(type: "cancel", data: ["composition": result.composition]) // 追加: 変換取消を記録
        syncInline(result) // 変更: 未確定を入力欄へインライン反映
    }

    func keyboardDidInputSpace() {
        // 追加: 研究入力モード中は下書きへ半角スペースを追記（proxy には触れない）。
        if researchInputMode {
            appendResearchText(" ") // 追加: 下書きへスペース追記
            return // 追加: 通常経路へ進ませない
        }
        if inputState.currentResult.composition.isEmpty {
            // 未確定が無ければ空白を直接入力。
            sessionLogger.log(type: "space", data: [:]) // 追加: 空白入力を記録
            if keyboardView.inputMode == .alphabet { correctEnglishWordIfEnabled() }
            textDocumentProxy.insertText(" ")
            refreshInputTraits()
            logContext() // 追加: 空白入力後のカーソル付近文脈を記録
        } else {
            // 未確定があれば変換を要求（一般的な IME の挙動）。
            let result = inputState.requestConversion()
            conversionCount += 1 // 追加: 変換回数カウント
            sessionLogger.log(type: "conversion", data: [ // 追加: スペース経由の変換も記録
                "composition": result.composition,
                "candidates": result.candidates.map { $0.value }.joined(separator: "|"),
                "count": "\(conversionCount)",
            ])
            syncInline(result) // 変更: 未確定を入力欄へインライン反映
        }
    }

    func keyboardDidTapReturn() {
        defer { refreshInputTraits() }
        // 追加: 研究入力モード中は改行を下書きへ追記（proxy には触れない）。
        if researchInputMode {
            appendResearchText("\n") // 追加: 下書きへ改行追記
            return // 追加: 通常経路へ進ませない
        }
        if inputState.currentResult.composition.isEmpty {
            sessionLogger.log(type: "return", data: [:]) // 追加: 改行を記録
            textDocumentProxy.insertText("\n")
            logContext() // 追加: 改行入力後のカーソル付近文脈を記録
        } else {
            // 未確定があれば確定（改行はしない、一般的な IME の確定挙動）。
            commitAndInsert()
        }
    }

    func keyboardDidMoveFocus(by offset: Int) {
        let result = inputState.moveFocus(by: offset)
        sessionLogger.log(type: "moveFocus", data: ["offset": "\(offset)", "focused": "\(result.focusedSegment)"]) // 追加: 文節フォーカス移動を記録
        syncInline(result) // 変更: 未確定を入力欄へインライン反映
    }

    func keyboardDidMoveCursor(by offset: Int) {
        // 未確定が無いときのみ実カーソルを移動。
        guard !researchInputMode, inputState.currentResult.composition.isEmpty else { return }
        sessionLogger.log(type: "moveCursor", data: ["offset": "\(offset)"]) // 追加: カーソル移動を記録
        textDocumentProxy.adjustTextPosition(byCharacterOffset: offset)
    }

    func keyboardDidChangeInputMode(_ mode: InputMode) {
        if !researchInputMode && !inputState.currentResult.composition.isEmpty { commitAndInsert() }
        inputState.setInputMode(mode)
        refreshInputTraits()
        sessionLogger.log(type: "inputMode", data: ["mode": "\(mode)"])
    }

    func keyboardWillBeginCursorControl() -> Bool {
        guard !researchInputMode else { return false }
        if !inputState.currentResult.composition.isEmpty { commitAndInsert() }
        return true
    }

    func keyboardDidTapNextKeyboard() {
        sessionLogger.log(type: "nextKeyboard", data: [:]) // 追加: 地球儀キーを記録
        advanceToNextInputMode()
    }
}
