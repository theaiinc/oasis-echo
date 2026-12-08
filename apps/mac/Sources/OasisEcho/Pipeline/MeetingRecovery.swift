import AVFoundation
import Foundation

/// Rebuilds a meeting transcript from the CAF recordings MeetingController
/// keeps under ~/Library/Application Support/OasisEcho/Meetings — for
/// meetings whose live transcription or notes failed. Files are named
/// `meeting-<startedAt>[-resume-<ms>][.call].caf`, which is how a saved
/// meeting (keyed by startedAt) finds its audio.
enum MeetingRecovery {
    struct Recording: Equatable {
        let url: URL
        /// "You"/"Speaker" for mic files, "Others" for call audio.
        let isCallAudio: Bool
        /// Meeting time at which this file starts (non-zero for resumes).
        let offsetSec: Int
    }

    /// Smaller files are just a CAF header — nothing was recorded.
    private static let minimumBytes = 16 * 1024

    static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("OasisEcho", isDirectory: true)
            .appendingPathComponent("Meetings", isDirectory: true)
    }

    static func recordings(startedAt: Int64) -> [Recording] {
        allRecordings()[startedAt] ?? []
    }

    /// Every recording on disk that has audio, grouped by meeting start.
    static func allRecordings() -> [Int64: [Recording]] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey]
        )) ?? []
        var out: [Int64: [Recording]] = [:]
        for url in files {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size >= minimumBytes,
                  let parsed = parse(url.lastPathComponent) else { continue }
            out[parsed.startedAt, default: []].append(Recording(
                url: url,
                isCallAudio: parsed.isCallAudio,
                offsetSec: parsed.offsetSec
            ))
        }
        return out.mapValues { $0.sorted { $0.offsetSec < $1.offsetSec } }
    }

    /// `meeting-1787401371291.caf`, `meeting-1787401371291.call.caf`,
    /// `meeting-1787401371291-resume-1787401999000.caf`.
    static func parse(_ name: String) -> (startedAt: Int64, isCallAudio: Bool, offsetSec: Int)? {
        guard name.hasPrefix("meeting-"), name.hasSuffix(".caf") else { return nil }
        var stem = String(name.dropFirst("meeting-".count).dropLast(".caf".count))
        let isCall = stem.hasSuffix(".call")
        if isCall { stem = String(stem.dropLast(".call".count)) }
        let parts = stem.components(separatedBy: "-resume-")
        guard let start = Int64(parts[0]) else { return nil }
        var offset = 0
        if parts.count == 2, let resumedAt = Int64(parts[1]) {
            offset = max(0, Int((resumedAt - start) / 1000))
        }
        return (start, isCall, offset)
    }

    /// Decode and segment a recording off the main thread.
    static func segments(of recording: Recording) async throws -> [SpeechSegment] {
        try await Task.detached(priority: .userInitiated) {
            let file = try AVAudioFile(forReading: recording.url)
            let resampler = AudioResampler()
            let segmenter = SpeechSegmenter(minThreshold: recording.isCallAudio ? 0.004 : 0.01)
            let chunk: AVAudioFrameCount = 16_384
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunk) else {
                return []
            }
            var out: [SpeechSegment] = []
            while file.framePosition < file.length {
                try Task.checkCancellation()
                try file.read(into: buffer, frameCount: chunk)
                if buffer.frameLength == 0 { break }
                guard let data = resampler.convert(buffer) else { continue }
                let samples = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
                out += segmenter.append(samples)
            }
            if let last = segmenter.flush() { out.append(last) }
            return out
        }.value
    }
}
