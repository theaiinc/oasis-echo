import Foundation

/// When a call plays through speakers, the mic re-hears the remote side and
/// the meeting transcript gets every remote line twice: once from the
/// system-audio channel ("Others") and once, degraded, from the mic ("You").
/// This decides whether a mic segment is such an echo of remote speech.
enum MeetingEchoFilter {
    /// Seconds either side of a remote segment within which a mic segment
    /// may be its echo. Generous because both channels segment and
    /// transcribe independently.
    static let windowSec = 20

    /// Share of the mic segment's words that must appear in nearby remote
    /// speech for it to count as an echo.
    static let overlapThreshold = 0.6

    static func isEcho(mic: String, remote: [String]) -> Bool {
        let micTokens = tokens(mic)
        guard !micTokens.isEmpty else { return false }
        var pool: [String: Int] = [:]
        for text in remote {
            for t in tokens(text) { pool[t, default: 0] += 1 }
        }
        guard !pool.isEmpty else { return false }
        // Very short mic lines ("yeah", "okay sure") are common genuine
        // replies; only drop them when a remote segment was exactly those
        // words.
        if micTokens.count < 3 {
            return remote.contains { tokens($0) == micTokens }
        }
        var matched = 0
        for t in micTokens {
            if let n = pool[t], n > 0 {
                matched += 1
                pool[t] = n - 1
            }
        }
        return Double(matched) / Double(micTokens.count) >= overlapThreshold
    }

    static func tokens(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }
}
