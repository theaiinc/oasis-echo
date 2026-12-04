import AppKit
import Foundation

/// Notices when a call starts — a meeting app or browser holding the
/// microphone for a few seconds — and fires `onMeetingStarted` once per
/// call. Replaces relying only on TurnController's long-push-to-talk
/// heuristic, which never fires for a Meet/Zoom call you didn't dictate
/// into.
///
/// Uses Core Audio's per-process input state (macOS 14+); a no-op on older
/// systems.
@MainActor
final class MeetingDetector {
    /// Bundle-ID prefixes of apps whose mic use suggests a call. Browsers
    /// are included for web meetings (Meet, Zoom web, Teams web); their
    /// audio often runs in a helper process, hence prefix matching.
    static let meetingAppPrefixes: [(prefix: String, name: String)] = [
        ("us.zoom.", "Zoom"),
        ("com.microsoft.teams", "Microsoft Teams"),
        ("com.cisco.webex", "Webex"),
        ("com.webex.", "Webex"),
        ("com.tinyspeck.slackmacgap", "Slack"),
        ("com.hnc.Discord", "Discord"),
        ("com.apple.FaceTime", "FaceTime"),
        ("com.google.Chrome", "Chrome"),
        ("com.microsoft.edgemac", "Edge"),
        ("company.thebrowser.", "Arc"),
        ("com.brave.Browser", "Brave"),
        ("org.mozilla.firefox", "Firefox"),
        ("com.apple.Safari", "Safari"),
        ("com.apple.WebKit.GPU", "Safari"),
    ]

    static func meetingAppName(bundleID: String) -> String? {
        meetingAppPrefixes.first { bundleID.hasPrefix($0.prefix) }?.name
    }

    var onMeetingStarted: ((String) -> Void)?
    /// Checked on every poll; while it returns false nothing fires and the
    /// current call is treated as already handled.
    var shouldPrompt: () -> Bool = { true }

    private let pollInterval: TimeInterval = 2
    /// Consecutive polls with a meeting app on the mic before prompting
    /// (~4 s), so a quick voice memo or dictation doesn't trigger it.
    private let confirmPolls = 2
    private var timer: Timer?
    private var activePolls = 0
    private var idlePolls = 0
    private var promptedThisCall = false

    func start() {
        guard timer == nil, #available(macOS 14.0, *) else { return }
        let t = Timer(timeInterval: pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.poll() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        activePolls = 0
        idlePolls = 0
        promptedThisCall = false
    }

    private func poll() {
        let app = CoreAudioProcesses.inputUsers()
            .lazy
            .compactMap { Self.meetingAppName(bundleID: $0.bundleID) }
            .first
        guard let app else {
            activePolls = 0
            idlePolls += 1
            // The call is over once the mic has been free for a bit; the
            // next one gets its own prompt.
            if idlePolls >= 3 { promptedThisCall = false }
            return
        }
        idlePolls = 0
        activePolls += 1
        guard !promptedThisCall, activePolls >= confirmPolls else { return }
        promptedThisCall = true
        if shouldPrompt() {
            NSLog("meeting detector: \(app) is using the microphone")
            onMeetingStarted?(app)
        }
    }
}
