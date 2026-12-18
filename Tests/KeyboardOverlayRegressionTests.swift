import XCTest
import UIKit
import MozcFlickShared

/// Standalone views only. The controller would access real settings, storage,
/// the proxy and remote data. No photos, real input, or live user state here.
@MainActor
final class KeyboardOverlayRegressionTests: XCTestCase {
    private func visible<T: UIView>(_ type: T.Type, in root: UIView) -> [T] {
        guard !root.isHidden && root.alpha > 0 else { return [] }
        var result = [T]()
        if let view = root as? T { result.append(view) }
        for child in root.subviews { result += visible(type, in: child) }
        return result
    }

    private func button(_ name: String, in view: UIView) -> UIButton? {
        visible(UIButton.self, in: view).first {
            $0.accessibilityLabel == name || $0.configuration?.title == name || $0.currentTitle == name
        }
    }

    private func tap(_ name: String, in view: UIView, file: StaticString = #filePath,
                     line: UInt = #line) throws {
        let control = try XCTUnwrap(button(name, in: view), "Missing \(name)", file: file, line: line)
        XCTAssertTrue(control.isEnabled, "Disabled \(name)", file: file, line: line)
        control.sendActions(for: .touchUpInside)
    }

    private func question() -> PendingQuestion {
        PendingQuestion(id: "synthetic-ui", participantID: "synthetic", kind: .morningMood,
                        prompt: "テスト用の質問", options: [
                            QuestionOption(label: "合成回答A", value: "answer-a"),
                            QuestionOption(label: "合成回答B", value: "answer-b")
                        ], allowFreeText: true, eventType: "fixture", detectedAt: Date(timeIntervalSince1970: 0),
                        context: ContextSnapshot(timeOfDay: "morning", typingActive: false,
                                                 calendarBusy: false, externalTrigger: nil))
    }

    private func result(count: Int = 4, reading: String = "こうほ") -> ConversionResult {
        // Deliberately repeated display text: selection must use the stable ID.
        ConversionResult(composition: reading, candidates: (0..<count).map {
            ConversionCandidate(id: "fixture:\($0)", value: "候補\($0 % 2)", reading: reading)
        })
    }

    func testCandidateRowsPreserveIDsAndStaleIndicesAreIgnoredAfterClear() throws {
        let host = KeyboardViewTestHost()
        defer { host.close() }
        let view = host.keyboard
        let spy = OverlayActionSpy()
        view.actionDelegate = spy
        view.update(with: result(count: 1))
        XCTAssertNil(button("候補一覧を開く", in: view.candidateBar))
        view.update(with: result(count: 16))
        host.layout()
        let bar = try XCTUnwrap(visible(UICollectionView.self, in: view.candidateBar).first)
        XCTAssertEqual(bar.numberOfItems(inSection: 0), 16)
        bar.delegate?.collectionView?(bar, didSelectItemAt: IndexPath(item: 2, section: 0))
        XCTAssertEqual(spy.events, ["select:fixture:2"])

        try tap("候補一覧を開く", in: view.candidateBar)
        host.layout()
        XCTAssertNotNil(button("候補一覧を閉じる", in: view.candidateBar))
        let list = try XCTUnwrap(visible(UICollectionView.self, in: view.candidateList).first)
        XCTAssertEqual(list.numberOfItems(inSection: 0), 16)
        list.delegate?.collectionView?(list, didSelectItemAt: IndexPath(item: 7, section: 0))
        XCTAssertTrue(view.candidateList.isHidden)
        XCTAssertEqual(spy.events, ["select:fixture:2", "select:fixture:7"])
        try tap("候補一覧を開く", in: view.candidateBar)
        try tap("閉じる", in: view.candidateList)
        XCTAssertTrue(view.candidateList.isHidden)
        try tap("候補一覧を開く", in: view.candidateBar)
        view.update(with: .empty)
        XCTAssertTrue(view.candidateList.isHidden)
        bar.delegate?.collectionView?(bar, didSelectItemAt: IndexPath(item: 2, section: 0))
        list.delegate?.collectionView?(list, didSelectItemAt: IndexPath(item: 7, section: 0))
        XCTAssertEqual(spy.events.count, 2, "An obsolete index must not select anything")

        view.setInputMode(.alphabet)
        view.setEnglishSuggestions(["blue", "blues", "bluebird"])
        let english = try XCTUnwrap(visible(UICollectionView.self, in: view.candidateBar).first)
        english.delegate?.collectionView?(english, didSelectItemAt: IndexPath(item: 1, section: 0))
        XCTAssertEqual(spy.events.last, "select:english:1")
        try tap("候補一覧を開く", in: view.candidateBar)
        view.setEnglishSuggestions([])
        XCTAssertTrue(view.candidateList.isHidden)
    }

    func testModeChangesRotationAndGlobeDoNotDuplicateInput() throws {
        let host = KeyboardViewTestHost()
        defer { host.close() }
        let view = host.keyboard
        let spy = OverlayActionSpy()
        view.actionDelegate = spy
        view.onInputModeList = { _, _ in XCTFail("VoiceOver activation is not a touch event") }
        view.returnTitle = "送信"
        for style: UIUserInterfaceStyle in [.light, .dark] {
            view.overrideUserInterfaceStyle = style
            for mode in InputMode.allCases {
                view.setInputMode(mode)
                for size in [CGSize(width: 320, height: 290), CGSize(width: 667, height: 250),
                             CGSize(width: 390, height: 290)] {
                    host.resize(to: size)
                    let keys = visible(FlickKeyButton.self, in: view)
                    let context = "\(mode) \(size) \(style.rawValue)"
                    XCTAssertFalse(keys.isEmpty, context)
                    for key in keys {
                        let rect = key.convert(key.bounds, to: view)
                        XCTAssertTrue(view.bounds.insetBy(dx: -0.5, dy: -0.5).contains(rect), context)
                        XCTAssertFalse(rect.isEmpty, context)
                        XCTAssertFalse(key.hasAmbiguousLayout, context)
                        XCTAssertFalse(key.hapticsEnabled, context)
                    }
                    XCTAssertFalse(view.candidateBar.hapticsEnabled)
                    XCTAssertFalse(view.candidateList.hapticsEnabled)
                    let enter = try XCTUnwrap(keys.first { $0.keyDefinition.action == .returnOrConfirm })
                    XCTAssertEqual(enter.accessibilityLabel, "送信", context)
                    let globe = try XCTUnwrap(keys.first { $0.keyDefinition.action == .nextKeyboard })
                    XCTAssertTrue(globe.allControlEvents.contains(.touchDown), context)
                    XCTAssertTrue(globe.allControlEvents.contains(.touchUpInside), context)
                    spy.events.removeAll()
                    XCTAssertTrue(globe.accessibilityActivate())
                    view.flickKeyButton(globe, didActivate: .center)
                    XCTAssertEqual(spy.events, ["globe"], context)
                }
            }
        }
    }

    func testPreviewDoesNotOfferFreeInputAndStepChangesReplaceOptions() throws {
        let host = KeyboardViewTestHost()
        defer { host.close() }
        let view = host.keyboard
        let banner = view.questionBanner
        var events = [String]()
        view.onQuestionOption = { events.append($0.value) }
        view.onQuestionSnooze = { events.append("snooze") }
        view.onFreeTextStart = { events.append("draft") }
        view.showQuestion(question(), isPreview: true)
        host.layout()
        XCTAssertTrue(visible(UILabel.self, in: banner).contains { $0.text == "プレビュー" })
        XCTAssertNil(button("自由入力", in: banner))
        try tap("合成回答B", in: banner)
        view.hideQuestion()

        view.showQuestion(question())
        XCTAssertFalse(visible(UILabel.self, in: banner).contains { $0.text == "プレビュー" })
        try tap("あとで", in: banner)
        view.showQuestionOptions(prompt: "次の設問", options: [QuestionOption(label: "次の回答", value: "next")],
                                 allowFreeText: false, showSnooze: false)
        XCTAssertNil(button("合成回答B", in: banner))
        XCTAssertNil(button("自由入力", in: banner))
        XCTAssertNil(button("あとで", in: banner))
        try tap("次の回答", in: banner)
        XCTAssertEqual(events, ["answer-b", "snooze", "next"])
    }

    func testFreeTextCancelAndCommitRestoreTheOriginalKeyboardFrame() throws {
        for height: CGFloat in [290, 250] {
            let host = KeyboardViewTestHost(height: height)
            defer { host.close() }
            let view = host.keyboard
            let spy = OverlayActionSpy()
            view.actionDelegate = spy
            let banner = view.questionBanner
            let baseBar = view.candidateBar.frame
            let baseKey = try XCTUnwrap(visible(FlickKeyButton.self, in: view).first)
            let baseRect = baseKey.convert(baseKey.bounds, to: view)
            var events = [String]()
            view.onFreeTextStart = { events.append("start") }
            view.onFreeTextCancel = { events.append("cancel") }
            view.onFreeTextCommit = { events.append("commit") }

            view.update(with: result())
            view.setCandidateListVisible(true)
            view.showQuestion(question())
            host.layout()
            XCTAssertEqual(view.bounds.height, height + KeyboardView.bannerVisibleHeight, accuracy: 0.5)
            XCTAssertTrue(view.candidateList.isHidden)
            XCTAssertTrue(view.candidateBar.isHidden)
            XCTAssertTrue(visible(FlickKeyButton.self, in: view).isEmpty)
            XCTAssertGreaterThan(banner.bounds.height, KeyboardView.bannerVisibleHeight)
            XCTAssertFalse(banner.hasAmbiguousLayout)
            for action in ["キャンセル", "決定"] {
                try tap("自由入力", in: banner)
                view.setResearchFreeTextMode(true)
                let draft = String(repeating: "仮の下書き", count: 20)
                view.setResearchDraft(draft)
                host.layout()
                XCTAssertEqual(view.bounds.height, height + KeyboardView.bannerVisibleHeight, accuracy: 0.5)
                XCTAssertEqual(banner.bounds.height, KeyboardView.bannerVisibleHeight, accuracy: 0.5)
                XCTAssertFalse(visible(FlickKeyButton.self, in: view).isEmpty)
                XCTAssertTrue(visible(UILabel.self, in: banner).contains { $0.text == draft })
                for name in ["決定", "キャンセル"] {
                    let control = try XCTUnwrap(button(name, in: banner))
                    let rect = control.convert(control.bounds, to: banner)
                    XCTAssertFalse(rect.isEmpty)
                    XCTAssertTrue(banner.bounds.insetBy(dx: -0.5, dy: -0.5).contains(rect))
                }
                try tap(action, in: banner)
                XCTAssertEqual(events.last, action == "キャンセル" ? "cancel" : "commit")
                if action == "キャンセル" {
                    view.setResearchFreeTextMode(false)
                    host.layout()
                    XCTAssertTrue(view.candidateBar.isHidden)
                    XCTAssertTrue(visible(FlickKeyButton.self, in: view).isEmpty)
                }
            }
            view.hideQuestion()
            host.layout()
            XCTAssertEqual(events, ["start", "cancel", "start", "commit"])
            XCTAssertTrue(spy.events.isEmpty, "Banner controls must not issue keyboard actions")
            XCTAssertTrue(banner.isHidden)
            XCTAssertEqual(view.bounds.height, height, accuracy: 0.5)
            XCTAssertEqual(view.candidateBar.frame, baseBar, "No blank strip after closing the draft")
            let restored = try XCTUnwrap(visible(FlickKeyButton.self, in: view).first)
            XCTAssertEqual(restored.convert(restored.bounds, to: view), baseRect)
        }
    }

    func testTaskIdentityThenOptionalCategoryKeepsTypingAndCandidateUI() throws {
        let host = KeyboardViewTestHost(width: 320, height: 250)
        defer { host.close() }
        let view = host.keyboard
        let q = try TaskCategoryFixture.question()
        let candidate = ProposalCandidate(question: q, isPreview: false)
        let spy = OverlayActionSpy()
        view.actionDelegate = spy
        var selected = [String]()
        var saved = [String]()
        view.configureTaskCategories(load: { done in done([]) }, save: { task, code in
            saved.append(task.classID + ":" + code)
            return true
        })
        view.onQuestionOption = { [weak view] option in
            selected.append(option.value)
            view?.hideQuestion()
            view?.offerTaskCategory(confirmed: candidate, value: option.value,
                                    owner: q.participantID, now: q.detectedAt)
        }
        func chooseIdentity(_ title: String) throws {
            let chip = try XCTUnwrap(button("今のタスクは？", in: view))
            XCTAssertFalse(view.candidateBar.isHidden)
            XCTAssertTrue(view.questionBanner.isHidden)
            XCTAssertNotNil(button("あとで", in: view))
            let actions = try XCTUnwrap(chip.menu).children.compactMap { $0 as? UIAction }
            XCTAssertEqual(actions.map(\.title), q.options.map(\.label))
            let action = try XCTUnwrap(actions.first { $0.title == title })
            let trigger = UIButton(type: .system)
            trigger.addAction(action, for: .touchUpInside)
            trigger.sendActions(for: .touchUpInside)
        }
        view.update(with: result(count: 16))
        view.showQuestion(q)
        host.layout()
        add(host.attachment(named: "task-01-identify"))
        try chooseIdentity("新しいタスク")
        host.layout()
        let choose = try XCTUnwrap(button("作業の種類を選ぶ", in: view))
        let later = try XCTUnwrap(button("あとで", in: view))
        XCTAssertTrue(choose.showsMenuAsPrimaryAction)
        XCTAssertGreaterThanOrEqual(choose.bounds.width, 100)
        let title = try XCTUnwrap(choose.titleLabel)
        XCTAssertEqual(title.text, "作業の種類を選ぶ")
        XCTAssertGreaterThan(title.alpha, 0.95)
        XCTAssertFalse(title.isHidden || title.bounds.isEmpty)
        XCTAssertGreaterThanOrEqual(later.bounds.width, 44)
        XCTAssertFalse(view.candidateBar.isHidden)
        XCTAssertFalse(visible(FlickKeyButton.self, in: view).isEmpty)
        XCTAssertTrue(view.questionBanner.isHidden)
        XCTAssertEqual(selected, ["task_YYYY"])
        XCTAssertTrue(saved.isEmpty)
        add(host.attachment(named: "task-02-optional-footer-320"))
        let menu = try XCTUnwrap(choose.menu)
        XCTAssertEqual(menu.title, "新しいタスク（#12A731）")
        let groups = menu.children.compactMap { $0 as? UIMenu }
        XCTAssertEqual(groups.count, 7)
        let actions = groups.flatMap { $0.children.compactMap { $0 as? UIAction } }
        XCTAssertEqual(actions.count, 24)
        let desk = try XCTUnwrap(actions.first { $0.title == "デスクワーク" })
        let trigger = UIButton(type: .system)
        trigger.addAction(desk, for: .touchUpInside)
        trigger.sendActions(for: .touchUpInside)
        trigger.sendActions(for: .touchUpInside)
        XCTAssertEqual(saved, ["task_YYYY:desk_work"])
        XCTAssertNil(button("作業の種類を選ぶ", in: view))
        XCTAssertTrue(spy.events.isEmpty)
        host.layout()
        XCTAssertTrue(visible(UILabel.self, in: view).contains { $0.text == "デスクワーク（#12A731）で保存しました" })
        add(host.attachment(named: "task-03-saved"))
        let tools = try XCTUnwrap(button("記録・作業の分類・情報", in: view))
        XCTAssertNotNil(tools.menu?.children.first { $0.title == "作業の分類" })
        view.showQuestion(q)
        try chooseIdentity("前回と同じ作業")
        view.overrideUserInterfaceStyle = .dark
        host.resize(to: CGSize(width: 390, height: 290))
        add(host.attachment(named: "task-04-optional-footer-dark-390"))
        try tap("あとで", in: view)
        XCTAssertEqual(selected, ["task_YYYY", "task_XXXX"])
        XCTAssertEqual(saved, ["task_YYYY:desk_work"])
        XCTAssertNil(button("作業の種類を選ぶ", in: view))
        XCTAssertTrue(spy.events.isEmpty)
    }

    func testWeeklyPromptKeepsTypingAndAllChoicesSeparateFromTaskCategories() throws {
        let host = KeyboardViewTestHost(width: 320, height: 250)
        defer { host.close() }
        let view = host.keyboard
        let q = try WeeklyFixture.q()
        let spy = OverlayActionSpy()
        view.actionDelegate = spy
        var selected: [String] = []
        view.onQuestionOption = { [weak view] option in selected.append(option.value); view?.hideQuestion() }
        view.update(with: result(count: 16))
        host.layout()
        try tap("候補一覧を開く", in: view.candidateBar)
        for option in q.options {
            view.showQuestion(q)
            host.layout()
            XCTAssertTrue(view.questionBanner.isHidden)
            XCTAssertFalse(view.candidateList.isHidden)
            let chip = try XCTUnwrap(button("いつもの作業について", in: view))
            let menu = try XCTUnwrap(chip.menu)
            XCTAssertEqual(menu.title, q.prompt)
            let actions = menu.children.compactMap { $0 as? UIAction }
            XCTAssertEqual(actions.map(\.title), q.options.map(\.label))
            let trigger = UIButton(type: .system)
            trigger.addAction(try XCTUnwrap(actions.first { $0.title == option.label }), for: .touchUpInside)
            trigger.sendActions(for: .touchUpInside)
            trigger.sendActions(for: .touchUpInside) // stale action must be inert
        }
        XCTAssertEqual(selected, q.options.map(\.value))
        view.showQuestion(q); host.layout()
        try tap("見送る", in: view)
        XCTAssertEqual(selected.last, "routine_skip")
        XCTAssertTrue(spy.events.isEmpty)
        view.showQuestion(q, isPreview: true)
        XCTAssertFalse(view.isShowingFooterQuestion)
        view.setCheckPrompt("テスト用の安全確認")
        view.showQuestion(q)
        XCTAssertFalse(view.isShowingFooterQuestion)
        XCTAssertTrue(view.questionBanner.isHidden)
    }

    func testTaskDeferralNeverInterruptsConversionOrSavesAnUnknownID() throws {
        let host = KeyboardViewTestHost(width: 320, height: 250)
        defer { host.close() }
        let view = host.keyboard
        var q = try TaskCategoryFixture.question()
        let spy = OverlayActionSpy()
        view.actionDelegate = spy
        var snoozed = 0
        var saved = 0
        view.configureTaskCategories(load: { done in done([]) }, save: { _, _ in saved += 1; return true })
        view.onQuestionSnooze = { [weak view] in snoozed += 1; view?.hideQuestion() }
        view.update(with: result(count: 16))
        host.layout()
        try tap("候補一覧を開く", in: view.candidateBar)
        host.layout()
        view.showQuestion(q)
        host.layout()
        XCTAssertTrue(view.isShowingFooterQuestion)
        XCTAssertFalse(view.candidateList.isHidden)
        XCTAssertEqual(view.bounds.height, 250, accuracy: 0.5)
        try tap("あとで", in: view)
        host.layout()
        XCTAssertFalse(view.isShowingFooterQuestion)
        XCTAssertFalse(view.candidateList.isHidden)
        XCTAssertEqual(snoozed, 1)
        XCTAssertEqual(saved, 0)
        XCTAssertTrue(spy.events.isEmpty)
        view.showQuestion(q, isPreview: true)
        XCTAssertFalse(view.isShowingFooterQuestion)
        XCTAssertFalse(view.questionBanner.isHidden)
        view.hideQuestion()
        q.unclassifiedTaskIDs = nil
        view.showQuestion(q) // old servers use the pre-existing question UI
        XCTAssertFalse(view.isShowingFooterQuestion)
        XCTAssertFalse(view.questionBanner.isHidden)
    }

    func testTaskFollowUpRespectsPrivacyAndSafetyChecksAndInvalidatesStaleActions() throws {
        let host = KeyboardViewTestHost()
        defer { host.close() }
        let view = host.keyboard
        let q = try TaskCategoryFixture.question()
        var saves = 0
        func offer(_ key: String, preview: Bool = false) {
            view.offerTaskCategory(confirmed: ProposalCandidate(question: q, isPreview: preview),
                                   value: key, owner: q.participantID, now: q.detectedAt)
        }
        offer("task_XXXX")
        XCTAssertNil(button("作業の種類を選ぶ", in: view))
        view.configureTaskCategories(load: { done in done(nil) }, save: { _, _ in saves += 1; return true })
        for key in ["task_named", "task_absent", "unknown"] {
            offer(key)
            XCTAssertNil(button("作業の種類を選ぶ", in: view))
        }
        offer("task_XXXX", preview: true)
        XCTAssertNil(button("作業の種類を選ぶ", in: view))
        offer("task_XXXX")
        let menu = try XCTUnwrap(button("作業の種類を選ぶ", in: view)?.menu)
        let first = try XCTUnwrap((menu.children.first as? UIMenu)?.children.first as? UIAction)
        view.setCheckPrompt("確認してください")
        host.layout()
        XCTAssertNotNil(button("チェック", in: view))
        XCTAssertNil(button("作業の種類を選ぶ", in: view))
        offer("task_YYYY")
        XCTAssertNil(button("作業の種類を選ぶ", in: view))
        view.clearCheckPrompt()
        offer("task_YYYY")
        let trigger = UIButton(type: .system)
        trigger.addAction(first, for: .touchUpInside)
        trigger.sendActions(for: .touchUpInside)
        XCTAssertEqual(saves, 0)
        view.toolsAvailable = false
        XCTAssertNil(button("作業の種類を選ぶ", in: view))
        XCTAssertNil(button("記録・作業の分類・情報", in: view))
        XCTAssertFalse(try XCTUnwrap(button("記録・情報", in: view)).isEnabled)
    }

    func testLeavingTaskSessionRestoresScheduleNotPreviousClassification() throws {
        let host = KeyboardViewTestHost(width: 320, height: 250)
        defer { host.close() }
        let view = host.keyboard
        let q = try TaskCategoryFixture.question()
        let candidate = ProposalCandidate(question: q, isPreview: false)
        view.setInfoText("次の予定 12:00")
        view.configureTaskCategories(load: { $0([]) }, save: { _, _ in true })
        for label in ["デスクワーク", "勉強・研究"] {
            view.offerTaskCategory(confirmed: candidate, value: "task_YYYY", owner: q.participantID,
                                   now: q.detectedAt)
            let menu = try XCTUnwrap(button("作業の種類を選ぶ", in: view)?.menu)
            let actions = menu.children.compactMap { $0 as? UIMenu }.flatMap(\.children)
            let action = try XCTUnwrap(actions.first { $0.title == label } as? UIAction)
            let trigger = UIButton(type: .system)
            trigger.addAction(action, for: .touchUpInside)
            trigger.sendActions(for: .touchUpInside)
            XCTAssertTrue(visible(UILabel.self, in: view).contains { $0.text?.hasPrefix(label) == true })
        }
        view.configureTaskCategories(load: nil, save: nil)
        XCTAssertTrue(visible(UILabel.self, in: view).contains { $0.text == "次の予定 12:00" })
    }

    func testCompactConfirmedTaskTitlesKeepBothCodeAndDate() throws {
        let list = try JSONDecoder().decode(ConfirmedTaskList.self, from: TaskCategoryFixture.server("list"))
        let targets = try XCTUnwrap(list.targets(for: TaskCategoryFixture.owner))
        let history = TaskCategoryMenu.history(targets) { _, _ in }
        XCTAssertEqual(history.first?.title, "デスクワーク #5A2222")
        XCTAssertEqual(history.first?.subtitle, "前回 11月18日 12時")
        let custom = TaskCategoryMenu.caption("会議・打合せ（#12A731）・進捗確認", key: "task_YYYY")
        XCTAssertEqual(custom.title, "会議・打合せ #12A731")
        XCTAssertEqual(custom.subtitle, "進捗確認")
        // Neither a lookalike name nor the wrong ID is interpreted as a category.
        XCTAssertNil(TaskCategoryMenu.caption("名前（#12A731）・詳細", key: "task_YYYY").subtitle)
        XCTAssertNil(TaskCategoryMenu.caption(targets[0].title, key: "task_YYYY").subtitle)
    }

    func testTaskEditMenuUsesCurrentLabelAndOffersRemovalOnlyForClassifiedTasks() throws {
        let targets = try XCTUnwrap(try TaskCategoryFixture.list().targets(for: TaskCategoryFixture.owner))
        let history = TaskCategoryMenu.history(targets) { _, _ in }
        XCTAssertEqual(history.map(\.title), targets.map(\.title))
        var codes = [String]()
        let menu = TaskCategoryMenu.choices(for: targets[1]) { codes.append($0) }
        let groups = menu.compactMap { $0 as? UIMenu }
        let selected = groups.flatMap(\.children).compactMap { $0 as? UIAction }.filter { $0.state == .on }
        XCTAssertEqual(selected.map(\.title), ["デスクワーク"])
        let clear = try XCTUnwrap(menu.last as? UIAction)
        XCTAssertEqual(clear.title, "未分類に戻す")
        let trigger = UIButton(type: .system)
        trigger.addAction(clear, for: .touchUpInside)
        trigger.sendActions(for: .touchUpInside)
        XCTAssertEqual(codes, ["unclassified"])
        XCTAssertEqual(TaskCategoryMenu.choices(for: targets[2]) { _ in }.count, 7)
    }

    func testTaskHistoryRemainsAvailableWhileFooterQuestionsAreVisible() throws {
        let host = KeyboardViewTestHost(width: 320, height: 250)
        defer { host.close() }
        let view = host.keyboard
        let targets = try XCTUnwrap(try TaskCategoryFixture.list().targets(for: TaskCategoryFixture.owner))
        view.configureTaskCategories(load: { $0(targets) }, save: { _, _ in
            XCTFail("The list must not save a category during a question")
            return false
        })
        func checkReadOnlyTools() throws {
            host.layout()
            let tools = try XCTUnwrap(button("作業の一覧", in: view))
            XCTAssertTrue(tools.isEnabled)
            XCTAssertEqual(tools.menu?.children.map(\.title), ["作業の一覧"])
            XCTAssertFalse(view.candidateBar.isHidden)
        }
        view.setInfoText("通常の予定")
        let tools = try XCTUnwrap(button("記録・作業の分類・情報", in: view))
        XCTAssertEqual(tools.menu?.children.map(\.title), ["記録", "作業の分類", "情報"])
        let oldRecord = try XCTUnwrap(tools.menu?.children.first as? UIAction)
        var recordTaps = 0
        view.onRecordTap = { recordTaps += 1 }
        view.setCheckPrompt("帰宅しましたか？")
        try checkReadOnlyTools()
        XCTAssertNotNil(button("チェック", in: view))
        let trigger = UIButton(type: .system)
        trigger.addAction(oldRecord, for: .touchUpInside)
        trigger.sendActions(for: .touchUpInside)
        XCTAssertEqual(recordTaps, 0)
        view.clearCheckPrompt()

        view.showQuestion(try TaskCategoryFixture.question())
        try checkReadOnlyTools()
        XCTAssertNotNil(button("今のタスクは？", in: view))
        view.hideQuestion()

        view.showQuestion(try WeeklyFixture.q())
        try checkReadOnlyTools()
        XCTAssertNotNil(button("いつもの作業について", in: view))
        view.hideQuestion()
        XCTAssertEqual(tools.menu?.children.map(\.title), ["記録", "作業の分類", "情報"])
    }

    func testReadOnlyHistoryShowsEntriesAndKeepsFailureSeparateFromEmpty() throws {
        let targets = try XCTUnwrap(try TaskCategoryFixture.list().targets(for: TaskCategoryFixture.owner))
        let rows = TaskCategoryMenu.history(targets, readOnly: true) { _, _ in XCTFail("Read-only row mutated history") }
        XCTAssertEqual(rows.count, targets.count + 1)
        XCTAssertTrue(rows.allSatisfy { ($0 as? UIAction)?.attributes.contains(.disabled) == true })
        XCTAssertEqual(rows.dropFirst().map(\.title), targets.map { TaskCategoryMenu.caption($0.title, key: $0.classID).title })
        XCTAssertEqual(TaskCategoryMenu.history([], readOnly: true) { _, _ in }.first?.title, "確認済みの作業はまだありません")
        XCTAssertEqual(TaskCategoryMenu.history(nil, readOnly: true) { _, _ in }.first?.title, "作業の一覧を取得できませんでした")
    }

    func testCheckMenuManualEventsAndInfoDispatchWithoutKeyboardActions() throws {
        let host = KeyboardViewTestHost(width: 320, height: 250)
        defer { host.close() }
        let view = host.keyboard
        view.overrideUserInterfaceStyle = .dark
        let spy = OverlayActionSpy()
        view.actionDelegate = spy
        let banner = view.questionBanner
        var events = [String]()
        view.onCheck = { events.append("check") }
        view.onRecordTap = { events.append("record") }
        view.onInfoTap = { events.append("info") }
        view.onManualEvent = { events.append($0.rawValue) }
        view.onInfoClose = { events.append("close") }
        XCTAssertNil(button("チェック", in: view))
        view.setCheckPrompt("合成した確認メッセージ")
        host.layout()
        try tap("チェック", in: view)
        XCTAssertEqual(events, ["check"])
        view.clearCheckPrompt()
        view.setInfoText("予定のテスト")
        host.layout()
        XCTAssertNil(button("チェック", in: view))
        let tools = try XCTUnwrap(button("記録・情報", in: view))
        XCTAssertTrue(tools.showsMenuAsPrimaryAction)
        let actions = try XCTUnwrap(tools.menu).children.compactMap { $0 as? UIAction }
        // Run the actual menu actions on a local control, not via private menu APIs.
        for name in ["記録", "情報"] {
            let action = try XCTUnwrap(actions.first { $0.title == name })
            let trigger = UIButton(type: .system)
            trigger.addAction(action, for: .touchUpInside)
            trigger.sendActions(for: .touchUpInside)
        }
        view.showManualEventPicker()
        host.layout()
        for event in ManualEvent.allCases {
            try tap(event.displayName, in: banner)
        }
        view.hideQuestion()
        let summary = (1...7).map { "テスト項目\($0)：--" }.joined(separator: "\n")
        view.showInfo(text: summary)
        host.layout()
        try tap("閉じる", in: banner)
        view.hideQuestion()
        XCTAssertEqual(events, ["check", "record", "info"] + ManualEvent.allCases.map(\.rawValue) + ["close"])
        XCTAssertTrue(spy.events.isEmpty)
        XCTAssertFalse(view.candidateBar.isHidden)
    }
}

private final class OverlayActionSpy: KeyboardActionDelegate {
    var events = [String]()
    func keyboardDidInput(kana: String) { events.append("input") }
    func keyboardDidInputKey(keyID: String, direction: FlickDirection) { events.append("kana") }
    func keyboardWillBeginCursorControl() -> Bool { events.append("cursor"); return false }
    func keyboardDidPressKey(keyID: String, direction: String) { events.append("key") }
    func keyboardDidDeleteBackward() { events.append("delete") }
    func keyboardDidToggleDakuten() { events.append("dakuten") }
    func keyboardDidRequestConversion() { events.append("convert") }
    func keyboardDidSelectCandidate(id: String) { events.append("select:\(id)") }
    func keyboardDidCommit() { events.append("commit") }
    func keyboardDidCancelConversion() { events.append("cancel") }
    func keyboardDidInputSpace() { events.append("space") }
    func keyboardDidTapReturn() { events.append("return") }
    func keyboardDidMoveFocus(by offset: Int) { events.append("focus") }
    func keyboardDidMoveCursor(by offset: Int) { events.append("move") }
    func keyboardDidChangeInputMode(_ mode: InputMode) { events.append("mode") }
    func keyboardDidTapNextKeyboard() { events.append("globe") }
}
