import AppKit
import Foundation
import os.log

// Push-to-talk ends ONLY on a key-up event. If that event never arrives
// — another app enables Secure Event Input (browsers/call apps do this
// for password fields), the CGEvent tap gets disabled at the wrong
// moment, or Carbon drops the hotkey release — the capture stays open
// forever: the orb keeps its red recording dot and nothing recovers it.
//
// While a push-to-talk key is held, this polls the HID key state. Once
// the key has been seen physically down and then reads up on two polls
// in a row, it synthesizes the missed release.
//
// Safety: it only fires after it has observed the key held at least
// once, so a machine where the HID state never reports the key (e.g.
// Fn on some keyboards) just leaves the watchdog inert instead of
// cutting every capture short.
@MainActor
final class KeyReleaseWatchdog {
    private let log = Logger(subsystem: "ai.oasis.echo.mac", category: "hotkey-watchdog")
    private let name: String
    private let isPhysicallyDown: () -> Bool
    private var timer: Timer?
    private var seenDown = false
    private var upPolls = 0
    private var onMissedRelease: (@MainActor () -> Void)?

    init(name: String, isPhysicallyDown: @escaping () -> Bool) {
        self.name = name
        self.isPhysicallyDown = isPhysicallyDown
    }

    func arm(onMissedRelease: @escaping @MainActor () -> Void) {
        disarm()
        self.onMissedRelease = onMissedRelease
        seenDown = isPhysicallyDown()
        upPolls = 0
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.poll() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func disarm() {
        timer?.invalidate()
        timer = nil
        onMissedRelease = nil
    }

    private func poll() {
        guard timer != nil else { return }
        if isPhysicallyDown() {
            seenDown = true
            upPolls = 0
            return
        }
        guard seenDown else { return }
        upPolls += 1
        guard upPolls >= 2 else { return }
        let fire = onMissedRelease
        disarm()
        log.warning("\(self.name, privacy: .public) release missed; synthesizing key-up")
        fire?()
    }

    // MARK: - HID state helpers

    static func fnIsDown() -> Bool {
        CGEventSource.flagsState(.hidSystemState).contains(.maskSecondaryFn)
    }

    static func keyIsDown(_ keyCode: Int) -> Bool {
        CGEventSource.keyState(.hidSystemState, key: CGKeyCode(keyCode))
    }
}
