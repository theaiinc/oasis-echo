import AppKit
import KeyboardShortcuts

extension KeyboardShortcuts.Name {
    static let pushToTalk = Self("pushToTalk", default: .init(.space, modifiers: [.option]))
    static let handsFree  = Self("handsFree",  default: .init(.o, modifiers: [.control, .option, .shift]))
    static let toggleMode = Self("toggleMode", default: .init(.m, modifiers: [.command, .shift]))
}

@MainActor
final class HotkeyManager {
    static let shared = HotkeyManager()
    private var installed = false
    private let fn = FnKeyMonitor()
    // Carbon can drop the push-to-talk key-up (e.g. Secure Event Input
    // turned on mid-capture), which left the capture open forever.
    private let pushToTalkWatchdog = KeyReleaseWatchdog(name: "push-to-talk shortcut") {
        guard let key = KeyboardShortcuts.getShortcut(for: .pushToTalk)?.carbonKeyCode else { return false }
        return KeyReleaseWatchdog.keyIsDown(key)
    }

    func install(controller: TurnController, state: AppState) {
        guard !installed else { return }
        installed = true

        // Push-to-talk: press = start capture, release = commit.
        KeyboardShortcuts.onKeyDown(for: .pushToTalk) { [weak self, weak controller] in
            controller?.startPushToTalk()
            self?.pushToTalkWatchdog.arm { [weak controller] in controller?.endPushToTalk() }
        }
        KeyboardShortcuts.onKeyUp(for: .pushToTalk) { [weak self, weak controller] in
            self?.pushToTalkWatchdog.disarm()
            controller?.endPushToTalk()
        }

        // Hands-free: press once to start, press again to stop/commit.
        KeyboardShortcuts.onKeyDown(for: .handsFree) { [weak controller] in
            controller?.toggleHandsFree()
        }

        // Mode toggle: flip Transcribe ⇄ Echo anywhere, any time.
        // Call onModeChanged BEFORE setMode so it can inspect the
        // current pill state (e.g. .listening) before setMode overwrites
        // it with the .modeSwitched toast.
        KeyboardShortcuts.onKeyDown(for: .toggleMode) { [weak state, weak controller] in
            guard let state, let controller else { return }
            let next = state.mode.toggled()
            controller.onModeChanged(next)
            state.setMode(next)
        }

        // Fn key push-to-talk (modifier — not bindable through the
        // regular shortcut API). Fires the same controller callbacks.
        if state.useFnKey {
            fn.install(
                onDown: { [weak controller] in controller?.startPushToTalk() },
                onUp:   { [weak controller] in controller?.endPushToTalk() },
                onSpacePress: { [weak controller] in controller?.toggleFnBrainstorming() }
            )
        }
    }

    func setFnKeyEnabled(_ enabled: Bool, controller: TurnController) {
        if enabled {
            fn.install(
                onDown: { [weak controller] in controller?.startPushToTalk() },
                onUp:   { [weak controller] in controller?.endPushToTalk() },
                onSpacePress: { [weak controller] in controller?.toggleFnBrainstorming() }
            )
        } else {
            fn.uninstall()
        }
    }
}
