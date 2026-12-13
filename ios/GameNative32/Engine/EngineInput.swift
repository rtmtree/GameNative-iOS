import Foundation
import WebKit

/// Where the player's input goes: the native engine in this process (its C API), or the wasm
/// engine of the Hybrid player, in a web view (its page's `window.__hg32`). The on-screen
/// controller, the soft keyboard, game controllers and hardware keyboards all send through
/// here, so they behave the same on either engine. The calls mirror the C API's.
enum EngineInput {
    private static var web = false
    private static weak var page: WKWebView?
    private static var script: [String] = []
    private static var webPadPolled = false

    /// The native engine: every call goes straight to it.
    static func useNative() {
        web = false
        page = nil
        script = []
    }

    /// The Hybrid player's page. Calls made in one turn of the main loop reach it as one script.
    static func useWeb(_ webView: WKWebView) {
        web = true
        page = webView
        script = []
        webPadPolled = false
    }

    /// The page said its game asked XInput for a pad (`[pad] the game polls XInput`).
    static func notePadPolled() { webPadPolled = true }

    static func key(_ vk: UInt32, _ down: Int32) {
        if web { send("key(\(vk),\(down))") } else { hangover32_key(vk, down) }
    }

    static func click(_ x: Int32, _ y: Int32, _ down: Int32) {
        if web { send("click(\(x),\(y),\(down),0)") } else { hangover32_click(x, y, down) }
    }

    static func mouseMove(_ dx: Int32, _ dy: Int32) {
        if web { send("move(\(dx),\(dy))") } else { hangover32_mouse_move(dx, dy) }
    }

    /// 0 left, 1 right, 2 middle.
    static func mouseButton(_ button: Int32, _ down: Int32) {
        if web { send("button(\(down),\(button))") } else { hangover32_mouse_button_n(button, down) }
    }

    static func pad(_ connected: Int32, _ buttons: UInt32, _ lt: Int32, _ rt: Int32,
                    _ lx: Int32, _ ly: Int32, _ rx: Int32, _ ry: Int32) {
        if web {
            send(connected != 0 ? "pad(true,\(buttons),\(lt),\(rt),\(lx),\(ly),\(rx),\(ry))" : "pad(false)")
        } else {
            hangover32_pad(connected, buttons, lt, rt, lx, ly, rx, ry)
        }
    }

    static func padPolled() -> Int32 {
        web ? (webPadPolled ? 1 : 0) : hangover32_pad_polled()
    }

    private static func send(_ call: String) {
        guard page != nil else { return }
        if script.isEmpty { DispatchQueue.main.async(execute: flush) }
        script.append("h.\(call)")
    }

    private static func flush() {
        let body = script.joined(separator: ";")
        script = []
        guard let page, !body.isEmpty else { return }
        page.evaluateJavaScript("(function(){var h=window.__hg32;if(!h)return;try{\(body)}catch(e){}})();",
                                completionHandler: nil)
    }
}
