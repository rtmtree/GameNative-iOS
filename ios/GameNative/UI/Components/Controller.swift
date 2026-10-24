import GameController
import Observation
import SwiftUI

/// The buttons GameNative's screens answer to (`GamepadButton`).
enum ControllerButton: Equatable {
    case a, b, x, y, lb, rb, start, select, up, down, left, right
}

/// Game controller input, as GameNative's `onPreviewKeyEvent` handlers see it: one event per
/// press, with the D-pad and left stick repeating while held so focus can travel.
@Observable
final class Controller {
    static let shared = Controller()

    /// A screen's handler; the most recently shown screen gets every press, so a game page
    /// over the library keeps the library from also acting on B.
    final class Handler {
        var handle: (ControllerButton) -> Void = { _ in }
    }

    private(set) var isConnected = false
    #if DEBUG
    /// `-controllerScript "right,down,a"` replays presses without a pad attached, one a second.
    private var scripted = false
    #endif
    @ObservationIgnored private var handlers: [Handler] = []

    private var repeatTask: Task<Void, Never>?
    private var held: ControllerButton?

    private init() {
        NotificationCenter.default.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                if let controller = note.object as? GCController { self?.attach(controller) }
                self?.refreshConnected()
            }
        }
        NotificationCenter.default.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshConnected() }
        }
        GCController.controllers().forEach(attach)
        refreshConnected()
        GCController.startWirelessControllerDiscovery()
        #if DEBUG
        if let script = UserDefaults.standard.string(forKey: "controllerScript") {
            scripted = true
            isConnected = true
            let buttons: [ControllerButton] = script.split(separator: ",").compactMap {
                switch $0 {
                case "a": .a
                case "b": .b
                case "x": .x
                case "y": .y
                case "lb": .lb
                case "rb": .rb
                case "start": .start
                case "select": .select
                case "up": .up
                case "down": .down
                case "left": .left
                case "right": .right
                default: nil
                }
            }
            Task { @MainActor in
                for button in buttons {
                    try? await Task.sleep(for: .seconds(1))
                    self.send(button)
                }
            }
        }
        #endif
    }

    private func refreshConnected() {
        #if DEBUG
        if scripted { return }
        #endif
        isConnected = !GCController.controllers().isEmpty
    }

    /// The symbol the connected controller draws for a button, for the hint bar.
    func symbol(for button: ControllerButton) -> String {
        let pad = GCController.current?.extendedGamepad
        let element: GCControllerElement? = switch button {
        case .a: pad?.buttonA
        case .b: pad?.buttonB
        case .x: pad?.buttonX
        case .y: pad?.buttonY
        case .lb: pad?.leftShoulder
        case .rb: pad?.rightShoulder
        case .start: pad?.buttonMenu
        case .select: pad?.buttonOptions
        default: pad?.dpad
        }
        if let name = element?.sfSymbolsName { return name }
        return switch button {
        case .a: "a.circle"
        case .b: "b.circle"
        case .x: "x.circle"
        case .y: "y.circle"
        case .lb: "l1.rectangle.roundedbottom"
        case .rb: "r1.rectangle.roundedbottom"
        case .start: "line.3.horizontal.circle"
        case .select: "rectangle.fill.on.rectangle.fill.circle"
        default: "dpad"
        }
    }

    private func attach(_ controller: GCController) {
        guard let pad = controller.extendedGamepad else { return }
        func bind(_ input: GCControllerButtonInput?, _ button: ControllerButton) {
            input?.pressedChangedHandler = { [weak self] _, _, pressed in
                guard pressed else { return }
                self?.emit(button)
            }
        }
        bind(pad.buttonA, .a)
        bind(pad.buttonB, .b)
        bind(pad.buttonX, .x)
        bind(pad.buttonY, .y)
        bind(pad.leftShoulder, .lb)
        bind(pad.rightShoulder, .rb)
        bind(pad.buttonMenu, .start)
        bind(pad.buttonOptions, .select)
        pad.dpad.valueChangedHandler = { [weak self] _, x, y in self?.direction(x: x, y: y) }
        pad.leftThumbstick.valueChangedHandler = { [weak self] _, x, y in self?.direction(x: x, y: y) }
    }

    func push(_ handler: Handler) {
        handlers.removeAll { $0 === handler }
        handlers.append(handler)
    }

    func remove(_ handler: Handler) {
        handlers.removeAll { $0 === handler }
    }

    private func send(_ button: ControllerButton) {
        handlers.last?.handle(button)
    }

    private func emit(_ button: ControllerButton) {
        Task { @MainActor in self.send(button) }
    }

    /// A direction fires once, then repeats every 120 ms after 400 ms held.
    private func direction(x: Float, y: Float) {
        let button: ControllerButton? =
            abs(x) < 0.5 && abs(y) < 0.5 ? nil
            : abs(x) > abs(y) ? (x > 0 ? .right : .left)
            : (y > 0 ? .up : .down)
        Task { @MainActor in
            guard button != self.held else { return }
            self.held = button
            self.repeatTask?.cancel()
            guard let button else { return }
            self.send(button)
            self.repeatTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(400))
                while !Task.isCancelled, self.held == button {
                    self.send(button)
                    try? await Task.sleep(for: .milliseconds(120))
                }
            }
        }
    }
}

extension View {
    /// Runs `handle` for every controller press while this view is the frontmost one asking.
    func onControllerButton(_ handle: @escaping (ControllerButton) -> Void) -> some View {
        modifier(ControllerHandler(handle: handle))
    }
}

private struct ControllerHandler: ViewModifier {
    let handle: (ControllerButton) -> Void
    @State private var handler = Controller.Handler()

    func body(content: Content) -> some View {
        handler.handle = handle
        return content
            .onAppear { Controller.shared.push(handler) }
            .onDisappear { Controller.shared.remove(handler) }
    }
}

/// `focusRing`: a slowly turning blue-and-purple ring around whatever a controller has focused.
struct FocusRing: ViewModifier {
    let isFocused: Bool
    var cornerRadius: CGFloat = 12
    var width: CGFloat = 4
    @State private var angle: Double = 0

    func body(content: Content) -> some View {
        content.overlay {
            if isFocused {
                RoundedRectangle(cornerRadius: cornerRadius)
                    .strokeBorder(AngularGradient(colors: [Scheme.tertiary, Scheme.primary, Scheme.tertiary],
                                                  center: .center, angle: .degrees(angle)),
                                  lineWidth: width)
                    .onAppear {
                        withAnimation(.linear(duration: 5).repeatForever(autoreverses: false)) { angle = 360 }
                    }
                    .onDisappear { angle = 0 }
            }
        }
    }
}

extension View {
    func focusRing(_ isFocused: Bool, cornerRadius: CGFloat = 12, width: CGFloat = 4) -> some View {
        modifier(FocusRing(isFocused: isFocused, cornerRadius: cornerRadius, width: width))
    }
}

/// `GamepadActionBar`: the button hints along the bottom while a controller is connected and
/// the window is wider than a phone in portrait (`shouldShowGamepadUI`).
struct GamepadActionBar: View {
    struct Action: Identifiable {
        let button: ControllerButton
        let label: LocalizedStringKey
        var id: String { "\(button)" }
    }

    let actions: [Action]
    @State private var controller = Controller.shared
    @State private var prefs = Prefs.shared
    @Environment(\.windowWidthClass) private var widthClass

    var body: some View {
        if controller.isConnected && prefs.showGamepadHints && widthClass != .compact && !actions.isEmpty {
            HStack {
                ForEach(actions) { action in
                    HStack(spacing: 6) {
                        Image(systemName: controller.symbol(for: prefs.swapFaceButtons ? action.button.swapped : action.button))
                            .font(.system(size: 22))
                        Text(action.label)
                            .textStyle(.labelMedium, weight: .medium)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                    .foregroundStyle(Scheme.onSurface.opacity(0.9))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 12)
            .background(Scheme.surfaceContainerHigh.opacity(0.3), in: RoundedRectangle(cornerRadius: 16))
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(LinearGradient(colors: [.clear, Scheme.surface.opacity(0.95)], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea())
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

private extension ControllerButton {
    /// "Swap face buttons" swaps A↔B and X↔Y in the hints.
    var swapped: ControllerButton {
        switch self {
        case .a: .b
        case .b: .a
        case .x: .y
        case .y: .x
        default: self
        }
    }
}
