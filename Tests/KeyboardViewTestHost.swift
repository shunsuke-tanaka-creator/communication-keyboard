import UIKit
import XCTest

/// A synthetic, layout-only parent. A detached view with an unchanged frame
/// may never run a second Auto Layout pass after a key or constraint swap.
/// Never load the extension controller, document proxy or live App Group here.
@MainActor
final class KeyboardViewTestHost {
    let keyboard: KeyboardView
    private let window: UIWindow
    private let root = UIViewController()
    private let widthConstraint: NSLayoutConstraint
    private let heightConstraint: NSLayoutConstraint
    private var baseHeight: CGFloat
    private var extraHeight: CGFloat = 0

    init(width: CGFloat = 320, height: CGFloat = 290) {
        let view = KeyboardView()
        keyboard = view
        baseHeight = height
        widthConstraint = view.widthAnchor.constraint(equalToConstant: width)
        heightConstraint = view.heightAnchor.constraint(equalToConstant: height)
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 720, height: 640))
        window.rootViewController = root
        view.translatesAutoresizingMaskIntoConstraints = false
        view.applySettings(toggleInput: true, flickOnly: true, haptics: false)
        root.view.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: root.view.topAnchor),
            view.leadingAnchor.constraint(equalTo: root.view.leadingAnchor),
            widthConstraint, heightConstraint
        ])
        view.onRequiredExtraHeightChanged = { [weak self] extra in
            guard let self else { return }
            self.extraHeight = extra
            self.heightConstraint.constant = self.baseHeight + extra
        }
        window.makeKeyAndVisible()
        layout()
    }

    func resize(to size: CGSize) {
        widthConstraint.constant = size.width
        baseHeight = size.height
        heightConstraint.constant = baseHeight + extraHeight
        layout()
    }

    func layout(file: StaticString = #filePath, line: UInt = #line) {
        window.layoutIfNeeded()
        root.view.layoutIfNeeded()
        keyboard.layoutIfNeeded()
        XCTAssertEqual(keyboard.bounds.width, widthConstraint.constant, accuracy: 0.5, file: file, line: line)
        XCTAssertEqual(keyboard.bounds.height, heightConstraint.constant, accuracy: 0.5, file: file, line: line)
    }

    func close() {
        window.isHidden = true
        window.rootViewController = nil
    }

    /// Render the synthetic keyboard only, not the host window. Catch blank
    /// images caused by newly rebuilt keys still having zero-size frames.
    func attachment(named name: String) -> XCTAttachment {
        layout()
        if keyboard.candidateBar.isHidden {
            XCTAssertFalse(keyboard.questionBanner.isHidden, name)
            XCTAssertFalse(keyboard.questionBanner.bounds.isEmpty, name)
        } else {
            let keys = visibleKeys(in: keyboard)
            XCTAssertFalse(keys.isEmpty, name)
            XCTAssertTrue(keys.allSatisfy { !$0.bounds.isEmpty }, "Unlaid-out keys: \(name)")
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        let renderer = UIGraphicsImageRenderer(size: keyboard.bounds.size, format: format)
        let image = renderer.image { keyboard.layer.render(in: $0.cgContext) }
        let attachment = XCTAttachment(image: image, quality: .original)
        attachment.name = name
        attachment.lifetime = .keepAlways
        return attachment
    }

    private func visibleKeys(in view: UIView) -> [FlickKeyButton] {
        if view.isHidden || view.alpha == 0 { return [] }
        if let key = view as? FlickKeyButton { return [key] }
        return view.subviews.flatMap { visibleKeys(in: $0) }
    }
}
