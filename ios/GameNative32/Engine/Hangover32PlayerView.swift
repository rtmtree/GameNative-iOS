import GameController
import SwiftUI
import UIKit

/// The picture: a UIImageView the engine's frames go into, started on first appearance.
private struct EngineViewRep: UIViewRepresentable {
    let run: EngineRun

    func makeUIView(context: Context) -> UIImageView {
        let v = UIImageView(frame: .zero)
        v.backgroundColor = .black
        v.contentMode = .scaleAspectFit
        v.isUserInteractionEnabled = true
        DispatchQueue.main.async { Hangover32Engine.shared.start(run, into: v) }
        return v
    }
    func updateUIView(_ uiView: UIImageView, context: Context) {}

    // Take the size offered, not the image's: a UIImageView reports its image's size as its
    // intrinsic size, and a 1280x720 frame would lay out at 1280x720 points.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIImageView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }
}

/// The on-screen controller: Android GameNative's (InputControlsView), profile 0.
struct InputControlsRep: UIViewRepresentable {
    let profile: ControlsProfile
    func makeUIView(context: Context) -> InputControlsView { InputControlsView(profile: profile) }
    func updateUIView(_ uiView: InputControlsView, context: Context) { uiView.setNeedsDisplay() }
}

/// A zero-size view that brings up the soft keyboard while it is first responder.
struct SoftKeyboardRep: UIViewRepresentable {
    let shown: Bool
    func makeUIView(context: Context) -> SoftKeyboardView { SoftKeyboardView() }
    func updateUIView(_ v: SoftKeyboardView, context: Context) {
        DispatchQueue.main.async {
            if shown, !v.isFirstResponder { v.becomeFirstResponder() }
            if !shown, v.isFirstResponder { v.resignFirstResponder() }
        }
    }
}

/// A game on the engine, full screen: the picture, touch as the mouse (VNHub's rules: a tap
/// clicks where it landed, a drag moves the pointer), Android GameNative's on-screen
/// controller over it (shown when no controller is connected, as there), the soft keyboard for
/// text, and game controllers and hardware keyboards through GameController.
struct Hangover32PlayerView: View {
    let run: EngineRun
    let onClose: () -> Void

    @ObservedObject private var engine = Hangover32Engine.shared
    @StateObject private var input = PlayerInput()
    @State private var touchDown = false
    @State private var lastTouch = CGPoint.zero
    @State private var touchStart = CGPoint.zero
    @State private var touchDragged = false
    /// As Android GameNative: the on-screen controller when no physical one is connected.
    @State private var showControls = GCController.controllers().isEmpty
    @State private var showKeyboard = false
    private let profile = ControlsProfile.load(0)

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            GeometryReader { geo in
                let fw = CGFloat(engine.frameW > 0 ? engine.frameW : 800)
                let fh = CGFloat(engine.frameH > 0 ? engine.frameH : 600)
                let k = min(geo.size.width / fw, geo.size.height / fh)
                let renderW = fw * k, renderH = fh * k
                EngineViewRep(run: run)
                    .frame(width: renderW, height: renderH)
                    // An overlay of the picture, attached before the offset, so a touch's
                    // location is the picture's own coordinates.
                    .overlay(
                        Color.clear
                            .contentShape(Rectangle())
                            .gesture(
                                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                                    .onChanged { v in touchMoved(to: v.location, in: CGSize(width: renderW, height: renderH)) }
                                    .onEnded { _ in touchEnded() }
                            )
                    )
                    .offset(x: (geo.size.width - renderW) / 2, y: (geo.size.height - renderH) / 2)
            }
            .ignoresSafeArea()

            if let failure = engine.failure {
                ScrollView {
                    Text(failure)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                        .padding(.top, 56)
                }
                .background(.black.opacity(0.85))
            } else if engine.frameCount == 0 {
                VStack(spacing: 12) {
                    ProgressView().tint(.white)
                    Text(run.title).font(.headline).foregroundStyle(.white)
                    Text(engine.statusLine).font(.caption).foregroundStyle(.white.opacity(0.7))
                    if !engine.progress.isEmpty {
                        Text(engine.progress).font(.caption2.monospaced()).foregroundStyle(.white.opacity(0.5))
                    }
                }
                .padding(24)
            }

            if showControls, let profile, engine.frameCount > 0 || engine.failure == nil {
                InputControlsRep(profile: profile)
                    .ignoresSafeArea()
            }
            SoftKeyboardRep(shown: showKeyboard).frame(width: 0, height: 0)

            PlayerTopBar(showControls: $showControls, showKeyboard: $showKeyboard,
                         busy: engine.busy && engine.failure == nil && engine.frameCount > 0) {
                releaseEverything()
                PadOutput.shared.reset()
                engine.stop()
                onClose()
            }

            PlayerToastOverlay()
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .onAppear {
            EngineInput.useNative()
            input.attach()
            PadOutput.shared.plugIn()
        }
        .onDisappear {
            input.detach()
            releaseEverything()
            PadOutput.shared.reset()
            engine.stop()
        }
    }

    // MARK: - touch as mouse

    private func guestPoint(_ p: CGPoint, in size: CGSize) -> CGPoint? {
        let fw = CGFloat(engine.frameW > 0 ? engine.frameW : 800)
        let fh = CGFloat(engine.frameH > 0 ? engine.frameH : 600)
        guard size.width > 0, size.height > 0 else { return nil }
        let k = min(size.width / fw, size.height / fh)
        guard k > 0 else { return nil }
        let x = p.x / k, y = p.y / k
        guard x >= 0, y >= 0, x < fw, y < fh else { return nil }
        return CGPoint(x: x, y: y)
    }

    /// A tap is a click where the finger went down; movement past a small threshold becomes
    /// relative mouse motion, which is what a mouse reports and what camera look wants.
    private func touchMoved(to p: CGPoint, in size: CGSize) {
        guard let g = guestPoint(p, in: size) else { return }
        defer { lastTouch = g }
        if !touchDown {
            touchDown = true
            touchStart = g
            touchDragged = false
            return
        }
        if !touchDragged {
            let mx = g.x - touchStart.x, my = g.y - touchStart.y
            if mx * mx + my * my < 36 { return }
            touchDragged = true
        }
        EngineInput.mouseMove(Int32((g.x - lastTouch.x).rounded()), Int32((g.y - lastTouch.y).rounded()))
    }

    private func touchEnded() {
        guard touchDown else { return }
        touchDown = false
        if !touchDragged {
            let x = Int32(touchStart.x.rounded()), y = Int32(touchStart.y.rounded())
            EngineInput.click(x, y, 1)
            // Released a beat later: a game that samples the button once a frame never sees a
            // press that came and went between two of its frames.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { EngineInput.click(x, y, 0) }
        }
        touchDragged = false
    }

    /// Let go of everything: a key held when the player closes would stay held.
    private func releaseEverything() {
        for vk in [VK.enter, VK.space, VK.escape, VK.control, VK.shift, VK.left, VK.up, VK.right,
                   VK.down, VK.tab, VK.backspace] {
            EngineInput.key(vk, 0)
        }
        EngineInput.mouseButton(0, 0)
        EngineInput.mouseButton(1, 0)
        touchDown = false
    }
}

/// Three small buttons at the top centre, the one place the controller's profiles leave free
/// (the triggers sit in the corners): close, the on-screen controller, the keyboard.
struct PlayerTopBar: View {
    @Binding var showControls: Bool
    @Binding var showKeyboard: Bool
    var busy = false
    let onClose: () -> Void

    var body: some View {
        VStack {
            HStack(alignment: .top, spacing: 10) {
                button("xmark", action: onClose)
                button(showControls ? "gamecontroller.fill" : "gamecontroller") { showControls.toggle() }
                button(showKeyboard ? "keyboard.chevron.compact.down" : "keyboard") { showKeyboard.toggle() }
                if busy { ProgressView().tint(.white).frame(width: 34, height: 34) }
            }
            Spacer()
        }
        .padding(.top, 6)
    }

    private func button(_ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white.opacity(0.75))
                .frame(width: 34, height: 34)
                // Dark under the white stroke, so it reads over a bright scene as over a dark one.
                .background(.black.opacity(0.35), in: Circle())
                .overlay(Circle().stroke(.white.opacity(InputControlsView.opacity), lineWidth: 1.5))
        }
        .buttonStyle(.plain)
    }
}

/// The Steam session's notices (an achievement, a cloud sync) over the game, at the top.
struct PlayerToastOverlay: View {
    @ObservedObject private var toast = PlayerToast.shared

    var body: some View {
        ZStack {
            if let text = toast.text {
                VStack {
                    Text(text)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.black.opacity(0.75), in: Capsule())
                        .padding(.top, 54)
                    Spacer()
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .allowsHitTesting(false)
        .animation(.easeInOut(duration: 0.25), value: toast.text)
    }
}

/// Windows virtual-key codes the player sends.
enum VK {
    static let backspace: UInt32 = 0x08
    static let tab: UInt32 = 0x09
    static let enter: UInt32 = 0x0D
    static let shift: UInt32 = 0x10
    static let control: UInt32 = 0x11
    static let alt: UInt32 = 0x12
    static let escape: UInt32 = 0x1B
    static let space: UInt32 = 0x20
    static let pageUp: UInt32 = 0x21
    static let pageDown: UInt32 = 0x22
    static let end: UInt32 = 0x23
    static let home: UInt32 = 0x24
    static let left: UInt32 = 0x25
    static let up: UInt32 = 0x26
    static let right: UInt32 = 0x27
    static let down: UInt32 = 0x28
    static let delete: UInt32 = 0x2E
}

/// Game controllers and hardware keyboards. A controller is the engine's XInput pad, or the
/// keys a keyboard player would press for a game that never asks XInput (PadOutput); a
/// hardware keyboard is the keyboard.
final class PlayerInput: ObservableObject {
    private var observers: [NSObjectProtocol] = []
    private let source = "controller" as AnyHashable

    func attach() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] note in
            if let c = note.object as? GCController { self?.bind(c) }
        })
        observers.append(nc.addObserver(forName: .GCKeyboardDidConnect, object: nil, queue: .main) { [weak self] _ in
            self?.bindKeyboard()
        })
        GCController.controllers().forEach(bind)
        bindKeyboard()
    }

    func detach() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        for c in GCController.controllers() { c.extendedGamepad?.valueChangedHandler = nil }
        GCKeyboard.coalesced?.keyboardInput?.keyChangedHandler = nil
    }

    private func bind(_ controller: GCController) {
        guard let pad = controller.extendedGamepad else { return }
        let out = PadOutput.shared
        let source = self.source
        func button(_ input: GCControllerButtonInput?, _ b: PadOutput.Button) {
            input?.pressedChangedHandler = { _, _, pressed in out.set(b, pressed, from: source) }
        }
        button(pad.buttonA, .a)
        button(pad.buttonB, .b)
        button(pad.buttonX, .x)
        button(pad.buttonY, .y)
        button(pad.leftShoulder, .lb)
        button(pad.rightShoulder, .rb)
        button(pad.leftTrigger, .lt)
        button(pad.rightTrigger, .rt)
        button(pad.buttonMenu, .start)
        button(pad.buttonOptions, .back)
        button(pad.leftThumbstickButton, .l3)
        button(pad.rightThumbstickButton, .r3)
        button(pad.dpad.up, .up)
        button(pad.dpad.down, .down)
        button(pad.dpad.left, .left)
        button(pad.dpad.right, .right)
        let sticks: (GCControllerDirectionPad, Float, Float) -> Void = { _, _, _ in
            out.setSticks(lx: Double(pad.leftThumbstick.xAxis.value), ly: Double(-pad.leftThumbstick.yAxis.value),
                          rx: Double(pad.rightThumbstick.xAxis.value), ry: Double(-pad.rightThumbstick.yAxis.value),
                          from: source)
        }
        pad.leftThumbstick.valueChangedHandler = sticks
        pad.rightThumbstick.valueChangedHandler = sticks
    }

    private func bindKeyboard() {
        GCKeyboard.coalesced?.keyboardInput?.keyChangedHandler = { _, _, code, pressed in
            if let vk = Self.virtualKey(code) { EngineInput.key(vk, pressed ? 1 : 0) }
        }
    }

    /// A HID usage (GCKeyCode) as a Windows virtual key.
    static func virtualKey(_ code: GCKeyCode) -> UInt32? {
        let u = Int(code.rawValue)
        switch u {
        case 0x04...0x1D: return UInt32(0x41 + u - 0x04)        // A-Z
        case 0x1E...0x26: return UInt32(0x31 + u - 0x1E)        // 1-9
        case 0x27: return 0x30                                   // 0
        case 0x28, 0x58: return VK.enter                         // Return, keypad Enter
        case 0x29: return VK.escape
        case 0x2A: return VK.backspace
        case 0x2B: return VK.tab
        case 0x2C: return VK.space
        case 0x3A...0x45: return UInt32(0x70 + u - 0x3A)        // F1-F12
        case 0x4A: return VK.home
        case 0x4B: return VK.pageUp
        case 0x4C: return VK.delete
        case 0x4D: return VK.end
        case 0x4E: return VK.pageDown
        case 0x4F: return VK.right
        case 0x50: return VK.left
        case 0x51: return VK.down
        case 0x52: return VK.up
        case 0xE0, 0xE4: return VK.control
        case 0xE1, 0xE5: return VK.shift
        case 0xE2, 0xE6: return VK.alt
        default: return nil
        }
    }
}
