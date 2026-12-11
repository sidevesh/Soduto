//
//  MirrorInputView.swift
//  Soduto
//
//  Copyright © 2026 Soduto. All rights reserved.
//

import AppKit
import SwiftUI

// MARK: - Video and input

struct MirrorVideoView: NSViewRepresentable {

    let session: MirrorSession

    func makeNSView(context: Context) -> MirrorVideoNSView {
        let view = MirrorVideoNSView(session: session)
        session.inputView = view
        return view
    }

    func updateNSView(_ nsView: MirrorVideoNSView, context: Context) {}
}

/// Draws the phone's picture and turns the mouse, trackpad and keyboard into touches, scrolling and key presses
/// on the phone. The pointer is a finger; right-click is Back, middle-click is Home.
final class MirrorVideoNSView: NSView, NSTextInputClient {

    private weak var session: MirrorSession?
    private let videoLayer: CALayer
    private var touching = false
    private var lastTouch: (x: Int, y: Int) = (0, 0)
    private var pinchBase: Double = 0
    private var pinching = false
    private var lastMoveSent: TimeInterval = 0
    /// What an input method is composing (a dead key's accent, a Pinyin syllable...), not yet typed on the phone
    private var markedString = ""
    /// Keys whose press went to an input method, so their release isn't sent to the phone alone
    private var swallowedKeyCodes = Set<UInt16>()
    private var pinchCenter: (x: Int, y: Int) = (0, 0)

    init(session: MirrorSession) {
        self.session = session
        videoLayer = session.renderer.layer
        super.init(frame: .zero)
        wantsLayer = true
        layer?.addSublayer(videoLayer)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.frame = bounds
        CATransaction.commit()
    }

    // MARK: Positions

    /// Where an event is on the phone's picture, in the picture's own pixels, clamped to the picture
    private func phonePoint(_ event: NSEvent) -> (x: Int, y: Int)? {
        guard let video = session?.videoSize, video.width > 0, video.height > 0, bounds.width > 0, bounds.height > 0 else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        let scale = min(bounds.width / video.width, bounds.height / video.height)
        let originX = (bounds.width - video.width * scale) / 2
        let originY = (bounds.height - video.height * scale) / 2
        let x = Int(((point.x - originX) / scale).rounded())
        let y = Int(((point.y - originY) / scale).rounded())
        return (min(max(x, 0), Int(video.width) - 1), min(max(y, 0), Int(video.height) - 1))
    }

    private var videoSize: (width: Int, height: Int) {
        let size = session?.videoSize ?? .zero
        return (Int(size.width), Int(size.height))
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let point = phonePoint(event) else { return }
        touching = true
        lastTouch = point
        sendTouch(ScrcpyControl.actionDown, point, pressure: 1, button: ScrcpyControl.buttonPrimary, buttons: ScrcpyControl.buttonPrimary)
    }

    override func mouseDragged(with event: NSEvent) {
        guard touching, let point = phonePoint(event) else { return }
        // A mouse reports far more often than the phone's screen redraws: send a move every 8 ms at most (the
        // release always carries the final position)
        lastTouch = point
        let now = event.timestamp
        guard now - lastMoveSent >= 0.008 else { return }
        lastMoveSent = now
        sendTouch(ScrcpyControl.actionMove, point, pressure: 1, button: 0, buttons: ScrcpyControl.buttonPrimary)
    }

    override func mouseUp(with event: NSEvent) {
        guard touching else { return }
        touching = false
        let point = phonePoint(event) ?? lastTouch
        sendTouch(ScrcpyControl.actionUp, point, pressure: 0, button: ScrcpyControl.buttonPrimary, buttons: 0)
    }

    override func rightMouseDown(with event: NSEvent) {
        session?.goBack()
    }

    override func otherMouseDown(with event: NSEvent) {
        session?.showLauncher()
    }

    private func sendTouch(_ action: UInt8, _ point: (x: Int, y: Int), pressure: Float, button: Int32, buttons: Int32,
                           pointer: UInt64 = ScrcpyControl.pointerMouse) {
        let size = videoSize
        session?.send(ScrcpyControl.touch(action: action, pointer: pointer, x: point.x, y: point.y,
                                          videoWidth: size.width, videoHeight: size.height,
                                          pressure: pressure, actionButton: button, buttons: buttons))
    }

    // MARK: Scrolling and pinching

    override func scrollWheel(with event: NSEvent) {
        guard let point = phonePoint(event) else { return }
        // One unit of scroll is about 64 points on the phone: a trackpad moves the content as far as the fingers
        let divisor: CGFloat = event.hasPreciseScrollingDeltas ? 64 : 1
        let vertical = Float(event.scrollingDeltaY / divisor)
        let horizontal = Float(-event.scrollingDeltaX / divisor)
        guard vertical != 0 || horizontal != 0 else { return }
        let size = videoSize
        session?.send(ScrcpyControl.scroll(x: point.x, y: point.y, videoWidth: size.width, videoHeight: size.height,
                                           horizontal: horizontal, vertical: vertical))
    }

    /// A pinch on the trackpad is two fingers moving apart or together around the pointer
    override func magnify(with event: NSEvent) {
        let size = videoSize
        guard size.width > 0 else { return }
        let spread = 120.0 // pixels between the fingers at rest
        switch event.phase {
        case .began:
            guard let point = phonePoint(event) else { return }
            pinching = true
            pinchBase = 0
            pinchCenter = point
            sendFingers(down: true, spread: spread)
        case .changed:
            guard pinching else { return }
            pinchBase += Double(event.magnification)
            sendFingers(move: true, spread: max(20, spread * (1 + pinchBase)))
        case .ended, .cancelled:
            guard pinching else { return }
            pinching = false
            sendFingers(down: false, spread: max(20, spread * (1 + pinchBase)))
        default:
            break
        }
    }

    private func sendFingers(down: Bool? = nil, move: Bool = false, spread: Double) {
        let size = videoSize
        let half = Int(spread / 2)
        let left = (x: min(max(pinchCenter.x - half, 0), size.width - 1), y: pinchCenter.y)
        let right = (x: min(max(pinchCenter.x + half, 0), size.width - 1), y: pinchCenter.y)
        if move {
            sendTouch(ScrcpyControl.actionMove, left, pressure: 1, button: 0, buttons: 0, pointer: ScrcpyControl.pointerFinger)
            sendTouch(ScrcpyControl.actionMove, right, pressure: 1, button: 0, buttons: 0, pointer: ScrcpyControl.pointerVirtualFinger)
        } else if down == true {
            sendTouch(ScrcpyControl.actionDown, left, pressure: 1, button: 0, buttons: 0, pointer: ScrcpyControl.pointerFinger)
            sendTouch(ScrcpyControl.actionDown, right, pressure: 1, button: 0, buttons: 0, pointer: ScrcpyControl.pointerVirtualFinger)
        } else {
            sendTouch(ScrcpyControl.actionUp, right, pressure: 0, button: 0, buttons: 0, pointer: ScrcpyControl.pointerVirtualFinger)
            sendTouch(ScrcpyControl.actionUp, left, pressure: 0, button: 0, buttons: 0, pointer: ScrcpyControl.pointerFinger)
        }
    }

    // MARK: Keyboard

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, event.type == .keyDown, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
              let key = event.charactersIgnoringModifiers?.lowercased() else { return false }
        switch key {
        case "v": session?.pasteFromMac()
        case "c": session?.copyOnPhone(cut: false)
        case "x": session?.copyOnPhone(cut: true)
        case "[": session?.goBack()
        case "1": session?.showLauncher()
        case "n": session?.onNewWindow?()
        case "r": session?.onRotate?()
        case "=", "+": session?.zoomIn()
        case "-": session?.zoomOut()
        case "0": session?.resetZoom()
        default: return false
        }
        return true
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let shortcut = flags.contains(.command) || flags.contains(.control)
        // While an input method is composing, every key is its; otherwise typed characters go through it too, so
        // dead keys (Option-E, then E) and input methods (Pinyin, Kana, Hangul...) work. Return, Delete, the arrows
        // and shortcuts go straight to the phone as keys.
        if hasMarkedText() || (!shortcut && AndroidKey.byMacKeyCode[event.keyCode] == nil) {
            swallowedKeyCodes.insert(event.keyCode)
            interpretKeyEvents([event])
            return
        }
        sendKey(event, down: true)
    }

    override func keyUp(with event: NSEvent) {
        if swallowedKeyCodes.remove(event.keyCode) != nil { return }
        sendKey(event, down: false)
    }

    override func resignFirstResponder() -> Bool {
        inputContext?.discardMarkedText()
        markedString = ""
        return super.resignFirstResponder()
    }

    // MARK: NSTextInputClient

    func insertText(_ string: Any, replacementRange: NSRange) {
        markedString = ""
        let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        let printable = text.filter { character in
            guard let scalar = character.unicodeScalars.first else { return false }
            // Control characters, and the arrow and function keys' private-use characters, aren't typing
            return !(0xF700...0xF8FF).contains(scalar.value) && scalar.value >= 0x20 && scalar.value != 0x7F
        }
        if !printable.isEmpty { session?.send(ScrcpyControl.text(String(printable))) }
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        markedString = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
    }

    func unmarkText() {
        markedString = ""
    }

    func hasMarkedText() -> Bool { !markedString.isEmpty }

    func markedRange() -> NSRange {
        markedString.isEmpty ? NSRange(location: NSNotFound, length: 0) : NSRange(location: 0, length: markedString.utf16.count)
    }

    func selectedRange() -> NSRange { NSRange(location: markedString.utf16.count, length: 0) }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

    /// Where an input method's candidate window goes: low in the window, where the phone's keyboard would be
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        let local = NSRect(x: bounds.midX, y: max(0, bounds.height - 80), width: 1, height: 20)
        guard let window else { return .zero }
        return window.convertToScreen(convert(local, to: nil))
    }

    func characterIndex(for point: NSPoint) -> Int { NSNotFound }

    override func doCommand(by selector: Selector) {
        // Commands such as moving the cursor aren't typing; the keys that matter were sent as keys already
    }

    private func sendKey(_ event: NSEvent, down: Bool) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var meta: Int32 = 0
        if flags.contains(.shift) { meta |= AndroidKey.metaShift }
        if flags.contains(.option) { meta |= AndroidKey.metaAlt }
        if flags.contains(.control) || flags.contains(.command) { meta |= AndroidKey.metaCtrl }

        let action = down ? ScrcpyControl.actionDown : ScrcpyControl.actionUp
        // Keys that aren't characters: Return, Delete, the arrows, Esc (Back)...
        if let code = AndroidKey.byMacKeyCode[event.keyCode] {
            session?.send(ScrcpyControl.key(action: action, keycode: code, repeatCount: event.isARepeat ? 1 : 0, meta: meta))
            return
        }
        // Shortcuts: Command and Control act as Control on the phone
        if flags.contains(.command) || flags.contains(.control) {
            if let character = event.charactersIgnoringModifiers?.first, let code = AndroidKey.letter(character) {
                session?.send(ScrcpyControl.key(action: action, keycode: code, repeatCount: 0, meta: meta))
            }
            return
        }
    }
}
