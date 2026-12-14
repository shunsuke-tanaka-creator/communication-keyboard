import XCTest
import UIKit
import MozcFlickShared

/// Render only a standalone view with synthetic fixtures. Nothing from a host
/// application, a document proxy or the shared container belongs in these images.
@MainActor
final class KeyboardRenderingTests: XCTestCase {
    func testKeyboardLayouts() {
        render("kana", width: 390, height: 290, style: .light) { keyboard in
            keyboard.update(with: Self.kanaResult)
            keyboard.setInfoText("次の予定 12:00 テスト")
        }
        render("katakana-small", width: 320, height: 290, style: .dark) { keyboard in
            keyboard.setInputMode(.katakana)
            keyboard.setCheckPrompt("チェックのテスト")
        }
        render("qwerty", width: 402, height: 290, style: .light) { keyboard in
            keyboard.setInputMode(.alphabet)
            keyboard.setEnglishSuggestions(["blue", "blues", "bluebird", "blueberry"])
            keyboard.returnTitle = "検索"
        }
        render("numbers-landscape", width: 667, height: 250, style: .dark) { keyboard in
            keyboard.setInputMode(.number)
        }
        render("symbols-small", width: 320, height: 290, style: .light) { keyboard in
            keyboard.setInputMode(.symbol)
        }
        render("expanded", width: 390, height: 290, style: .dark) { keyboard in
            keyboard.update(with: Self.kanaResult)
            keyboard.setCandidateListVisible(true)
        }
        render("research-draft", width: 320, height: 350, style: .light,
               extraHeight: KeyboardView.bannerVisibleHeight) { keyboard in
            keyboard.setResearchFreeTextMode(true)
            keyboard.setResearchDraft("テスト用の下書き")
        }
    }

    private static var kanaResult: ConversionResult {
        let words = ["青空", "あおぞら", "アオゾラ", "青ぞら", "あお空", "青空色"]
        return ConversionResult(composition: "あおぞら", candidates: words.enumerated().map {
            ConversionCandidate(id: "test-\($0.offset)", value: $0.element, reading: "あおぞら")
        })
    }

    private func render(_ name: String, width: CGFloat, height: CGFloat,
                        style: UIUserInterfaceStyle, extraHeight: CGFloat = 0,
                        configure: (KeyboardView) -> Void) {
        let host = KeyboardViewTestHost(width: width, height: height - extraHeight)
        defer { host.close() }
        let keyboard = host.keyboard
        keyboard.overrideUserInterfaceStyle = style
        configure(keyboard)
        host.layout()
        XCTAssertEqual(keyboard.bounds.size, CGSize(width: width, height: height))
        XCTAssertFalse(keyboard.candidateBar.hasAmbiguousLayout)
        XCTAssertFalse(keyboard.candidateList.hasAmbiguousLayout)
        add(host.attachment(named: name))
    }
}
