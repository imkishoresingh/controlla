import AVFoundation
import GameController
import ControllaKit
import UIKit

enum InputMode: String, CaseIterable, Identifiable {
    case direct = "Direct Touch"
    case trackpad = "Trackpad"
    /// Touches stay on the phone (view only); pinch-zoom still works. Offered in Extend only.
    case off = "Off"
    var id: String { rawValue }
}

/// Shows the Mac's screen and turns touches / keys into input messages.
final class RemoteDisplayView: UIView, UIGestureRecognizerDelegate, UIKeyInput {
    var send: ((Message) -> Void)?
    /// Called (debounced) with the view's size in points whenever it changes.
    var onSizeChange: ((CGSize) -> Void)?

    var mode: InputMode = .direct { didSet { updateCursorView() } }
    var videoSize: CGSize = .zero { didSet { if videoSize != oldValue { updateCursorView() } } }
    /// The Mac's pointer, drawn here while it isn't in the picture.
    var remotePointer: RemotePointer? {
        didSet {
            remotePointer?.onChange = { [weak self] in self?.updateCursorView() }
            remotePointer?.onMove = { [weak self] place in self?.placeCursor(at: place) }
            updateCursorView()
        }
    }

    private let contentView = UIView()
    private let videoLayer: CALayer
    /// Marks the trackpad's cursor when the Mac's pointer is in the picture and trails behind it.
    private let cursorView = UIView()
    private let pointerView = UIImageView()

    private var lastReportedSize: CGSize = .zero
    private var sizeDebounce: DispatchWorkItem?

    // Where the pointer is, normalized 0…1. Until something has put it somewhere, only the trackpad
    // has a use for it.
    private var cursor = CGPoint(x: 0.5, y: 0.5)
    private var cursorPlaced = false

    private lazy var tap1 = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
    private lazy var tap2 = UITapGestureRecognizer(target: self, action: #selector(handleTwoFingerTap(_:)))
    private lazy var longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
    private lazy var pan1 = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
    private lazy var pan2 = UIPanGestureRecognizer(target: self, action: #selector(handleScroll(_:)))
    private lazy var pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))

    private var lastPanTranslation = CGPoint.zero
    private var lastScrollTranslation = CGPoint.zero
    private var lastLongPressPoint = CGPoint.zero
    private var lastPinchCentroid = CGPoint.zero

    /// What the current two-finger gesture is: decided once per gesture, so a scroll never turns
    /// into a zoom halfway (or the reverse) because the fingers drifted apart a little.
    private enum TwoFinger { case undecided, scroll, zoom }
    private var twoFinger = TwoFinger.undecided
    /// A one-finger drag waits a moment before pressing the mouse, in case a second finger is
    /// about to land and make it a scroll.
    private var pendingDrag: DispatchWorkItem?
    private var dragActive = false
    private var oneFingerSuppressed = false

    // Sticky modifiers from the on-screen key bar (HID usages).
    private(set) var stickyModifiers = Set<UInt16>() { didSet { accessory.update(sticky: stickyModifiers) } }
    private lazy var accessory = KeyAccessoryView(owner: self)

    init(layer videoLayer: CALayer) {
        self.videoLayer = videoLayer
        super.init(frame: .zero)
        backgroundColor = .black
        isMultipleTouchEnabled = true

        contentView.frame = bounds
        contentView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(contentView)
        contentView.layer.addSublayer(videoLayer)

        cursorView.bounds = CGRect(x: 0, y: 0, width: 14, height: 14)
        cursorView.layer.cornerRadius = 7
        cursorView.layer.borderWidth = 2
        cursorView.layer.borderColor = UIColor.white.cgColor
        cursorView.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.6)
        cursorView.isUserInteractionEnabled = false
        contentView.addSubview(cursorView)
        contentView.addSubview(pointerView)

        tap2.numberOfTouchesRequired = 2
        pan1.maximumNumberOfTouches = 1
        pan2.minimumNumberOfTouches = 2
        pan2.maximumNumberOfTouches = 2
        longPress.minimumPressDuration = 0.45
        for g in [tap1, tap2, longPress, pan1, pan2, pinch] as [UIGestureRecognizer] {
            g.delegate = self
            addGestureRecognizer(g)
        }
        updateCursorView()

        NotificationCenter.default.addObserver(self, selector: #selector(keyboardConnected), name: .GCKeyboardDidConnect, object: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, GCKeyboard.coalesced != nil { _ = becomeFirstResponder() }
    }

    @objc private func keyboardConnected() { _ = becomeFirstResponder() }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.frame = contentView.bounds
        CATransaction.commit()
        updateCursorView()

        let size = bounds.size
        guard size.width > 0, size.height > 0, size != lastReportedSize else { return }
        lastReportedSize = size
        sizeDebounce?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.resetZoom()
            self.onSizeChange?(size)
        }
        sizeDebounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    // MARK: Geometry

    /// Where the video is drawn inside `contentView` (aspect fit).
    private var videoRect: CGRect {
        guard videoSize.width > 0, videoSize.height > 0 else { return contentView.bounds }
        return AVMakeRect(aspectRatio: videoSize, insideRect: contentView.bounds)
    }

    private func normalized(_ g: UIGestureRecognizer) -> CGPoint {
        normalized(g.location(in: contentView))
    }

    private func normalized(_ p: CGPoint) -> CGPoint {
        let r = videoRect
        return CGPoint(x: min(max((p.x - r.minX) / r.width, 0), 1),
                       y: min(max((p.y - r.minY) / r.height, 0), 1))
    }

    private func pointer(_ kind: PointerKind, _ p: CGPoint, _ button: PointerButton = .left) {
        guard mode != .off else { return }
        placeCursor(at: p)
        send?(.pointer(kind: kind, x: Float(p.x), y: Float(p.y), button: button))
    }

    private func click(at p: CGPoint, button: PointerButton = .left) {
        pointer(.move, p)
        pointer(.down, p, button)
        pointer(.up, p, button)
    }

    // MARK: Pointer

    private func placeCursor(at p: CGPoint) {
        cursor = p
        cursorPlaced = true
        updateCursorView()
    }

    /// Shows whichever marks the pointer: its own shape in Mirror, a dot for the trackpad in Extend.
    private func updateCursorView() {
        let r = videoRect
        let zoom = max(contentView.transform.a, 1)
        let place = CGPoint(x: r.minX + cursor.x * r.width, y: r.minY + cursor.y * r.height)
        let pointer = remotePointer.flatMap { $0.isDrawnHere ? $0 : nil }

        cursorView.isHidden = mode != .trackpad || pointer != nil
        cursorView.center = place
        cursorView.transform = CGAffineTransform(scaleX: 1 / zoom, y: 1 / zoom)

        guard let pointer, !pointer.isHidden, mode == .trackpad || (mode == .direct && cursorPlaced) else {
            pointerView.isHidden = true
            return
        }
        pointerView.isHidden = false
        pointerView.image = pointer.image
        // As large as the Mac shows it in the picture, but on the phone never smaller than on a Mac.
        let size = pointer.image.size
        let scale = max(r.width / max(videoSize.width, 1) * zoom, 1) / zoom
        pointerView.layer.anchorPoint = CGPoint(x: pointer.hotspot.x / size.width, y: pointer.hotspot.y / size.height)
        pointerView.bounds.size = CGSize(width: size.width * scale, height: size.height * scale)
        pointerView.center = place
    }

    private func moveCursor(by delta: CGPoint, velocity: CGPoint) {
        let r = videoRect
        guard r.width > 0 else { return }
        let speed = hypot(velocity.x, velocity.y)
        let accel = 1.0 + min(speed / 800.0, 2.5)
        let zoom = max(contentView.transform.a, 1)
        pointer(.move, CGPoint(x: min(max(cursor.x + delta.x * accel / zoom / r.width, 0), 1),
                               y: min(max(cursor.y + delta.y * accel / zoom / r.height, 0), 1)))
    }

    // MARK: Gestures

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        let pair: Set<UIGestureRecognizer> = [g, other]
        return pair == [pan2, pinch] || pair == [pan1, pan2] || pair == [pan1, pinch]
    }

    /// A second finger landed: whatever the first finger started becomes part of the two-finger
    /// gesture instead.
    private func secondFingerArrived() {
        pendingDrag?.cancel()
        pendingDrag = nil
        if pan1.state == .began || pan1.state == .changed { oneFingerSuppressed = true }
    }

    @objc private func handleTap(_ g: UITapGestureRecognizer) {
        switch mode {
        case .direct:
            click(at: normalized(g))
        case .trackpad:
            click(at: cursor)
        case .off:
            break
        }
    }

    @objc private func handleTwoFingerTap(_ g: UITapGestureRecognizer) {
        guard mode != .off else { return }
        click(at: mode == .direct ? normalized(g) : cursor, button: .right)
    }

    @objc private func handleLongPress(_ g: UILongPressGestureRecognizer) {
        switch mode {
        case .off:
            break
        case .direct:
            // Long press = right click.
            if g.state == .began {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                click(at: normalized(g), button: .right)
            }
        case .trackpad:
            // Long press then move = drag from the cursor.
            let loc = g.location(in: self)
            switch g.state {
            case .began:
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                lastLongPressPoint = loc
                pointer(.move, cursor)
                pointer(.down, cursor)
            case .changed:
                let d = CGPoint(x: loc.x - lastLongPressPoint.x, y: loc.y - lastLongPressPoint.y)
                lastLongPressPoint = loc
                moveCursor(by: d, velocity: .zero)
            default:
                pointer(.up, cursor)
            }
        }
    }

    @objc private func handlePan(_ g: UIPanGestureRecognizer) {
        switch mode {
        case .off:
            break
        case .direct:
            // One-finger drag = mouse drag.
            switch g.state {
            case .began:
                oneFingerSuppressed = false
                dragActive = false
                let t = g.translation(in: contentView)
                let now = g.location(in: contentView)
                let start = normalized(CGPoint(x: now.x - t.x, y: now.y - t.y))
                let work = DispatchWorkItem { [weak self] in
                    guard let self, !self.oneFingerSuppressed else { return }
                    self.pendingDrag = nil
                    self.dragActive = true
                    self.pointer(.move, start)
                    self.pointer(.down, start)
                    self.pointer(.move, self.normalized(self.pan1))
                }
                pendingDrag = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
            case .changed:
                if dragActive { pointer(.move, normalized(g)) }
            default:
                if let work = pendingDrag, !oneFingerSuppressed {
                    // A quick flick that ended before the wait: still a drag.
                    work.perform()
                    work.cancel()
                }
                pendingDrag = nil
                if dragActive { pointer(.up, normalized(g)) }
                dragActive = false
                oneFingerSuppressed = false
            }
        case .trackpad:
            if g.state == .began { oneFingerSuppressed = false }
            if oneFingerSuppressed { return }
            let t = g.translation(in: self)
            if g.state == .began { lastPanTranslation = .zero }
            let d = CGPoint(x: t.x - lastPanTranslation.x, y: t.y - lastPanTranslation.y)
            lastPanTranslation = t
            if g.state == .began || g.state == .changed {
                moveCursor(by: d, velocity: g.velocity(in: self))
            }
        }
    }

    @objc private func handleScroll(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: self)
        if g.state == .began {
            lastScrollTranslation = .zero
            secondFingerArrived()
            if pinch.state != .began, pinch.state != .changed { twoFinger = .undecided }
        }
        if g.state == .ended || g.state == .cancelled || g.state == .failed {
            if pinch.state != .began, pinch.state != .changed { twoFinger = .undecided }
            return
        }
        // Fingers moving together past a small distance make this a scroll.
        if twoFinger == .undecided, hypot(t.x, t.y) > 10 {
            twoFinger = .scroll
            if dragActive {
                pointer(.up, normalized(pan1))
                dragActive = false
            }
            if mode == .direct {
                // The Mac scrolls whatever is under its pointer: put it under the fingers.
                pointer(.move, normalized(g))
            }
        }
        // Until then, and during a zoom (which pans the view itself), nothing goes to the Mac.
        guard twoFinger == .scroll else { lastScrollTranslation = t; return }
        let d = CGPoint(x: t.x - lastScrollTranslation.x, y: t.y - lastScrollTranslation.y)
        lastScrollTranslation = t
        let r = videoRect
        // Phone points → Mac points, so content follows the finger.
        let k = r.width > 0 && videoSize.width > 0 ? videoSize.width / r.width / max(contentView.transform.a, 1) : 1
        if mode != .off { send?(.scroll(dx: Float(d.x * k), dy: Float(d.y * k))) }
    }

    @objc private func handlePinch(_ g: UIPinchGestureRecognizer) {
        let loc = g.location(in: self)
        switch g.state {
        case .began:
            lastPinchCentroid = loc
            secondFingerArrived()
        case .changed:
            // A pinch only zooms once the fingers have clearly spread or closed, and never in
            // the middle of a scroll.
            if twoFinger == .undecided, abs(log(g.scale)) > 0.12 { twoFinger = .zoom }
            guard twoFinger == .zoom else {
                if twoFinger == .scroll { g.scale = 1 }
                lastPinchCentroid = loc
                return
            }
            var t = contentView.transform
            // Zoom around the fingers' centroid and follow it as it moves.
            let s = g.scale
            g.scale = 1
            let center = CGPoint(x: bounds.midX, y: bounds.midY)
            let anchor = CGPoint(x: loc.x - center.x, y: loc.y - center.y)
            t = t.concatenating(CGAffineTransform(translationX: -anchor.x, y: -anchor.y))
                .concatenating(CGAffineTransform(scaleX: s, y: s))
                .concatenating(CGAffineTransform(translationX: anchor.x, y: anchor.y))
                .concatenating(CGAffineTransform(translationX: loc.x - lastPinchCentroid.x, y: loc.y - lastPinchCentroid.y))
            lastPinchCentroid = loc
            contentView.transform = clamp(t)
            updateCursorView()
        default:
            if contentView.transform.a < 1.05 { resetZoom() }
            if pan2.state != .began, pan2.state != .changed { twoFinger = .undecided }
        }
    }

    private func clamp(_ t: CGAffineTransform) -> CGAffineTransform {
        var t = t
        let s = min(max(t.a, 1), 5)
        t.a = s; t.d = s
        let maxX = bounds.width * (s - 1) / 2, maxY = bounds.height * (s - 1) / 2
        t.tx = min(max(t.tx, -maxX), maxX)
        t.ty = min(max(t.ty, -maxY), maxY)
        return t
    }

    func resetZoom() {
        UIView.animate(withDuration: 0.2) {
            self.contentView.transform = .identity
            self.updateCursorView()
        }
    }

    // MARK: Keyboard (UIKeyInput + hardware keys)

    override var canBecomeFirstResponder: Bool { true }
    override var inputAccessoryView: UIView? { accessory }

    var hasText: Bool { true }
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var keyboardType: UIKeyboardType = .asciiCapable

    func toggleKeyboard() {
        if isFirstResponder { _ = resignFirstResponder() } else { _ = becomeFirstResponder() }
    }

    func insertText(_ text: String) {
        if text == "\n" { tapKey(HID.enter); return }
        if !stickyModifiers.isEmpty, text.count == 1, let (usage, shift) = HID.usage(for: text.first!) {
            tapKey(usage, extraShift: shift)
            return
        }
        send?(.text(text))
    }

    func deleteBackward() { tapKey(HID.backspace) }

    /// Presses a key, wrapped in any sticky modifiers, then clears them.
    func tapKey(_ usage: UInt16, extraShift: Bool = false) {
        var mods = Array(stickyModifiers)
        if extraShift && !stickyModifiers.contains(HID.leftShift) { mods.append(HID.leftShift) }
        for m in mods { send?(.key(hidUsage: m, down: true)) }
        send?(.key(hidUsage: usage, down: true))
        send?(.key(hidUsage: usage, down: false))
        for m in mods.reversed() { send?(.key(hidUsage: m, down: false)) }
        if !stickyModifiers.isEmpty { stickyModifiers.removeAll() }
    }

    func toggleSticky(_ usage: UInt16) {
        if stickyModifiers.contains(usage) { stickyModifiers.remove(usage) } else { stickyModifiers.insert(usage) }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var unhandled = Set<UIPress>()
        for p in presses {
            if let key = p.key { send?(.key(hidUsage: UInt16(key.keyCode.rawValue), down: true)) } else { unhandled.insert(p) }
        }
        if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var unhandled = Set<UIPress>()
        for p in presses {
            if let key = p.key { send?(.key(hidUsage: UInt16(key.keyCode.rawValue), down: false)) } else { unhandled.insert(p) }
        }
        if !unhandled.isEmpty { super.pressesEnded(unhandled, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        pressesEnded(presses, with: event)
    }
}

/// The row of special keys above the software keyboard.
final class KeyAccessoryView: UIInputView {
    private weak var owner: RemoteDisplayView?
    private var modifierButtons: [UInt16: UIButton] = [:]

    init(owner: RemoteDisplayView) {
        self.owner = owner
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: 48), inputViewStyle: .keyboard)
        autoresizingMask = .flexibleWidth

        let scroll = UIScrollView()
        scroll.showsHorizontalScrollIndicator = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)

        let stack = UIStackView()
        stack.axis = .horizontal
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)

        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -8),
            stack.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            stack.heightAnchor.constraint(equalToConstant: 36),
        ])

        let keys: [(String, UInt16, Bool)] = [
            ("esc", HID.escape, false), ("tab", HID.tab, false),
            ("⌃", HID.leftControl, true), ("⌥", HID.leftAlt, true), ("⌘", HID.leftGUI, true), ("⇧", HID.leftShift, true),
            ("←", HID.left, false), ("↑", HID.up, false), ("↓", HID.down, false), ("→", HID.right, false),
            ("⌦", HID.deleteForward, false), ("home", HID.home, false), ("end", HID.end, false),
            ("pgup", HID.pageUp, false), ("pgdn", HID.pageDown, false),
        ]
        for (title, usage, sticky) in keys {
            let b = makeButton(title) { [weak self] in
                guard let owner = self?.owner else { return }
                if sticky { owner.toggleSticky(usage) } else { owner.tapKey(usage) }
            }
            if sticky { modifierButtons[usage] = b }
            stack.addArrangedSubview(b)
        }
        stack.addArrangedSubview(makeButton("⌨︎↓") { [weak self] in _ = self?.owner?.resignFirstResponder() })
    }

    required init?(coder: NSCoder) { fatalError() }

    func update(sticky: Set<UInt16>) {
        for (usage, b) in modifierButtons {
            b.configuration?.baseBackgroundColor = sticky.contains(usage) ? .systemBlue : .secondarySystemBackground
            b.configuration?.baseForegroundColor = sticky.contains(usage) ? .white : .label
        }
    }

    private func makeButton(_ title: String, action: @escaping () -> Void) -> UIButton {
        var config = UIButton.Configuration.filled()
        config.title = title
        config.baseBackgroundColor = .secondarySystemBackground
        config.baseForegroundColor = .label
        config.cornerStyle = .medium
        config.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 10, bottom: 4, trailing: 10)
        let b = UIButton(configuration: config, primaryAction: UIAction { _ in action() })
        b.widthAnchor.constraint(greaterThanOrEqualToConstant: 40).isActive = true
        return b
    }
}

/// USB HID keyboard usages (page 0x07).
enum HID {
    static let enter: UInt16 = 0x28, escape: UInt16 = 0x29, backspace: UInt16 = 0x2A, tab: UInt16 = 0x2B
    static let right: UInt16 = 0x4F, left: UInt16 = 0x50, down: UInt16 = 0x51, up: UInt16 = 0x52
    static let home: UInt16 = 0x4A, pageUp: UInt16 = 0x4B, deleteForward: UInt16 = 0x4C, end: UInt16 = 0x4D, pageDown: UInt16 = 0x4E
    static let leftControl: UInt16 = 0xE0, leftShift: UInt16 = 0xE1, leftAlt: UInt16 = 0xE2, leftGUI: UInt16 = 0xE3

    private static let symbols: [Character: (UInt16, Bool)] = [
        " ": (0x2C, false), "-": (0x2D, false), "_": (0x2D, true), "=": (0x2E, false), "+": (0x2E, true),
        "[": (0x2F, false), "{": (0x2F, true), "]": (0x30, false), "}": (0x30, true), "\\": (0x31, false), "|": (0x31, true),
        ";": (0x33, false), ":": (0x33, true), "'": (0x34, false), "\"": (0x34, true), "`": (0x35, false), "~": (0x35, true),
        ",": (0x36, false), "<": (0x36, true), ".": (0x37, false), ">": (0x37, true), "/": (0x38, false), "?": (0x38, true),
        "!": (0x1E, true), "@": (0x1F, true), "#": (0x20, true), "$": (0x21, true), "%": (0x22, true),
        "^": (0x23, true), "&": (0x24, true), "*": (0x25, true), "(": (0x26, true), ")": (0x27, true),
    ]

    /// HID usage for a typed character (US layout) and whether Shift is needed.
    static func usage(for c: Character) -> (UInt16, Bool)? {
        if let ascii = c.asciiValue {
            switch ascii {
            case 97 ... 122: return (UInt16(0x04 + ascii - 97), false)  // a-z
            case 65 ... 90: return (UInt16(0x04 + ascii - 65), true)    // A-Z
            case 49 ... 57: return (UInt16(0x1E + ascii - 49), false)   // 1-9
            case 48: return (0x27, false)                                // 0
            default: break
            }
        }
        return symbols[c]
    }
}
