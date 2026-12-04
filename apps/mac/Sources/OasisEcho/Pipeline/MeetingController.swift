import Foundation
import AVFoundation
import Combine
import SwiftUI

// Continuous-capture state machine for meeting recording. Independent of
// TurnController (which is hotkey-driven push-to-talk). Owns its own
// MicCapture (and, when enabled, a SystemAudioCapture for the call's
// audio) so a meeting can run end-to-end without interfering with normal
// Echo/Transcribe turns.
//
// Lifecycle:
//   .idle ── start() ──▶ .recording ── stop() ──▶ .generating ──▶ .completed | .failed
//   reset() returns to .idle for the next meeting.
//
// Each channel ("You" = mic, "Others" = call audio) is cut into
// utterances at pauses by a SpeechSegmenter and every utterance is
// transcribed on its own via POST /stt/clip. That keeps meetings off the
// server's single rolling /audio buffer (which a dictation hotkey would
// otherwise reset mid-meeting) and yields timestamped segments as the
// meeting goes. The user can edit freeform `userNotes` in parallel; both
// are sent to /meeting/notes on stop.

@MainActor
final class MeetingController: ObservableObject {
    private struct LocalDraft: Codable {
        let startedAt: Int64
        let durationSec: Int
        let transcript: [MeetingSegment]
        let userNotes: String
    }

    private static let draftKey = "oasis.meeting.currentDraft"

    enum CallAudioStatus: Equatable {
        case off
        case unsupported
        /// Tap running, no speech heard from it yet. Stays here if System
        /// Audio Recording permission was denied (the tap then yields
        /// silence), so the UI hints at that.
        case listening
        case heard
        case failed(String)
    }

    static let micSpeaker = "You"
    static let callSpeaker = "Others"
    /// Mic label when there's no call channel: the mic may be hearing
    /// everyone, so don't claim it's only the user.
    static let soloSpeaker = "Speaker"

    enum State: Equatable {
        case idle
        case recording
        case generating
        case completed
        case failed(String)
    }

    @Published var state: State = .idle
    @Published var transcript: [MeetingSegment] = []
    @Published var userNotes: String = ""
    @Published var elapsedSec: Int = 0
    @Published var callAudio: CallAudioStatus = .off
    /// Audio on disk for the meeting being shown (completed/history view).
    @Published private(set) var recoverableRecordings: [MeetingRecovery.Recording] = []
    /// Queued/finished re-transcribe and regenerate-notes jobs, oldest
    /// first. Runs one at a time in the background, independent of which
    /// meeting (if any) the window is showing.
    @Published private(set) var recoveryJobs: [RecoveryJob] = []
    private var recoveryWorker: Task<Void, Never>?
    private var runningJob: (id: Int64, task: Task<Void, Never>)?
    @Published var generatedNotes: String = ""
    @Published var generatedMeetingId: String = ""
    @Published var lastError: String = ""

    private let appState: AppState
    private var client: OasisClient
    private let mic = MicCapture()
    private let audioRecorder = MeetingAudioRecorder()
    private let systemAudio = SystemAudioCapture()
    private let callRecorder = MeetingAudioRecorder()
    private var micChannel: MeetingChannel?
    private var callChannel: MeetingChannel?
    private struct PendingClip {
        let pcm: Data
        let speaker: String
        let elapsedSec: Int
    }
    /// Clips go to the server one at a time: it transcribes them serially
    /// anyway, and firing them all at once made queued clips hit their
    /// client timeout while still waiting, retry, and pile more work onto
    /// an already backed-up bridge.
    private var clipQueue: [PendingClip] = []
    private var clipWorker: Task<Void, Never>?
    /// Segments still to be transcribed (queued + in flight).
    @Published private(set) var pendingClipCount = 0
    /// True from start() until stop() finishes draining, so segments that
    /// land while "Finishing transcription…" still make the transcript.
    private var acceptingSegments = false
    /// Upper bound on how long Stop waits for outstanding segments before
    /// generating notes anyway (the CAF recordings keep the audio).
    private static let finishTimeoutSec: TimeInterval = 60
    private var currentAudioURL: URL?
    private var currentCallAudioURL: URL?
    private var startedAtMs: Int64 = 0
    private var timer: Timer?

    var isRecording: Bool {
        if case .recording = state { return true }
        return false
    }

    /// Notes are the server's fallback text or leaked model-error output
    /// (real notes always contain markdown headings), or there's nothing to
    /// summarize.
    var notesNeedRecovery: Bool {
        transcript.isEmpty
            || generatedNotes.hasPrefix("## Notes generation failed")
            || !generatedNotes.contains("##")
    }

    var hasDraft: Bool {
        !transcript.isEmpty || !userNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    init(state: AppState) {
        self.appState = state
        let url = URL(string: state.serverBaseURL) ?? URL(string: "http://127.0.0.1:3000")!
        self.client = OasisClient(baseURL: url)
        restoreDraft()
    }

    // MARK: - Public API

    /// Begin continuous capture. Safe to call only when .idle. Resets all
    /// previous-meeting state.
    func start() {
        start(resuming: false)
    }

    /// Stop capture and request notes generation. Transitions through
    /// .generating before settling on .completed or .failed.
    func stop() async {
        guard isRecording else { return }
        timer?.invalidate(); timer = nil
        stopCapture()
        // Speech still open when the user hit Stop becomes a final segment,
        // then wait for every in-flight clip so nothing said last is lost.
        for channel in [micChannel, callChannel].compactMap({ $0 }) {
            channel.flush()
            drain(channel)
        }
        micChannel = nil
        callChannel = nil

        // Show progress immediately — Stop used to sit on the recording
        // view, apparently frozen, while clips drained.
        state = .generating
        let deadline = Date().addingTimeInterval(Self.finishTimeoutSec)
        while pendingClipCount > 0 && Date() < deadline {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard case .generating = state else { return }
        }
        if pendingClipCount > 0 {
            NSLog("meeting: generating notes with \(pendingClipCount) segment(s) still untranscribed")
            cancelClips()
        }
        acceptingSegments = false
        guard case .generating = state else { return }
        persistDraft()
        await generateNotes()
    }

    /// Re-run notes generation for the current transcript, e.g. after the
    /// model server refused or crashed.
    func retryNotes() async {
        guard case .failed = state, !transcript.isEmpty else { return }
        state = .generating
        await generateNotes()
    }

    private func generateNotes() async {
        do {
            let resp = try await client.generateMeetingNotes(
                transcript: transcript,
                userNotes: userNotes,
                startedAt: startedAtMs
            )
            guard case .generating = state else { return }
            generatedNotes = resp.notes
            generatedMeetingId = resp.id
            recoverableRecordings = MeetingRecovery.recordings(startedAt: startedAtMs)
            clearDraft()
            Task { await client.clearMeetingDraft() }
            state = .completed
        } catch {
            if case .generating = state {
                fail(error.localizedDescription)
            }
        }
    }

    // MARK: - Recovery queue

    struct RecoveryJob: Identifiable, Equatable {
        enum Kind: Equatable {
            /// Transcribe the saved recording again, then regenerate notes.
            case retranscribe
            /// Summarize the already-saved transcript again.
            case regenerateNotes
        }
        enum Status: Equatable {
            case queued
            case running(String)
            case done
            case failed(String)
        }
        /// The meeting's startedAt — also what its id and audio files key on.
        let id: Int64
        let kind: Kind
        var status: Status

        var isActive: Bool {
            switch status {
            case .queued, .running: return true
            case .done, .failed: return false
            }
        }
    }

    func recoveryJob(for startedAt: Int64) -> RecoveryJob? {
        recoveryJobs.last { $0.id == startedAt }
    }

    /// Status line for the meeting on screen, nil when nothing is pending.
    var recoveryProgress: String? {
        guard let job = recoveryJob(for: startedAtMs) else { return nil }
        switch job.status {
        case .queued:
            let ahead = recoveryJobs.prefix { $0.id != job.id }.filter(\.isActive).count
            return ahead == 0 ? "Queued…" : "Queued — \(ahead) ahead"
        case .running(let text):
            return text
        case .done, .failed:
            return nil
        }
    }

    var recoveryError: String? {
        if case .failed(let message) = recoveryJob(for: startedAtMs)?.status { return message }
        return nil
    }

    /// Queue a re-transcription of the meeting on screen.
    func recoverFromAudio() {
        enqueueRecovery(startedAt: startedAtMs, kind: .retranscribe)
    }

    /// Queue a notes regeneration for the meeting on screen.
    func regenerateNotes() {
        enqueueRecovery(startedAt: startedAtMs, kind: .regenerateNotes)
    }

    /// Queue work for any meeting by its startedAt (History uses this
    /// without opening the meeting). Ignored if that meeting already has a
    /// job queued or running.
    func enqueueRecovery(startedAt: Int64, kind: RecoveryJob.Kind) {
        guard startedAt > 0, recoveryJob(for: startedAt)?.isActive != true else { return }
        recoveryJobs.removeAll { $0.id == startedAt }
        recoveryJobs.append(RecoveryJob(id: startedAt, kind: kind, status: .queued))
        startRecoveryWorker()
    }

    func cancelRecovery(startedAt: Int64? = nil) {
        let id = startedAt ?? startedAtMs
        if runningJob?.id == id {
            runningJob?.task.cancel()
        }
        recoveryJobs.removeAll { $0.id == id && $0.isActive }
    }

    private func startRecoveryWorker() {
        guard recoveryWorker == nil else { return }
        recoveryWorker = Task { [weak self] in
            while let self, let job = self.recoveryJobs.first(where: { $0.status == .queued }) {
                let task = Task { await self.runRecoveryJob(job) }
                self.runningJob = (job.id, task)
                await task.value
                self.runningJob = nil
            }
            self?.recoveryWorker = nil
        }
    }

    private func setJobStatus(_ id: Int64, _ status: RecoveryJob.Status) {
        guard let index = recoveryJobs.lastIndex(where: { $0.id == id }) else { return }
        // A cancelled job was removed from the list; don't resurrect it.
        if !recoveryJobs[index].isActive, case .running = status { return }
        recoveryJobs[index].status = status
    }

    private enum RecoveryError: LocalizedError {
        case noSpeech, noRecording, noTranscript
        case transcriptionFailed(String)
        var errorDescription: String? {
            switch self {
            case .transcriptionFailed(let reason):
                return "Transcription failed — is the Oasis server's speech-to-text running? (\(reason))"
            case .noSpeech: return "No speech was found in the recording."
            case .noRecording: return "No recording was kept for this meeting."
            case .noTranscript: return "This meeting has no transcript to summarize."
            }
        }
    }

    /// Rebuild (or reuse) the transcript, generate notes — which saves the
    /// meeting server-side under its startedAt-derived id — and, if the
    /// window is showing that meeting, swap the results in. Failures leave
    /// the saved meeting untouched and never go through fail(), which
    /// would turn a history item into a resumable draft.
    private func runRecoveryJob(_ job: RecoveryJob) async {
        let id = job.id
        setJobStatus(id, .running("Starting…"))
        do {
            let (existingTranscript, notes) = await savedMeetingContent(startedAt: id)
            let segments: [MeetingSegment]
            switch job.kind {
            case .regenerateNotes:
                guard !existingTranscript.isEmpty else { throw RecoveryError.noTranscript }
                segments = existingTranscript
            case .retranscribe:
                segments = try await retranscribe(startedAt: id)
            }
            try Task.checkCancellation()
            setJobStatus(id, .running("Generating notes…"))
            let resp = try await client.generateMeetingNotes(
                transcript: segments,
                userNotes: notes,
                startedAt: id
            )
            try Task.checkCancellation()
            applyRecovered(startedAt: id, segments: segments, notes: resp.notes, meetingId: resp.id)
            setJobStatus(id, .done)
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled { setJobStatus(id, .failed(error.localizedDescription)) }
        }
    }

    /// Transcript and user notes to carry over: from the window if it's
    /// showing this meeting (it may not be saved yet), else from the server,
    /// else nothing (an unsaved recording).
    private func savedMeetingContent(startedAt: Int64) async -> ([MeetingSegment], String) {
        if startedAt == startedAtMs {
            switch state {
            case .completed, .failed: return (transcript, userNotes)
            default: break
            }
        }
        let id = "m-" + String(startedAt, radix: 36)
        if let detail = try? await client.getMeeting(id: id) {
            return (detail.transcript, detail.userNotes)
        }
        return ([], "")
    }

    private func retranscribe(startedAt id: Int64) async throws -> [MeetingSegment] {
        let recordings = MeetingRecovery.recordings(startedAt: id)
        guard !recordings.isEmpty else { throw RecoveryError.noRecording }
        setJobStatus(id, .running("Reading audio…"))
        let hasCallAudio = recordings.contains { $0.isCallAudio }
        var work: [(SpeechSegment, MeetingRecovery.Recording)] = []
        for recording in recordings {
            for segment in try await MeetingRecovery.segments(of: recording) {
                work.append((segment, recording))
            }
        }
        var recovered: [MeetingSegment] = []
        var failures = 0
        var lastFailure: Error?
        for (i, (segment, recording)) in work.enumerated() {
            try Task.checkCancellation()
            setJobStatus(id, .running("Transcribing \(i + 1) of \(work.count)…"))
            let pcm = segment.samples.withUnsafeBufferPointer { Data(buffer: $0) }
            let text: String
            do {
                text = try await transcribeClip(pcm).trimmingCharacters(in: .whitespacesAndNewlines)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                failures += 1
                lastFailure = error
                // Nothing has worked yet: the server's STT is down, not
                // the audio silent. Stop instead of grinding through
                // every clip just to report "no speech".
                if recovered.isEmpty, failures >= 3 {
                    throw RecoveryError.transcriptionFailed(error.localizedDescription)
                }
                continue
            }
            guard !text.isEmpty else { continue }
            recovered.append(MeetingSegment(
                elapsedSec: recording.offsetSec + segment.startSample / 16_000,
                speaker: recording.isCallAudio ? Self.callSpeaker
                    : (hasCallAudio ? Self.micSpeaker : Self.soloSpeaker),
                text: text
            ))
        }
        if failures > 0 {
            NSLog("meeting retranscribe: \(failures) of \(work.count) clips failed")
        }
        let merged = Self.mergeChannels(recovered)
        guard !merged.isEmpty else {
            if let lastFailure {
                throw RecoveryError.transcriptionFailed(lastFailure.localizedDescription)
            }
            throw RecoveryError.noSpeech
        }
        return merged
    }

    private func applyRecovered(startedAt: Int64, segments: [MeetingSegment], notes: String, meetingId: String) {
        guard startedAtMs == startedAt else { return }
        switch state {
        case .completed:
            break
        case .failed:
            // The server just saved this meeting; its interrupted draft is
            // no longer needed.
            clearDraft()
            Task { await client.clearMeetingDraft() }
            state = .completed
        default:
            return
        }
        transcript = segments
        elapsedSec = max(elapsedSec, segments.last?.elapsedSec ?? 0)
        generatedNotes = notes
        generatedMeetingId = meetingId
    }

    /// Time-orders segments from both channels and drops mic segments that
    /// merely re-hear nearby call audio.
    static func mergeChannels(_ segments: [MeetingSegment]) -> [MeetingSegment] {
        let sorted = segments.enumerated()
            .sorted { ($0.element.elapsedSec, $0.offset) < ($1.element.elapsedSec, $1.offset) }
            .map(\.element)
        let remote = sorted.filter { $0.speaker == callSpeaker }
        guard !remote.isEmpty else { return sorted }
        return sorted.filter { seg in
            guard seg.speaker == micSpeaker else { return true }
            let nearby = remote
                .filter { abs($0.elapsedSec - seg.elapsedSec) <= MeetingEchoFilter.windowSec }
                .map(\.text)
            return !MeetingEchoFilter.isEcho(mic: seg.text, remote: nearby)
        }
    }

    /// Stop capturing but keep everything: the draft stays resumable and
    /// the recordings stay on disk. For app quit and switching to a history
    /// item — only an explicit Discard (`cancel()`) may delete a meeting.
    func suspend() {
        guard isRecording || state == .generating else { return }
        timer?.invalidate(); timer = nil
        stopCapture()
        cancelClips()
        acceptingSegments = false
        currentAudioURL = nil
        currentCallAudioURL = nil
        persistDraft()
        state = .idle
    }

    /// Discard the current meeting's transcript and draft (the user's
    /// explicit Discard). The recordings are deliberately kept: the app
    /// never deletes audio — a quit-path cancel() used to, and lost two
    /// meetings — so a discarded meeting stays recoverable from History's
    /// "Unsaved recordings".
    func cancel() {
        timer?.invalidate(); timer = nil
        stopCapture()
        cancelClips()
        currentAudioURL = nil
        currentCallAudioURL = nil
        reset()
    }

    /// Return to .idle so the next start() begins a fresh meeting.
    func reset() {
        recoverableRecordings = []
        acceptingSegments = false
        state = .idle
        transcript = []
        userNotes = ""
        elapsedSec = 0
        callAudio = .off
        generatedNotes = ""
        generatedMeetingId = ""
        lastError = ""
        clearDraft()
    }

    /// Replace controller state with a previously-saved meeting (loaded
    /// from /meeting/:id). Puts the controller in .completed so the
    /// notes window renders the saved markdown.
    func loadCompleted(detail: MeetingDetail) {
        suspend()
        recoverableRecordings = MeetingRecovery.recordings(startedAt: detail.startedAt)
        startedAtMs = detail.startedAt
        transcript = detail.transcript
        userNotes = detail.userNotes
        elapsedSec = detail.durationSec
        generatedNotes = detail.notes
        generatedMeetingId = detail.id
        state = .completed
    }

    // MARK: - Internals

    private func transcribe(_ segment: SpeechSegment, on channel: MeetingChannel) {
        clipQueue.append(PendingClip(
            pcm: segment.samples.withUnsafeBufferPointer { Data(buffer: $0) },
            speaker: channel.speaker,
            elapsedSec: channel.offsetSec + segment.startSample / channel.sampleRate
        ))
        pendingClipCount += 1
        guard clipWorker == nil else { return }
        clipWorker = Task { [weak self] in
            while let self, !Task.isCancelled, !self.clipQueue.isEmpty {
                let clip = self.clipQueue.removeFirst()
                if let text = try? await self.transcribeClip(clip.pcm) {
                    self.acceptSegment(text, speaker: clip.speaker, elapsedSec: clip.elapsedSec)
                }
                if !Task.isCancelled { self.pendingClipCount = max(0, self.pendingClipCount - 1) }
            }
            // A cancelled worker was already detached by cancelClips(); don't
            // clear a newer worker's slot.
            if !Task.isCancelled { self?.clipWorker = nil }
        }
    }

    /// One retry covers a server restart mid-meeting; the CAF recordings
    /// are the backstop beyond that.
    /// Throws the last error so callers can tell a failed transcription
    /// from a clip that genuinely had no words.
    private func transcribeClip(_ pcm: Data) async throws -> String {
        var lastError: Error = CancellationError()
        for attempt in 0..<2 {
            do {
                return try await client.transcribeClip(pcm)
            } catch {
                try Task.checkCancellation()
                lastError = error
                NSLog("meeting clip transcription failed (attempt \(attempt + 1)): \(error.localizedDescription)")
                if attempt == 0 { try? await Task.sleep(nanoseconds: 2_000_000_000) }
            }
        }
        throw lastError
    }

    private func acceptSegment(_ text: String, speaker: String, elapsedSec elapsed: Int) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, acceptingSegments else { return }

        func nearbyRemote(_ at: Int) -> [String] {
            transcript
                .filter { $0.speaker == Self.callSpeaker && abs($0.elapsedSec - at) <= MeetingEchoFilter.windowSec }
                .map(\.text)
        }
        var updated = transcript
        if speaker == Self.micSpeaker {
            if MeetingEchoFilter.isEcho(mic: trimmed, remote: nearbyRemote(elapsed)) {
                NSLog("meeting: dropped mic segment echoing call audio")
                return
            }
        } else if speaker == Self.callSpeaker {
            if case .listening = callAudio { callAudio = .heard }
            // The call channel can transcribe after the mic's echo of it
            // already landed; retract those mic segments now.
            let remote = nearbyRemote(elapsed) + [trimmed]
            updated.removeAll {
                $0.speaker == Self.micSpeaker
                    && abs($0.elapsedSec - elapsed) <= MeetingEchoFilter.windowSec
                    && MeetingEchoFilter.isEcho(mic: $0.text, remote: remote)
            }
        }
        // Channels transcribe concurrently, so keep the transcript in time
        // order rather than arrival order.
        let segment = MeetingSegment(elapsedSec: elapsed, speaker: speaker, text: trimmed)
        let index = updated.firstIndex { $0.elapsedSec > elapsed } ?? updated.endIndex
        updated.insert(segment, at: index)
        transcript = updated
        persistDraft()
    }

    private func stopCapture() {
        mic.stop()
        systemAudio.stop()
        audioRecorder.stop()
        callRecorder.stop()
    }

    private func cancelClips() {
        clipWorker?.cancel()
        clipWorker = nil
        clipQueue.removeAll()
        pendingClipCount = 0
        micChannel = nil
        callChannel = nil
    }

    private func elapsedSecAt(now: Int64) -> Int {
        Int((now - startedAtMs) / 1000)
    }

    private func fail(_ msg: String) {
        timer?.invalidate(); timer = nil
        stopCapture()
        cancelClips()
        acceptingSegments = false
        recoverableRecordings = MeetingRecovery.recordings(startedAt: startedAtMs)
        lastError = msg
        state = .failed(msg)
        persistDraft()
    }

    /// Resume an interrupted meeting without starting a second microphone
    /// session. The draft is kept local so this also works while the server is
    /// restarting or unavailable.
    func resumeDraft() {
        guard case .idle = state, hasDraft else { return }
        state = .idle
        start(resuming: true)
    }

    func saveCurrentDraft() {
        persistDraft()
    }

    private func start(resuming: Bool = false) {
        guard case .idle = state else { return }
        if !resuming {
            startedAtMs = Self.nowMs()
            transcript = []
            userNotes = ""
            elapsedSec = 0
            generatedNotes = ""
            generatedMeetingId = ""
            lastError = ""
        } else {
            elapsedSec = max(elapsedSec, elapsedSecAt(now: Self.nowMs()))
        }
        state = .recording
        acceptingSegments = true
        persistDraft()

        let url = URL(string: appState.serverBaseURL) ?? URL(string: "http://127.0.0.1:3000")!
        Task { await client.updateBase(url) }
        let offsetSec = elapsedSecAt(now: Self.nowMs())
        let wantsCallAudio = appState.meetingCaptureSystemAudio
        do {
            let audioURL = Self.audioURL(startedAt: startedAtMs, resuming: resuming)

            if wantsCallAudio {
                startCallAudio(offsetSec: offsetSec, micURL: audioURL)
            } else {
                callAudio = .off
            }
            let micChannel = makeChannel(
                speaker: callChannel != nil ? Self.micSpeaker : Self.soloSpeaker,
                minThreshold: 0.01,
                offsetSec: offsetSec
            )
            self.micChannel = micChannel
            let recorder = audioRecorder
            try mic.start(
                onBuffer: { buf in
                    recorder.append(buf)
                    micChannel.append(buf)
                },
                onLevel: { _ in }
            )
            // Open the file only now: mic.format is the tap's real format,
            // which can differ from the node's cached one after a device
            // change. Buffers that land first are dropped (file not open).
            try audioRecorder.start(url: audioURL, format: mic.format)
            currentAudioURL = audioURL
            timer?.invalidate()
            let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self = self, self.isRecording else { return }
                    self.elapsedSec = self.elapsedSecAt(now: Self.nowMs())
                }
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        } catch {
            fail(error.localizedDescription)
        }
    }

    /// Best-effort: a meeting still records the mic if call audio can't
    /// be captured.
    private func startCallAudio(offsetSec: Int, micURL: URL) {
        guard SystemAudioCapture.isSupported else {
            callAudio = .unsupported
            return
        }
        let channel = makeChannel(speaker: Self.callSpeaker, minThreshold: 0.004, offsetSec: offsetSec)
        let recorder = callRecorder
        do {
            try systemAudio.start { buf in
                recorder.append(buf)
                channel.append(buf)
            }
            callChannel = channel
            callAudio = .listening
            watchCallAudio(channel, restartsLeft: 1)
            if let format = systemAudio.format {
                let callURL = micURL.deletingPathExtension().appendingPathExtension("call.caf")
                try? callRecorder.start(url: callURL, format: format)
                currentCallAudioURL = callURL
            }
        } catch {
            NSLog("meeting call audio unavailable: \(error.localizedDescription)")
            callAudio = .failed(error.localizedDescription)
        }
    }

    /// A tap created while macOS is still showing the System Audio Recording
    /// prompt (i.e. the very first meeting) can stay dead for the whole
    /// session, and nothing reports an error. If no buffers arrive, rebuild
    /// the tap once, then tell the user instead of silently recording
    /// nothing. (A denied grant delivers silent buffers, which the
    /// .listening hint covers.)
    private func watchCallAudio(_ channel: MeetingChannel, restartsLeft: Int) {
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard let self, self.isRecording, self.callChannel === channel,
                  channel.buffersReceived == 0 else { return }
            self.systemAudio.stop()
            guard restartsLeft > 0 else {
                NSLog("meeting: call audio tap delivered no buffers; giving up")
                self.callAudio = .failed("no call audio is arriving. Allow Oasis Echo under Privacy & Security › Screen & System Audio Recording, then start a new meeting.")
                self.callChannel = nil
                return
            }
            NSLog("meeting: call audio tap delivered no buffers; restarting it")
            let recorder = self.callRecorder
            do {
                try self.systemAudio.start { buf in
                    recorder.append(buf)
                    channel.append(buf)
                }
                self.watchCallAudio(channel, restartsLeft: restartsLeft - 1)
            } catch {
                self.callAudio = .failed(error.localizedDescription)
                self.callChannel = nil
            }
        }
    }

    private func makeChannel(speaker: String, minThreshold: Float, offsetSec: Int) -> MeetingChannel {
        let channel = MeetingChannel(speaker: speaker, minThreshold: minThreshold, offsetSec: offsetSec)
        channel.onSegmentsReady = { [weak self, weak channel] in
            Task { @MainActor [weak self, weak channel] in
                guard let self, let channel, self.isRecording else { return }
                self.drain(channel)
            }
        }
        return channel
    }

    private func drain(_ channel: MeetingChannel) {
        for segment in channel.takeSegments() { transcribe(segment, on: channel) }
    }

    private func persistDraft() {
        guard startedAtMs > 0 else { return }
        let draft = LocalDraft(
            startedAt: startedAtMs,
            durationSec: elapsedSec,
            transcript: transcript,
            userNotes: userNotes
        )
        if let data = try? JSONEncoder().encode(draft) {
            UserDefaults.standard.set(data, forKey: Self.draftKey)
        }
        let transcript = draft.transcript
        let notes = draft.userNotes
        let startedAt = draft.startedAt
        let duration = draft.durationSec
        Task {
            await client.saveMeetingDraft(
                transcript: transcript,
                userNotes: notes,
                startedAt: startedAt,
                durationSec: duration
            )
        }
    }

    private func restoreDraft() {
        guard let data = UserDefaults.standard.data(forKey: Self.draftKey),
              let draft = try? JSONDecoder().decode(LocalDraft.self, from: data) else { return }
        // Treat the saved duration as the point at which the interrupted
        // capture paused; wall-clock time may span an app/server restart.
        startedAtMs = Self.nowMs() - Int64(max(0, draft.durationSec)) * 1000
        elapsedSec = draft.durationSec
        transcript = draft.transcript
        userNotes = draft.userNotes
    }

    private func clearDraft() {
        UserDefaults.standard.removeObject(forKey: Self.draftKey)
    }

    private static func audioURL(startedAt: Int64, resuming: Bool) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("OasisEcho", isDirectory: true)
            .appendingPathComponent("Meetings", isDirectory: true)
        let suffix = resuming ? "-resume-\(nowMs())" : ""
        return base.appendingPathComponent("meeting-\(startedAt)\(suffix).caf")
    }

    private static func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }
}

/// One meeting audio source: resamples capture buffers to 16 kHz mono and
/// segments them into utterances off the capture thread.
final class MeetingChannel: @unchecked Sendable {
    let speaker: String
    /// Meeting time (seconds) at which this channel's stream began.
    let offsetSec: Int
    var sampleRate: Int { segmenter.sampleRate }
    /// Fired off the main thread when `takeSegments()` has new work.
    var onSegmentsReady: (() -> Void)?

    private let resampler = AudioResampler()
    private let segmenter: SpeechSegmenter
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var ready: [SpeechSegment] = []
    private var bufferCount = 0

    var buffersReceived: Int {
        lock.lock()
        defer { lock.unlock() }
        return bufferCount
    }

    init(speaker: String, minThreshold: Float, offsetSec: Int) {
        self.speaker = speaker
        self.offsetSec = offsetSec
        self.segmenter = SpeechSegmenter(minThreshold: minThreshold)
        self.queue = DispatchQueue(label: "oasis.echo.meeting.\(speaker)")
    }

    /// Call from the capture thread. Converts synchronously because
    /// system-audio buffers wrap Core Audio memory that's only valid for
    /// the duration of the callback.
    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        bufferCount += 1
        lock.unlock()
        guard let data = resampler.convert(buffer) else { return }
        let samples = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        queue.async { [weak self] in
            guard let self else { return }
            let segments = self.segmenter.append(samples)
            guard !segments.isEmpty else { return }
            self.enqueue(segments)
            self.onSegmentsReady?()
        }
    }

    /// Processes all queued audio and closes any open speech, so a
    /// following `takeSegments()` sees everything captured.
    func flush() {
        queue.sync {
            if let last = segmenter.flush() { enqueue([last]) }
        }
    }

    func takeSegments() -> [SpeechSegment] {
        lock.lock()
        defer { lock.unlock() }
        let out = ready
        ready.removeAll()
        return out
    }

    private func enqueue(_ segments: [SpeechSegment]) {
        lock.lock()
        ready.append(contentsOf: segments)
        lock.unlock()
    }
}
