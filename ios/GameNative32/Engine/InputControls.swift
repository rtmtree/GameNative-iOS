import GameController
import UIKit

// GameNative's on-screen controller, as Android GameNative shows it: Winlator's input
// controls (com.winlator.inputcontrols / widget.InputControlsView), drawn and handled the same
// way from the same profiles (InputControls/controls-*.icp, copied from GameNative's assets).
// Android shows profile 0, "Physical Controller Default", when nothing else is attached.

/// One profile: `controls-<id>.icp`.
struct ControlsProfile: Decodable {
    struct Element: Decodable {
        let type: String
        let shape: String?
        let bindings: [String]
        let scale: Double?
        let x: Double
        let y: Double
        let text: String?
        let iconId: Int?
    }
    let id: Int
    let name: String
    let elements: [Element]

    static func load(_ id: Int) -> ControlsProfile? {
        guard let url = Bundle.main.url(forResource: "controls-\(id)", withExtension: "icp", subdirectory: "InputControls"),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(ControlsProfile.self, from: data)
    }
}

/// Where gamepad input goes: XInput user 0 of the engine (`EngineInput.pad`), and, for a game
/// that never asks XInput for a pad -- most visual novels read only the keyboard -- the keys a
/// keyboard player would press. The on-screen controller and physical controllers both feed it.
final class PadOutput {
    static let shared = PadOutput()

    enum Button: Hashable {
        case a, b, x, y, lb, rb, lt, rt, start, back, l3, r3, up, down, left, right
    }

    private var held: [AnyHashable: Set<Button>] = [:]       // per source: what it holds
    private var sticks: [AnyHashable: (lx: Double, ly: Double, rx: Double, ry: Double)] = [:]
    private var keyed: [Button: UInt32] = [:]                 // buttons sent as keys, still down
    private var arrowsFromStick: Set<UInt32> = []
    private var mouseTimer: Timer?

    /// XInput's masks; triggers are their own fields.
    private static let mask: [Button: UInt32] = [
        .up: 0x1, .down: 0x2, .left: 0x4, .right: 0x8, .start: 0x10, .back: 0x20, .l3: 0x40, .r3: 0x80,
        .lb: 0x100, .rb: 0x200, .a: 0x1000, .b: 0x2000, .x: 0x4000, .y: 0x8000,
    ]
    /// A keyboard player's keys: A advances (Enter), B is the menu (Escape), X is Space, Y holds
    /// Ctrl (skip), the shoulders page the backlog, the d-pad is the arrows.
    private static let key: [Button: UInt32] = [
        .a: VK.enter, .b: VK.escape, .x: VK.space, .y: VK.control, .lb: VK.pageUp, .rb: VK.pageDown,
        .lt: VK.shift, .rt: VK.tab, .start: VK.escape, .back: VK.backspace,
        .up: VK.up, .down: VK.down, .left: VK.left, .right: VK.right,
    ]

    func set(_ button: Button, _ down: Bool, from source: AnyHashable) {
        var h = held[source] ?? []
        guard down != h.contains(button) else { return }
        if down { h.insert(button) } else { h.remove(button) }
        held[source] = h
        let anyHeld = held.values.contains { $0.contains(button) }
        if down, keyed[button] == nil, EngineInput.padPolled() == 0, let vk = Self.key[button] {
            keyed[button] = vk
            EngineInput.key(vk, 1)
        } else if !anyHeld, let vk = keyed.removeValue(forKey: button) {
            EngineInput.key(vk, 0)
        }
        publish()
    }

    /// Sticks in -1...1, y down as a screen has it.
    func setSticks(lx: Double, ly: Double, rx: Double, ry: Double, from source: AnyHashable) {
        sticks[source] = (lx, ly, rx, ry)
        publish()
        guard EngineInput.padPolled() == 0 else { return releaseStickKeys() }
        // The left stick as the arrows, the right one as the mouse.
        let all = sticks.values
        let lx = all.map(\.lx).max(by: { abs($0) < abs($1) }) ?? 0
        let ly = all.map(\.ly).max(by: { abs($0) < abs($1) }) ?? 0
        var want: Set<UInt32> = []
        if lx < -0.5 { want.insert(VK.left) }
        if lx > 0.5 { want.insert(VK.right) }
        if ly < -0.5 { want.insert(VK.up) }
        if ly > 0.5 { want.insert(VK.down) }
        for vk in want.subtracting(arrowsFromStick) { EngineInput.key(vk, 1) }
        for vk in arrowsFromStick.subtracting(want) { EngineInput.key(vk, 0) }
        arrowsFromStick = want
        let moving = all.contains { abs($0.rx) > 0.15 || abs($0.ry) > 0.15 }
        if moving, mouseTimer == nil {
            mouseTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.moveMouse() }
        } else if !moving {
            mouseTimer?.invalidate()
            mouseTimer = nil
        }
    }

    /// Unplugs the pad and lets go of everything: the player is closing.
    func reset() {
        for vk in keyed.values { EngineInput.key(vk, 0) }
        keyed = [:]
        releaseStickKeys()
        held = [:]
        sticks = [:]
        mouseTimer?.invalidate()
        mouseTimer = nil
        EngineInput.pad(0, 0, 0, 0, 0, 0, 0, 0)
    }

    func plugIn() { publish() }

    private func releaseStickKeys() {
        for vk in arrowsFromStick { EngineInput.key(vk, 0) }
        arrowsFromStick = []
    }

    private func moveMouse() {
        let all = sticks.values
        let rx = all.map(\.rx).max(by: { abs($0) < abs($1) }) ?? 0
        let ry = all.map(\.ry).max(by: { abs($0) < abs($1) }) ?? 0
        EngineInput.mouseMove(Int32((rx * 12).rounded()), Int32((ry * 12).rounded()))
    }

    private func publish() {
        var buttons: UInt32 = 0
        var lt = false, rt = false
        for h in held.values {
            for b in h {
                buttons |= Self.mask[b] ?? 0
                if b == .lt { lt = true }
                if b == .rt { rt = true }
            }
        }
        func axis(_ v: Double) -> Int32 { Int32((max(-1, min(1, v)) * 32767).rounded()) }
        let all = sticks.values
        let lx = all.map(\.lx).max(by: { abs($0) < abs($1) }) ?? 0
        let ly = all.map(\.ly).max(by: { abs($0) < abs($1) }) ?? 0
        let rx = all.map(\.rx).max(by: { abs($0) < abs($1) }) ?? 0
        let ry = all.map(\.ry).max(by: { abs($0) < abs($1) }) ?? 0
        // XInput's Y is up; a screen's is down.
        EngineInput.pad(1, buttons, lt ? 255 : 0, rt ? 255 : 0, axis(lx), axis(-ly), axis(rx), axis(-ry))
    }
}

/// The profile's controls over the game, as Winlator draws them: white outlines at the overlay
/// opacity (0.4), a grid of width/100, circle and rect buttons labelled with their binding, a
/// four-arrow d-pad, sticks with a thumb. Touches that land on no control go through to the
/// game underneath.
final class InputControlsView: UIView {
    private final class Control {
        let element: ControlsProfile.Element
        var touch: UITouch?
        var states = [false, false, false, false]      // d-pad / stick directions: up, right, down, left
        var thumb: CGPoint?
        var pressed: [String] = []                       // key and mouse bindings held by this control
        init(_ e: ControlsProfile.Element) { element = e }
        var type: String { element.type }
        var scale: CGFloat { CGFloat(element.scale ?? 1) }
    }

    private var controls: [Control] = []
    private var icons: [Int: UIImage] = [:]
    private let source = "touch" as AnyHashable
    static let opacity: CGFloat = 0.4

    init(profile: ControlsProfile) {
        super.init(frame: .zero)
        backgroundColor = .clear
        isMultipleTouchEnabled = true
        isOpaque = false
        contentMode = .redraw
        controls = profile.elements.filter { ["BUTTON", "D_PAD", "STICK"].contains($0.type) }.map(Control.init)
        for c in controls {
            if let id = c.element.iconId, id > 0, icons[id] == nil,
               let url = Bundle.main.url(forResource: "\(id)", withExtension: "png", subdirectory: "InputControls/icons"),
               let image = UIImage(contentsOfFile: url.path) {
                icons[id] = image.withRenderingMode(.alwaysTemplate)
            }
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    private var snap: CGFloat { max(1, bounds.width / 100) }

    private func box(_ c: Control) -> CGRect {
        let s = snap
        var hw: CGFloat = 0, hh: CGFloat = 0
        switch c.type {
        case "D_PAD": hw = s * 7; hh = s * 7
        case "STICK": hw = s * 6; hh = s * 6
        default:
            switch c.element.shape ?? "CIRCLE" {
            case "RECT", "ROUND_RECT": hw = s * 4; hh = s * 2
            case "SQUARE": hw = s * 2.5; hh = s * 2.5
            default: hw = s * 3; hh = s * 3
            }
        }
        hw *= c.scale; hh *= c.scale
        let cx = CGFloat(c.element.x) * bounds.width, cy = CGFloat(c.element.y) * bounds.height
        return CGRect(x: cx - hw, y: cy - hh, width: hw * 2, height: hh * 2)
    }

    // MARK: Drawing

    override func draw(_ rect: CGRect) {
        let s = snap
        let stroke = s * 0.25
        let normal = UIColor.white.withAlphaComponent(Self.opacity)
        for c in controls {
            let b = box(c)
            let active = c.touch != nil
            let color = active ? UIColor.white.withAlphaComponent(min(1, Self.opacity + 0.35)) : normal
            color.setStroke()
            switch c.type {
            case "BUTTON":
                let path: UIBezierPath
                switch c.element.shape ?? "CIRCLE" {
                case "RECT": path = UIBezierPath(rect: b)
                case "ROUND_RECT": path = UIBezierPath(roundedRect: b, cornerRadius: b.height * 0.5)
                case "SQUARE": path = UIBezierPath(roundedRect: b, cornerRadius: s * 0.75 * c.scale)
                default: path = UIBezierPath(ovalIn: b)
                }
                if active {
                    UIColor.white.withAlphaComponent(0.15).setFill()
                    path.fill()
                }
                path.lineWidth = stroke
                path.stroke()
                if let id = c.element.iconId, id > 0, let icon = icons[id] {
                    let margin = s * ((c.element.shape ?? "CIRCLE") == "CIRCLE" || c.element.shape == "SQUARE" ? 2 : 1) * c.scale
                    let half = (min(b.width, b.height) - margin) * 0.5
                    color.setFill()
                    icon.withTintColor(color).draw(in: CGRect(x: b.midX - half, y: b.midY - half, width: half * 2, height: half * 2))
                } else {
                    drawLabel(label(c), in: b, inset: stroke * 2, maxSize: s * 2 * c.scale, color: color)
                }
            case "D_PAD":
                let offX = s * 2 * c.scale, offY = s * 3 * c.scale, start = s * c.scale
                for dir in 0..<4 {
                    let p = dpadPath(dir, b, offX, offY, start)
                    (c.states[dir] ? UIColor.white.withAlphaComponent(min(1, Self.opacity + 0.35)) : normal).setStroke()
                    p.lineWidth = stroke
                    p.stroke()
                }
            case "STICK":
                let ring = UIBezierPath(ovalIn: b)
                ring.lineWidth = stroke
                ring.stroke()
                let t = c.thumb ?? CGPoint(x: b.midX, y: b.midY)
                let r = s * 3.5 * c.scale
                let thumb = UIBezierPath(ovalIn: CGRect(x: t.x - r, y: t.y - r, width: r * 2, height: r * 2))
                UIColor.white.withAlphaComponent(min(50.0 / 255, Self.opacity)).setFill()
                thumb.fill()
                let edge = UIBezierPath(ovalIn: CGRect(x: t.x - r - stroke / 2, y: t.y - r - stroke / 2,
                                                       width: (r + stroke / 2) * 2, height: (r + stroke / 2) * 2))
                edge.lineWidth = stroke
                edge.stroke()
            default: break
            }
        }
    }

    /// Winlator's `getDisplayText`: the binding's name without its family ("BUTTON A" -> "A").
    private func label(_ c: Control) -> String {
        if let t = c.element.text, !t.isEmpty { return t }
        let b = c.element.bindings.first ?? "NONE"
        let names = ["GAMEPAD_BUTTON_L1": "LB", "GAMEPAD_BUTTON_R1": "RB", "GAMEPAD_BUTTON_L2": "LT",
                     "GAMEPAD_BUTTON_R2": "RT", "KEY_CTRL_L": "L CTRL", "KEY_SHIFT_L": "L SHIFT",
                     "KEY_ALT_L": "L ALT", "MOUSE_LEFT_BUTTON": "ML", "MOUSE_RIGHT_BUTTON": "MR"]
        var text = names[b] ?? b.replacingOccurrences(of: "GAMEPAD_BUTTON_", with: "")
            .replacingOccurrences(of: "GAMEPAD_", with: "").replacingOccurrences(of: "KEY_", with: "")
            .replacingOccurrences(of: "MOUSE_", with: "").replacingOccurrences(of: "_", with: " ")
        if text.count > 7 { text = text.split(separator: " ").compactMap(\.first).map(String.init).joined() }
        return text
    }

    private func drawLabel(_ text: String, in b: CGRect, inset: CGFloat, maxSize: CGFloat, color: UIColor) {
        var size = maxSize
        let probe = (text as NSString).size(withAttributes: [.font: UIFont.systemFont(ofSize: 48, weight: .regular)])
        if probe.width > 0 { size = min(maxSize, 48 * (b.width - inset) / probe.width) }
        let attrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: size, weight: .regular), .foregroundColor: color]
        let sz = (text as NSString).size(withAttributes: attrs)
        (text as NSString).draw(at: CGPoint(x: b.midX - sz.width / 2, y: b.midY - sz.height / 2), withAttributes: attrs)
    }

    /// Winlator's `setDPadDirectionPath`: one arrow of the cross.
    private func dpadPath(_ dir: Int, _ b: CGRect, _ offX: CGFloat, _ offY: CGFloat, _ start: CGFloat) -> UIBezierPath {
        let cx = b.midX, cy = b.midY
        let p = UIBezierPath()
        switch dir {
        case 0:
            p.move(to: CGPoint(x: cx, y: cy - start)); p.addLine(to: CGPoint(x: cx - offX, y: cy - offY))
            p.addLine(to: CGPoint(x: cx - offX, y: b.minY)); p.addLine(to: CGPoint(x: cx + offX, y: b.minY))
            p.addLine(to: CGPoint(x: cx + offX, y: cy - offY))
        case 1:
            p.move(to: CGPoint(x: cx + start, y: cy)); p.addLine(to: CGPoint(x: cx + offY, y: cy - offX))
            p.addLine(to: CGPoint(x: b.maxX, y: cy - offX)); p.addLine(to: CGPoint(x: b.maxX, y: cy + offX))
            p.addLine(to: CGPoint(x: cx + offY, y: cy + offX))
        case 2:
            p.move(to: CGPoint(x: cx, y: cy + start)); p.addLine(to: CGPoint(x: cx - offX, y: cy + offY))
            p.addLine(to: CGPoint(x: cx - offX, y: b.maxY)); p.addLine(to: CGPoint(x: cx + offX, y: b.maxY))
            p.addLine(to: CGPoint(x: cx + offX, y: cy + offY))
        default:
            p.move(to: CGPoint(x: cx - start, y: cy)); p.addLine(to: CGPoint(x: cx - offY, y: cy - offX))
            p.addLine(to: CGPoint(x: b.minX, y: cy - offX)); p.addLine(to: CGPoint(x: b.minX, y: cy + offX))
            p.addLine(to: CGPoint(x: cx - offY, y: cy + offX))
        }
        p.close()
        return p
    }

    // MARK: Touch

    /// Only the controls take touches; anything else goes to the game underneath.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        controls.contains { box($0).contains(point) }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches {
            let p = t.location(in: self)
            guard let c = controls.first(where: { $0.touch == nil && box($0).contains(p) }) else { continue }
            c.touch = t
            if c.type == "BUTTON" { press(c, true) } else { move(c, to: p) }
        }
        setNeedsDisplay()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches {
            guard let c = controls.first(where: { $0.touch === t }), c.type != "BUTTON" else { continue }
            move(c, to: t.location(in: self))
        }
        setNeedsDisplay()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { end(touches) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { end(touches) }

    private func end(_ touches: Set<UITouch>) {
        for t in touches {
            guard let c = controls.first(where: { $0.touch === t }) else { continue }
            c.touch = nil
            if c.type == "BUTTON" { press(c, false) } else { release(c) }
        }
        setNeedsDisplay()
    }

    /// Winlator's `handleTouchMove`: the offset from the centre, clamped to the radius, as -1...1.
    private func move(_ c: Control, to p: CGPoint) {
        let b = box(c)
        let radius = b.width * 0.5
        var dx = p.x - b.midX, dy = p.y - b.midY
        let d = (dx * dx + dy * dy).squareRoot()
        if d > radius, d > 0 { dx *= radius / d; dy *= radius / d }
        let nx = Double(max(-1, min(1, dx / radius))), ny = Double(max(-1, min(1, dy / radius)))
        if c.type == "STICK" {
            c.thumb = CGPoint(x: b.midX + CGFloat(nx) * radius, y: b.midY + CGFloat(ny) * radius)
            if c.element.bindings.first?.hasPrefix("GAMEPAD_LEFT_THUMB") == true {
                PadOutput.shared.setSticks(lx: dead(nx), ly: dead(ny), rx: currentRight.x, ry: currentRight.y, from: source)
                currentLeft = (dead(nx), dead(ny))
            } else if c.element.bindings.first?.hasPrefix("GAMEPAD_RIGHT_THUMB") == true {
                PadOutput.shared.setSticks(lx: currentLeft.x, ly: currentLeft.y, rx: dead(nx), ry: dead(ny), from: source)
                currentRight = (dead(nx), dead(ny))
            } else {
                directions(c, [ny <= -0.15, nx >= 0.15, ny >= 0.15, nx <= -0.15])
            }
        } else {
            directions(c, [ny <= -0.3, nx >= 0.3, ny >= 0.3, nx <= -0.3])
        }
    }

    private var currentLeft: (x: Double, y: Double) = (0, 0)
    private var currentRight: (x: Double, y: Double) = (0, 0)
    private func dead(_ v: Double) -> Double { abs(v) < 0.15 ? 0 : v }

    private func release(_ c: Control) {
        c.thumb = nil
        if c.type == "STICK", c.element.bindings.first?.hasPrefix("GAMEPAD_LEFT_THUMB") == true {
            currentLeft = (0, 0)
            PadOutput.shared.setSticks(lx: 0, ly: 0, rx: currentRight.x, ry: currentRight.y, from: source)
        } else if c.type == "STICK", c.element.bindings.first?.hasPrefix("GAMEPAD_RIGHT_THUMB") == true {
            currentRight = (0, 0)
            PadOutput.shared.setSticks(lx: currentLeft.x, ly: currentLeft.y, rx: 0, ry: 0, from: source)
        } else {
            directions(c, [false, false, false, false])
        }
    }

    /// A d-pad's (or a key-bound stick's) four directions, each its own binding.
    private func directions(_ c: Control, _ want: [Bool]) {
        for i in 0..<4 where want[i] != c.states[i] {
            c.states[i] = want[i]
            if i < c.element.bindings.count { send(c.element.bindings[i], want[i], control: c) }
        }
    }

    private func press(_ c: Control, _ down: Bool) {
        for b in c.element.bindings where b != "NONE" { send(b, down, control: c) }
    }

    /// One binding, down or up: a gamepad control to the pad, a key or mouse button to the engine.
    private func send(_ binding: String, _ down: Bool, control c: Control) {
        if let button = Self.gamepad[binding] {
            PadOutput.shared.set(button, down, from: source)
        } else if let vk = Self.virtualKey(binding) {
            EngineInput.key(vk, down ? 1 : 0)
        } else if let mb = ["MOUSE_LEFT_BUTTON": Int32(0), "MOUSE_RIGHT_BUTTON": 1, "MOUSE_MIDDLE_BUTTON": 2][binding] {
            EngineInput.mouseButton(mb, down ? 1 : 0)
        }
    }

    private static let gamepad: [String: PadOutput.Button] = [
        "GAMEPAD_BUTTON_A": .a, "GAMEPAD_BUTTON_B": .b, "GAMEPAD_BUTTON_X": .x, "GAMEPAD_BUTTON_Y": .y,
        "GAMEPAD_BUTTON_L1": .lb, "GAMEPAD_BUTTON_R1": .rb, "GAMEPAD_BUTTON_L2": .lt, "GAMEPAD_BUTTON_R2": .rt,
        "GAMEPAD_BUTTON_START": .start, "GAMEPAD_BUTTON_SELECT": .back, "GAMEPAD_BUTTON_L3": .l3,
        "GAMEPAD_BUTTON_R3": .r3, "GAMEPAD_DPAD_UP": .up, "GAMEPAD_DPAD_DOWN": .down,
        "GAMEPAD_DPAD_LEFT": .left, "GAMEPAD_DPAD_RIGHT": .right,
    ]

    /// Winlator's KEY_* bindings as Windows virtual keys.
    static func virtualKey(_ b: String) -> UInt32? {
        guard b.hasPrefix("KEY_") else { return nil }
        let k = String(b.dropFirst(4))
        if k.count == 1, let c = k.unicodeScalars.first, ("A"..."Z").contains(Character(c)) || ("0"..."9").contains(Character(c)) {
            return c.value
        }
        if k.hasPrefix("F"), let n = Int(k.dropFirst()), (1...12).contains(n) { return UInt32(0x6F + n) }
        if k.hasPrefix("KP_"), let n = Int(k.dropFirst(3)) { return UInt32(0x60 + n) }
        let table: [String: UInt32] = [
            "UP": VK.up, "DOWN": VK.down, "LEFT": VK.left, "RIGHT": VK.right, "ENTER": VK.enter, "ESC": VK.escape,
            "BKSP": VK.backspace, "DEL": VK.delete, "TAB": VK.tab, "SPACE": VK.space, "CTRL_L": VK.control,
            "CTRL_R": VK.control, "SHIFT_L": VK.shift, "SHIFT_R": VK.shift, "ALT_L": VK.alt, "ALT_R": VK.alt,
            "HOME": VK.home, "END": VK.end, "PG_UP": VK.pageUp, "PG_DOWN": VK.pageDown, "INSERT": 0x2D,
            "MINUS": 0xBD, "EQUAL": 0xBB, "COMMA": 0xBC, "PERIOD": 0xBE, "SLASH": 0xBF, "SEMICOLON": 0xBA,
            "APOSTROPHE": 0xDE, "BRACKET_LEFT": 0xDB, "BRACKET_RIGHT": 0xDD, "BACKSLASH": 0xDC, "GRAVE": 0xC0,
        ]
        return table[k]
    }
}

/// The soft keyboard, for a game that asks for text (a name, a save title): each character as
/// its key, Shift held for capitals.
final class SoftKeyboardView: UIView, UIKeyInput {
    override var canBecomeFirstResponder: Bool { true }
    var hasText: Bool { false }
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no

    func insertText(_ text: String) {
        for ch in text {
            if ch == "\n" { tap(VK.enter); continue }
            guard let ascii = ch.asciiValue else { continue }
            switch ch {
            case "a"..."z": tap(UInt32(ascii - 32))
            case "A"..."Z": EngineInput.key(VK.shift, 1); tap(UInt32(ascii)); EngineInput.key(VK.shift, 0)
            case "0"..."9": tap(UInt32(ascii))
            case " ": tap(VK.space)
            case "-": tap(0xBD)
            case ".": tap(0xBE)
            case ",": tap(0xBC)
            default: break
            }
        }
    }

    func deleteBackward() { tap(VK.backspace) }

    private func tap(_ vk: UInt32) {
        EngineInput.key(vk, 1)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { EngineInput.key(vk, 0) }
    }
}
