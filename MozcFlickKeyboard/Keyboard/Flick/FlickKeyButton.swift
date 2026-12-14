// FlickKeyButton.swift
// MozcFlickKeyboard — 1キーの UIControl。
//
// 機能:
//  - タップ / 4方向フリック判定（FlickGesture を利用）
//  - フリックガイド表示（指を置いた時に上下左右の候補文字を表示）
//  - キーポップアップ（押下中に現在方向の文字を拡大表示）
//  - 長押し（バックスペースの連続削除・段階加速に使用）
//  - 誤フリック抑制（距離/速度/角度しきい値）
//  - 触覚フィードバック（タップ時）
//
// 入力音について:
//  iOS の Custom Keyboard は Full Access 無しでは UIDevice.playInputClick / AudioServices の
//  クリック音を鳴らせない（RequestsOpenAccess が必要）。ここでは触覚フィードバックのみを既定とし、
//  クリック音は Full Access 前提の任意機能としてコメントで明記する。

import UIKit
import MozcFlickShared // 追加: 共有フレームワークの型を利用

/// FlickKeyButton の押下結果を受け取る委譲。
@MainActor protocol FlickKeyButtonDelegate: AnyObject {
    /// 指定方向で確定した（タップ or フリック）。
    func flickKeyButton(_ button: FlickKeyButton, didActivate direction: FlickDirection)
    /// 長押しが継続中（連続削除などのため）。開始からの経過で加速判定に使う。
    func flickKeyButtonDidRepeat(_ button: FlickKeyButton)
    func flickKeyButtonWillBeginCursorControl(_ button: FlickKeyButton) -> Bool
    func flickKeyButton(_ button: FlickKeyButton, didMoveCursorBy offset: Int)
}

final class FlickKeyButton: UIControl {

    weak var delegate: FlickKeyButtonDelegate?
    var onAccessibilityActivate: (() -> Void)?

    /// このキーの定義。
    let keyDefinition: KeyDefinition

    /// フリック判定しきい値。
    var thresholds: FlickThresholds = .standard

    /// 触覚フィードバック ON/OFF。
    var hapticsEnabled = true

    /// 長押しで連続リピートするキーか（バックスペース等）。
    var isRepeatable = false
    var displaysKatakana = false {
        didSet {
            guard displaysKatakana != oldValue else { return }
            guideView?.configure(with: keyDefinition.kanaKey, katakana: displaysKatakana)
            configureFlickActions()
        }
    }
    var usesCompactCaps = false {
        didSet { setNeedsLayout() }
    }
    private var shiftSelected = false
    private var primaryReturn = false
    private var touchIsActive = false
    private var isInsideCommand = true
    private weak var slideTarget: FlickKeyButton?
    private var isSlideHighlighted = false
    private var previousPoint = CGPoint.zero
    private var previousTimestamp: TimeInterval = 0
    private var cursorTimer: Timer?
    private var cursorGestureConsumed = false
    private var cursorControlAllowed = false
    private var cursorDrag = CursorDragState()

    private var isSpaceKey: Bool { keyDefinition.action == .space }

    func setDisplayTitle(_ title: String) {
        guard titleLabel.text != title else { return }
        titleLabel.text = title
        accessibilityLabel = title
        updateTypography()
    }

    func setShift(enabled: Bool, locked: Bool) {
        let value = locked ? "大文字固定" : (enabled ? "オン" : "オフ")
        guard accessibilityValue != value else { return }
        shiftSelected = enabled || locked
        symbolView.image = UIImage(systemName: locked ? "capslock.fill" : (enabled ? "shift.fill" : "shift"))
        titleLabel.isHidden = symbolView.image != nil
        titleLabel.text = locked ? "⇪" : "⇧"
        accessibilityLabel = "シフト"
        accessibilityValue = value
        accessibilityTraits = shiftSelected ? [.keyboardKey, .selected] : .keyboardKey
        updateAppearance()
    }

    func setReturn(title: String, primary: Bool) {
        primaryReturn = primary
        setDisplayTitle(title)
        updateAppearance()
    }

    /// Keep the key geometry intact while the space bar acts as a trackpad.
    func setCursorTracking(_ tracking: Bool) {
        titleLabel.alpha = tracking ? 0 : 1
        symbolView.alpha = tracking ? 0 : 1
    }

    // MARK: - 内部状態

    private var startPoint: CGPoint = .zero
    private var currentDirection: FlickDirection = .center

    /// 長押しリピート用タイマーと加速段階。
    private var repeatTimer: Timer?
    private var repeatCount = 0

    // MARK: - サブビュー

    // Only the cap is inset; its entire grid cell is the hit target.
    private let cap = UIView()
    private let titleLabel = UILabel()
    private let symbolView = UIImageView()
    // A 26-letter keyboard doesn't need 26 x 5 hidden kana labels. Allocate
    // transient feedback only for keys that are actually touched.
    private var preview: KeyPreviewView?
    private var guideView: FlickGuideView?

    private var isDirectInput: Bool {
        if case .input = keyDefinition.action { return true }
        return false
    }

    private var isCharacterKey: Bool { isDirectInput || keyDefinition.kanaKey != nil }

    private func updateTypography() {
        let size: CGFloat
        switch keyDefinition.action {
        case .kana: size = keyDefinition.label.count == 1 ? 24 : 17
        case .input:
            size = titleLabel.text?.first?.isLowercase == true ? 25 : 22
        case .toggleDakuten: size = 18
        case .space, .returnOrConfirm: size = 16
        case .nextCandidate: size = 14
        default: size = 15
        }
        let weight: UIFont.Weight = traitCollection.legibilityWeight == .bold ? .semibold : .regular
        titleLabel.font = UIFontMetrics(forTextStyle: .body).scaledFont(
            for: .systemFont(ofSize: size, weight: weight), maximumPointSize: size + 5, compatibleWith: traitCollection)
    }

    private func updateAppearance() {
        let pressed = isSlideHighlighted || (touchIsActive && (isDirectInput ? slideTarget === self : isInsideCommand))
        let mainKey = isCharacterKey || isSpaceKey || keyDefinition.action == .toggleDakuten || shiftSelected
        let normal = mainKey ? KeyboardAppearance.key : KeyboardAppearance.utilityKey
        if primaryReturn {
            cap.backgroundColor = pressed ? KeyboardAppearance.accentPressed : KeyboardAppearance.accentFill
        } else if pressed {
            cap.backgroundColor = mainKey ? KeyboardAppearance.pressed : KeyboardAppearance.key
        } else {
            cap.backgroundColor = normal
        }
        let foreground: UIColor = primaryReturn ? .white : KeyboardAppearance.ink
        titleLabel.textColor = foreground
        symbolView.tintColor = foreground
        if keyDefinition.action == .backspace {
            symbolView.image = UIImage(systemName: pressed ? "delete.left.fill" : "delete.left")
        }
        cap.layer.borderColor = KeyboardAppearance.border.resolvedColor(with: traitCollection).cgColor
        cap.layer.borderWidth = traitCollection.accessibilityContrast == .high ? 1 : 0
        cap.layer.shadowOpacity = pressed ? 0 : (traitCollection.userInterfaceStyle == .dark ? 0.6 : 0.32)
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        updateTypography()
        updateAppearance()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        var frame = KeyboardGeometry.cap(in: bounds, compact: usesCompactCaps)
        // The Shift/Delete pair has a wider visual gutter than the letters,
        // without introducing a corresponding dead zone between keys.
        if usesCompactCaps && keyDefinition.row == 2 && frame.width >= 36 {
            if keyDefinition.column == 0 { frame.size.width -= 4 }
            if keyDefinition.action == .backspace {
                frame.origin.x += 4
                frame.size.width -= 4
            }
        }
        cap.frame = frame
        cap.layer.cornerRadius = min(usesCompactCaps ? 7 : 8, cap.bounds.height / 4)
        cap.layer.shadowPath = UIBezierPath(roundedRect: cap.bounds, cornerRadius: cap.layer.cornerRadius).cgPath
        titleLabel.frame = frame.insetBy(dx: min(2, frame.width / 4), dy: 0)
        let side = max(0, min(24, frame.width - 4, frame.height - 4))
        symbolView.frame = CGRect(x: frame.midX - side / 2, y: frame.midY - side / 2, width: side, height: side)
    }

    // A mode change, rotation, or removal of the extension can preempt endTracking.
    override func willMove(toWindow newWindow: UIWindow?) {
        if newWindow == nil { dismissFeedback() }
        super.willMove(toWindow: newWindow)
    }

    func dismissFeedback() {
        guard touchIsActive || isSlideHighlighted || cursorTimer != nil || repeatTimer != nil else { return }
        touchIsActive = false
        cursorTimer?.invalidate()
        cursorTimer = nil
        stopRepeat()
        repeatCount = 0
        if cursorControlAllowed { feedbackHost?.setCursorTracking(false) }
        cursorGestureConsumed = false
        cursorControlAllowed = false
        currentDirection = .center
        if let target = slideTarget, target !== self {
            target.isSlideHighlighted = false
            target.updateAppearance()
        }
        slideTarget = nil
        isSlideHighlighted = false
        preview?.removeFromSuperview()
        guideView?.removeFromSuperview()
        updateAppearance()
    }

    // MARK: - init

    init(keyDefinition: KeyDefinition) {
        self.keyDefinition = keyDefinition
        super.init(frame: .zero)
        setup()
    }

    required init?(coder: NSCoder) {
        return nil // Storyboard 未使用
    }

    private func setup() {
        cap.isUserInteractionEnabled = false
        cap.layer.cornerCurve = .continuous
        cap.layer.shadowColor = UIColor.black.cgColor
        cap.layer.shadowOffset = CGSize(width: 0, height: 1)
        cap.layer.shadowRadius = 0
        addSubview(cap)
        titleLabel.textAlignment = .center
        titleLabel.text = keyDefinition.label
        titleLabel.adjustsFontSizeToFitWidth = true
        titleLabel.minimumScaleFactor = 0.65
        titleLabel.isUserInteractionEnabled = false
        titleLabel.isAccessibilityElement = false
        addSubview(titleLabel)
        symbolView.isUserInteractionEnabled = false
        symbolView.contentMode = .scaleAspectFit
        symbolView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 20, weight: .medium)
        addSubview(symbolView)

        switch keyDefinition.action {
        case .backspace: symbolView.image = UIImage(systemName: "delete.left")
        case .nextKeyboard: symbolView.image = UIImage(systemName: "globe")
        default: break
        }
        titleLabel.isHidden = symbolView.image != nil
        updateTypography()
        updateAppearance()

        // アクセシビリティ。
        isAccessibilityElement = true
        switch keyDefinition.action {
        case .nextKeyboard: accessibilityLabel = "次のキーボード"
        case .backspace: accessibilityLabel = "削除"
        case .toggleDakuten: accessibilityLabel = "小文字・濁点・半濁点"
        default: accessibilityLabel = keyDefinition.label
        }
        accessibilityTraits = .keyboardKey
        configureFlickActions()
    }

    private func configureFlickActions() {
        guard let key = keyDefinition.kanaKey else { return }
        let directions: [(FlickDirection, String)] = [(.left, "左"), (.up, "上"), (.right, "右"), (.down, "下")]
        accessibilityCustomActions = directions.compactMap { direction, name in
            guard let text = key.character(for: direction) else { return nil }
            let letter = displaysKatakana ? KanaTransform.toKatakana(text) : text
            return UIAccessibilityCustomAction(name: "\(letter)（\(name)）") { [weak self] _ in
                guard let self, self.isEnabled else { return false }
                self.delegate?.flickKeyButton(self, didActivate: direction)
                return true
            }
        }
    }

    override func accessibilityActivate() -> Bool {
        guard isEnabled else { return false }
        if let onAccessibilityActivate { onAccessibilityActivate() }
        else { delegate?.flickKeyButton(self, didActivate: .center) }
        return true
    }

    // MARK: - タッチ処理

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        guard isEnabled, !touchIsActive else { return false }
        touchIsActive = true
        isInsideCommand = true
        startPoint = touch.location(in: self)
        previousPoint = startPoint
        previousTimestamp = touch.timestamp
        cursorGestureConsumed = false
        cursorControlAllowed = false
        cursorDrag = CursorDragState()
        currentDirection = .center
        if isSpaceKey {
            let timer = Timer(timeInterval: 0.35, repeats: false) { [weak self] _ in
                // Both gesture timers are explicitly installed on RunLoop.main.
                // Keep event ordering synchronous with touchesEnded/cancelled.
                MainActor.assumeIsolated { self?.beginCursorControl() }
            }
            cursorTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        } else if isDirectInput {
            selectCharacter(self)
        } else if keyDefinition.kanaKey != nil {
            presentGuide()
        }
        updateAppearance()
        startRepeatIfNeeded()
        return true
    }

    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        guard touchIsActive else { return false }
        let point = touch.location(in: self)
        let translation = CGPoint(x: point.x - startPoint.x, y: point.y - startPoint.y)
        let elapsed = max(touch.timestamp - previousTimestamp, 0.001)
        let delta = CGPoint(x: point.x - previousPoint.x, y: point.y - previousPoint.y)
        previousPoint = point
        previousTimestamp = touch.timestamp
        if isSpaceKey {
            if !cursorGestureConsumed && abs(translation.x) >= 12 && abs(translation.x) > abs(translation.y) {
                beginCursorControl()
                return true // Anchor here so activation does not jump the cursor.
            }
            if cursorControlAllowed {
                let offset = cursorDrag.move(by: delta.x)
                if offset != 0 { delegate?.flickKeyButton(self, didMoveCursorBy: offset) }
            } else if !cursorGestureConsumed {
                isInsideCommand = bounds.insetBy(dx: -8, dy: -8).contains(point)
                updateAppearance()
            }
            return true
        }
        if isDirectInput {
            if bounds.insetBy(dx: -3, dy: -3).contains(point) {
                selectCharacter(self)
            } else if let host = feedbackHost {
                selectCharacter(host.characterKey(at: convert(point, to: host)))
            } else {
                selectCharacter(nil)
            }
            return true
        }
        guard keyDefinition.kanaKey != nil else {
            let inside = bounds.insetBy(dx: -8, dy: -8).contains(point)
            if inside != isInsideCommand {
                isInsideCommand = inside
                updateAppearance()
                if !inside { stopRepeat() }
                else if isRepeatable { scheduleRepeat(after: 0.4) }
            }
            return true
        }
        let velocity = CGPoint(x: delta.x / elapsed, y: delta.y / elapsed)
        let dir = FlickGesture.direction(translation: translation, velocity: velocity,
            thresholds: thresholds, previousDirection: currentDirection)
        if dir != currentDirection {
            currentDirection = dir
            guideView?.highlight(dir)
            fireHaptic(.selection)
        }
        return true
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        if let touch { _ = continueTracking(touch, with: event) }
        let target = isDirectInput ? slideTarget : self
        let direction = currentDirection
        let activate = touch != nil && touchIsActive && isInsideCommand && !cursorGestureConsumed && repeatCount == 0
        dismissFeedback()
        guard activate, let target, target.isEnabled else { return }
        fireHaptic(.impact)
        target.delegate?.flickKeyButton(target, didActivate: direction)
    }

    override func cancelTracking(with event: UIEvent?) {
        dismissFeedback()
    }

    private func beginCursorControl() {
        guard touchIsActive, isInsideCommand, isSpaceKey, !cursorGestureConsumed else { return }
        cursorTimer?.invalidate()
        cursorTimer = nil
        cursorGestureConsumed = true
        cursorControlAllowed = delegate?.flickKeyButtonWillBeginCursorControl(self) ?? false
        if cursorControlAllowed {
            feedbackHost?.setCursorTracking(true)
            fireHaptic(.selection)
        }
    }

    private var feedbackHost: KeyboardView? {
        var host = superview
        while let view = host, !(view is KeyboardView) { host = view.superview }
        return host as? KeyboardView
    }

    private func presentGuide() {
        guard let host = feedbackHost else { return }
        let guide = guideView ?? FlickGuideView()
        guideView = guide
        guide.configure(with: keyDefinition.kanaKey, katakana: displaysKatakana)
        guide.frame = KeyboardGeometry.guide(key: convert(bounds, to: host), in: host.feedbackBounds)
        guide.layer.zPosition = 100
        host.addSubview(guide)
        guide.highlight(.center)
    }

    /// A single touch owns its bubble and commits only the last letter under
    /// the finger. Dragging off the letters dismisses it, without a stray tap.
    private func selectCharacter(_ key: FlickKeyButton?) {
        guard key !== slideTarget else { return }
        if let old = slideTarget, old !== self {
            old.isSlideHighlighted = false
            old.updateAppearance()
        }
        slideTarget = key
        updateAppearance()
        guard let key, let text = key.titleLabel.text, let host = feedbackHost else {
            preview?.removeFromSuperview()
            return
        }
        if key !== self {
            key.isSlideHighlighted = true
            key.updateAppearance()
        }
        let bubble = preview ?? KeyPreviewView()
        preview = bubble
        if bubble.superview !== host { host.addSubview(bubble) }
        bubble.show(text: text, key: key.convert(key.bounds, to: host),
                    cap: key.convert(key.cap.frame, to: host), in: host.feedbackBounds)
    }

    // MARK: - 長押しリピート（段階加速）

    private func startRepeatIfNeeded() {
        guard isRepeatable else { return }
        repeatCount = 0
        // 初回は 0.4s 後、以降は加速（0.4 → 0.1s）。
        scheduleRepeat(after: 0.4)
    }

    private func scheduleRepeat(after interval: TimeInterval) {
        repeatTimer?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.touchIsActive, self.isInsideCommand else { return }
                self.repeatCount += 1
                self.delegate?.flickKeyButtonDidRepeat(self)
                // 段階加速: 押し続けるほど間隔を詰める。
                let next = max(0.1, 0.4 - Double(self.repeatCount) * 0.05)
                if self.touchIsActive && self.isInsideCommand { self.scheduleRepeat(after: next) }
            }
        }
        repeatTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopRepeat() {
        repeatTimer?.invalidate()
        repeatTimer = nil
    }

    // MARK: - 触覚フィードバック

    private enum HapticKind { case selection, impact }

    private func fireHaptic(_ kind: HapticKind) {
        guard hapticsEnabled else { return }
        switch kind {
        case .selection:
            UISelectionFeedbackGenerator().selectionChanged()
        case .impact:
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
        // 入力クリック音: Full Access 有効時のみ有効化する想定（既定は無効）。
        // if hasFullAccess { UIDevice.current.playInputClick() } // self を UIInputViewControllerInputClientProtocol 準拠にする必要あり
    }
}

/// A magnified character and the key cap form a single connected silhouette.
/// Position the bubble independently of the cap at the screen edges.
private final class KeyPreviewView: UIView {
    private let label = UILabel()
    private let silhouette = CAShapeLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        layer.zPosition = 101
        silhouette.shadowColor = UIColor.black.cgColor
        silhouette.shadowOpacity = 0.24
        silhouette.shadowRadius = 3
        silhouette.shadowOffset = CGSize(width: 0, height: 1)
        layer.addSublayer(silhouette)
        label.font = .systemFont(ofSize: 34)
        label.textAlignment = .center
        label.textColor = KeyboardAppearance.ink
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.5
        addSubview(label)
    }

    required init?(coder: NSCoder) { return nil }

    func show(text: String, key: CGRect, cap: CGRect, in host: CGRect) {
        let head = KeyboardGeometry.preview(key: key, in: host)
        frame = head.union(cap)
        let top = head.offsetBy(dx: -frame.minX, dy: -frame.minY)
        let base = cap.offsetBy(dx: -frame.minX, dy: -frame.minY)
        let path = UIBezierPath(roundedRect: top, cornerRadius: 12)
        path.move(to: CGPoint(x: top.minX + 1, y: top.maxY - 9))
        path.addLine(to: CGPoint(x: top.maxX - 1, y: top.maxY - 9))
        path.addCurve(to: CGPoint(x: base.maxX, y: base.minY + 9),
                      controlPoint1: CGPoint(x: top.maxX - 1, y: top.maxY),
                      controlPoint2: CGPoint(x: base.maxX, y: base.minY))
        path.addLine(to: CGPoint(x: base.minX, y: base.minY + 9))
        path.addCurve(to: CGPoint(x: top.minX + 1, y: top.maxY - 9),
                      controlPoint1: CGPoint(x: base.minX, y: base.minY),
                      controlPoint2: CGPoint(x: top.minX + 1, y: top.maxY))
        path.close()
        path.append(UIBezierPath(roundedRect: base, cornerRadius: 7))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        silhouette.frame = bounds
        silhouette.fillColor = KeyboardAppearance.key.resolvedColor(with: traitCollection).cgColor
        silhouette.path = path.cgPath
        silhouette.shadowPath = path.cgPath
        CATransaction.commit()
        label.frame = top
        label.text = text
    }
}

/// Floating directional hints fit inside the extension, above the touched key.
final class FlickGuideView: UIView {
    private let directions: [FlickDirection] = [.left, .up, .center, .down, .right]
    private var labels: [FlickDirection: UILabel] = [:]

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        accessibilityElementsHidden = true
        layer.cornerRadius = 9
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.15
        layer.shadowRadius = 3
        layer.shadowOffset = CGSize(width: 0, height: 1)
        for direction in directions {
            let label = UILabel()
            label.textAlignment = .center
            label.numberOfLines = 1
            label.isAccessibilityElement = false
            label.layer.cornerRadius = 8
            label.layer.cornerCurve = .continuous
            label.clipsToBounds = true
            addSubview(label)
            labels[direction] = label
        }
    }
    required init?(coder: NSCoder) { return nil }
    override func layoutSubviews() {
        super.layoutSubviews()
        let cell = bounds.width / 3
        let positions: [FlickDirection: CGPoint] = [.left: CGPoint(x: 0, y: 1), .up: CGPoint(x: 1, y: 0),
            .center: CGPoint(x: 1, y: 1), .down: CGPoint(x: 1, y: 2), .right: CGPoint(x: 2, y: 1)]
        for (direction, position) in positions {
            labels[direction]?.frame = CGRect(x: position.x * cell, y: position.y * cell, width: cell, height: cell)
        }
    }
    func configure(with key: KanaKey?, katakana: Bool = false) {
        for direction in directions {
            let character = key?.character(for: direction) ?? ""
            labels[direction]?.isHidden = character.isEmpty
            labels[direction]?.text = katakana ? KanaTransform.toKatakana(character) : character
            labels[direction]?.font = .systemFont(ofSize: 22)
            labels[direction]?.adjustsFontSizeToFitWidth = true
        }
    }
    func highlight(_ direction: FlickDirection) {
        for (key, label) in labels {
            label.backgroundColor = key == direction ? KeyboardAppearance.accentFill : KeyboardAppearance.key
            label.textColor = key == direction ? .white : KeyboardAppearance.ink
        }
    }
}
