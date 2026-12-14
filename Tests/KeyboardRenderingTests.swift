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
        render("research-draft", width: 320, height: 350, style: .light) { keyboard in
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
                        style: UIUserInterfaceStyle, configure: (KeyboardView) -> Void) {
        let frame = CGRect(x: 0, y: 0, width: width, height: height)
        let keyboard = KeyboardView()
        keyboard.translatesAutoresizingMaskIntoConstraints = true
        keyboard.overrideUserInterfaceStyle = style
        keyboard.frame = frame
        keyboard.hapticsEnabled = false
        keyboard.layoutIfNeeded()
        configure(keyboard)
        keyboard.layoutIfNeeded()
        XCTAssertEqual(keyboard.bounds.size, frame.size)
        XCTAssertFalse(keyboard.candidateBar.hasAmbiguousLayout)
        XCTAssertFalse(keyboard.candidateList.hasAmbiguousLayout)

        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        let renderer = UIGraphicsImageRenderer(size: frame.size, format: format)
        let image = renderer.image { keyboard.layer.render(in: $0.cgContext) }
        let attachment = XCTAttachment(image: image, quality: .original)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
