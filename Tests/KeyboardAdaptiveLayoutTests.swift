import UIKit
import XCTest
import MozcFlickShared

/// Tests the new adaptive layout API. Requires setKeyboardType(_:) and
/// setNeedsInputModeSwitchKey(_:); not part of the earlier baseline.
@MainActor
final class KeyboardAdaptiveLayoutTests: XCTestCase {
    private func makeKeyboard() -> KeyboardView {
        let view = KeyboardView()
        view.translatesAutoresizingMaskIntoConstraints = true
        view.frame = CGRect(x: 0, y: 0, width: 320, height: 290)
        view.hapticsEnabled = false
        view.layoutIfNeeded()
        return view
    }

    private func descendants<T: UIView>(_ type: T.Type, in view: UIView) -> [T] {
        guard !view.isHidden && view.alpha > 0 else { return [] }
        var result = [T]()
        if let value = view as? T { result.append(value) }
        for child in view.subviews { result += descendants(type, in: child) }
        return result
    }

    private func keys(_ view: KeyboardView, _ action: KeyAction) -> [FlickKeyButton] {
        descendants(FlickKeyButton.self, in: view).filter { $0.keyDefinition.action == action }
    }

    func testHostProvidedGlobeIsNotDuplicatedOrReplacedByADeadKey() throws {
        let view = makeKeyboard()
        for mode in InputMode.allCases {
            view.setInputMode(mode)
            view.setNeedsInputModeSwitchKey(true)
            view.layoutIfNeeded()
            XCTAssertEqual(keys(view, .nextKeyboard).count, 1)
            let withGlobe = try XCTUnwrap(keys(view, .space).first).bounds.width
            view.setNeedsInputModeSwitchKey(false)
            view.layoutIfNeeded()
            XCTAssertEqual(view.inputMode, mode)
            XCTAssertTrue(keys(view, .nextKeyboard).isEmpty)
            if mode == .hiragana || mode == .katakana {
                let shortcut = try XCTUnwrap(keys(view, .setInputMode(.symbol)).first)
                XCTAssertTrue(shortcut.accessibilityActivate())
                XCTAssertEqual(view.inputMode, .symbol)
                view.setInputMode(mode)
            } else {
                XCTAssertGreaterThan(try XCTUnwrap(keys(view, .space).first).bounds.width, withGlobe)
            }
            view.setNeedsInputModeSwitchKey(true)
            view.layoutIfNeeded()
            XCTAssertEqual(keys(view, .nextKeyboard).count, 1)
            for action: KeyAction in [.space, .backspace, .returnOrConfirm] {
                XCTAssertEqual(keys(view, action).count, 1)
            }
        }
    }

    func testFieldShortcutsRefreshWithoutLosingLettersOrChangingModes() {
        let view = makeKeyboard()
        let fields: [(UIKeyboardType, Set<String>)] = [
            (.emailAddress, ["@", "."]), (.URL, [".", "/"]),
            (.twitter, ["@", "#"]), (.webSearch, ["."]), (.default, [])
        ]
        let punctuation: Set<String> = ["@", ".", "/", "#"]
        for globe in [false, true] {
            view.setNeedsInputModeSwitchKey(globe)
            view.setInputMode(.alphabet)
            for (field, expected) in fields {
                view.setKeyboardType(field)
                view.layoutIfNeeded()
                let controls = descendants(FlickKeyButton.self, in: view)
                let characters = controls.compactMap { key -> String? in
                    if case .input(let text) = key.keyDefinition.action { return text }
                    return nil
                }
                XCTAssertEqual(view.inputMode, .alphabet)
                XCTAssertEqual(Set(characters).intersection(punctuation), expected)
                XCTAssertEqual(characters.filter { punctuation.contains($0) }.count, expected.count)
                XCTAssertTrue(Set("abcdefghijklmnopqrstuvwxyz".map(String.init)).isSubset(of: Set(characters)))
                XCTAssertEqual(keys(view, .nextKeyboard).count, globe ? 1 : 0)
                for control in controls {
                    let rect = control.convert(control.bounds, to: view)
                    XCTAssertFalse(rect.isEmpty)
                    XCTAssertTrue(view.bounds.insetBy(dx: -0.5, dy: -0.5).contains(rect))
                }
            }
        }

        for mode: InputMode in [.hiragana, .katakana, .number, .symbol] {
            view.setInputMode(mode)
            let original = descendants(FlickKeyButton.self, in: view).map { $0.keyDefinition.action }
            view.setKeyboardType(.emailAddress)
            XCTAssertEqual(view.inputMode, mode)
            XCTAssertEqual(descendants(FlickKeyButton.self, in: view).map { $0.keyDefinition.action }, original)
            view.setKeyboardType(.default)
        }
    }

    func testFocusedCandidateFollowsSelectionThenManualScrollPersistsUntilReadingChanges() throws {
        let view = makeKeyboard()
        func result(_ reading: String, selected: Int) -> ConversionResult {
            let rows = (0..<40).map { i in
                ConversionCandidate(id: "id:\(i)", value: "合成候補\(i)", reading: reading)
            }
            let segment = ConversionSegment(reading: reading, selected: rows[selected], candidates: rows)
            return ConversionResult(composition: reading, segments: [segment], candidates: rows, isConverting: true)
        }
        view.update(with: result("よみ", selected: 0))
        view.setCandidateListVisible(true)
        view.layoutIfNeeded()
        let bar = try XCTUnwrap(descendants(UICollectionView.self, in: view.candidateBar).first)
        let list = try XCTUnwrap(descendants(UICollectionView.self, in: view.candidateList).first)
        let last = IndexPath(item: 39, section: 0)
        view.update(with: result("よみ", selected: last.item))
        view.layoutIfNeeded()
        for collection in [bar, list] {
            collection.layoutIfNeeded()
            XCTAssertEqual(collection.dataSource?.collectionView(collection, numberOfItemsInSection: 0), 40)
            let attributes = try XCTUnwrap(collection.layoutAttributesForItem(at: last))
            XCTAssertTrue(collection.bounds.insetBy(dx: -1, dy: -1).contains(attributes.frame))
            collection.setContentOffset(.zero, animated: false)
        }
        view.update(with: result("よみ", selected: last.item))
        view.layoutIfNeeded()
        XCTAssertEqual(bar.contentOffset.x, 0, accuracy: 1)
        XCTAssertEqual(list.contentOffset.y, 0, accuracy: 1)

        bar.setContentOffset(CGPoint(x: 100, y: 0), animated: false)
        list.setContentOffset(CGPoint(x: 0, y: 100), animated: false)
        view.frame.size = CGSize(width: 667, height: 250)
        view.layoutIfNeeded()
        XCTAssertLessThanOrEqual(bar.contentOffset.x, max(0, bar.contentSize.width - bar.bounds.width) + 1)
        XCTAssertLessThanOrEqual(list.contentOffset.y, max(0, list.contentSize.height - list.bounds.height) + 1)
        view.update(with: result("つぎ", selected: 0))
        view.layoutIfNeeded()
        XCTAssertEqual(bar.contentOffset.x, 0, accuracy: 1)
        XCTAssertEqual(list.contentOffset.y, 0, accuracy: 1)
    }

    func testManualPickerCanBeDismissedWithoutRecordingAnEvent() throws {
        let view = makeKeyboard()
        var closeCount = 0
        view.onInfoClose = { closeCount += 1 }
        view.onManualEvent = { _ in XCTFail("Cancelling must not record an event") }
        view.showManualEventPicker()
        view.layoutIfNeeded()
        let cancel = try XCTUnwrap(descendants(UIButton.self, in: view.questionBanner).first {
            $0.configuration?.title == "キャンセル" || $0.currentTitle == "キャンセル"
        })
        cancel.sendActions(for: .touchUpInside)
        XCTAssertEqual(closeCount, 1)
    }

    func testDraftDoesNotAdvertiseHostActionsOrConversion() throws {
        let view = makeKeyboard()
        view.returnTitle = "検索"
        for mode: InputMode in [.hiragana, .katakana] {
            view.setInputMode(mode)
            view.update(with: ConversionResult(composition: "てすと"))
            view.setResearchFreeTextMode(true)
            XCTAssertEqual(keys(view, .space).first?.accessibilityLabel, "空白")
            XCTAssertEqual(keys(view, .returnOrConfirm).first?.accessibilityLabel, "改行")
            XCTAssertFalse(try XCTUnwrap(keys(view, .nextCandidate).first).isEnabled)
            view.hideQuestion()
            XCTAssertEqual(keys(view, .space).first?.accessibilityLabel, "変換")
            XCTAssertEqual(keys(view, .returnOrConfirm).first?.accessibilityLabel, "確定")
            XCTAssertTrue(try XCTUnwrap(keys(view, .nextCandidate).first).isEnabled)
            view.update(with: .empty)
            XCTAssertEqual(keys(view, .returnOrConfirm).first?.accessibilityLabel, "検索")
        }
    }

    /// XCTest attachments for human review, not a pixel-diff assertion. Never
    /// include a window, document proxy, live schedule or health information.
    func testSyntheticAdaptiveLayoutAttachments() throws {
        let view = makeKeyboard()
        view.setNeedsInputModeSwitchKey(false)
        view.overrideUserInterfaceStyle = .light
        view.frame.size = CGSize(width: 390, height: 290)
        view.setInfoText("テスト予定 12:00")
        attach(view, named: "adaptive-kana-system-globe")
        view.overrideUserInterfaceStyle = .dark
        view.frame.size = CGSize(width: 320, height: 290)
        view.setInputMode(.alphabet)
        view.setKeyboardType(.emailAddress)
        view.returnTitle = "次へ"
        attach(view, named: "adaptive-email-compact-dark")
        view.setKeyboardType(.default)
        view.setNeedsInputModeSwitchKey(true)
        let shift = try XCTUnwrap(keys(view, .shift).first)
        view.flickKeyButton(shift, didActivate: .center)
        view.flickKeyButton(shift, didActivate: .center)
        attach(view, named: "adaptive-caps-compact-dark")
        view.frame.size = CGSize(width: 320, height: 350)
        view.overrideUserInterfaceStyle = .light
        let question = PendingQuestion(
            id: "fixture", participantID: "synthetic", kind: .placeCheck,
            prompt: "テスト用：どちらの部屋ですか？",
            options: [QuestionOption(label: "合成の部屋A", value: "A"),
                      QuestionOption(label: "合成の部屋B", value: "B")],
            allowFreeText: false, eventType: "fixture", detectedAt: Date(timeIntervalSince1970: 0),
            context: ContextSnapshot(timeOfDay: "morning", typingActive: false,
                                     calendarBusy: false, externalTrigger: nil))
        view.showQuestion(question, isPreview: true)
        attach(view, named: "adaptive-question-preview")
        view.hideQuestion()
        view.overrideUserInterfaceStyle = .dark
        view.showManualEventPicker()
        attach(view, named: "adaptive-manual-events")
        view.hideQuestion()
        view.frame.size = CGSize(width: 667, height: 310)
        view.showInfo(text: (1...7).map { "サンプル項目\($0)：--" }.joined(separator: "\n"))
        attach(view, named: "adaptive-info-landscape")
    }

    private func attach(_ view: KeyboardView, named name: String) {
        view.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        let renderer = UIGraphicsImageRenderer(size: view.bounds.size, format: format)
        let image = renderer.image { view.layer.render(in: $0.cgContext) }
        let attachment = XCTAttachment(image: image, quality: .original)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
