import AppKit
import SwiftUI

// Lists past meetings (GET /meetings). Clicking a row loads the full
// meeting (GET /meeting/:id) into the MeetingController and brings up
// the MeetingWindow in completed-state to render the saved notes.
// Recordings on disk with no saved meeting (e.g. the app quit before notes
// were requested) are listed separately so they can be recovered.

@MainActor
final class MeetingHistoryWindowController {
    private let panel: NSPanel
    private let onSelect: (String) -> Void
    private let appState: AppState

    init(
        state: AppState,
        controller: MeetingController,
        onSelect: @escaping (String) -> Void
    ) {
        self.appState = state
        self.onSelect = onSelect

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 480),
            styleMask: [.titled, .closable, .nonactivatingPanel, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.title = "Past Meetings"
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.isReleasedWhenClosed = false
        panel.minSize = NSSize(width: 320, height: 240)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let view = MeetingHistoryView(
            state: state,
            controller: controller,
            onSelect: { [weak panel] id in
                onSelect(id)
                panel?.orderOut(nil)
            }
        )
        panel.contentView = NSHostingView(rootView: view)
        self.panel = panel
    }

    func show() {
        panel.center()
        panel.orderFrontRegardless()
    }
}

private struct MeetingHistoryView: View {
    @ObservedObject var state: AppState
    @ObservedObject var controller: MeetingController
    let onSelect: (String) -> Void

    @State private var meetings: [MeetingListItem] = []
    /// startedAt of recordings with no saved meeting, newest first.
    @State private var unsavedRecordings: [Int64] = []
    /// startedAt of saved meetings that still have audio on disk.
    @State private var withAudio: Set<Int64> = []
    @State private var loading = true
    @State private var errorMessage: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Past Meetings").font(.headline)
                Spacer()
                if !withAudio.isEmpty || !unsavedRecordings.isEmpty {
                    Button("Re-transcribe all") {
                        for startedAt in unsavedRecordings + meetings.map(\.startedAt).filter(withAudio.contains) {
                            controller.enqueueRecovery(startedAt: startedAt, kind: .retranscribe)
                        }
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .help("Queue every meeting that has a saved recording.")
                }
                Button { load() } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Refresh")
            }
            .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 8)
            Divider()
            if loading {
                Spacer()
                ProgressView().controlSize(.small)
                Spacer()
            } else if let err = errorMessage {
                Spacer()
                VStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text("Couldn't load meetings").font(.subheadline)
                    Text(err).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Button("Retry") { load() }.buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity)
                .padding(20)
                Spacer()
            } else if meetings.isEmpty && unsavedRecordings.isEmpty {
                Spacer()
                VStack(spacing: 6) {
                    Image(systemName: "tray").font(.system(size: 28)).foregroundStyle(.secondary)
                    Text("No past meetings yet").font(.subheadline).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(20)
                Spacer()
            } else {
                List {
                    if !unsavedRecordings.isEmpty {
                        Section("Unsaved recordings") {
                            ForEach(unsavedRecordings, id: \.self) { startedAt in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(formatDate(startedAt)).font(.body)
                                        Text("Audio only — no transcript or notes")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    recoveryControl(startedAt: startedAt, label: "Recover")
                                }
                            }
                        }
                    }
                    ForEach(meetings) { m in
                        HStack {
                        Button {
                            onSelect(m.id)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(formatDate(m.startedAt)).font(.body)
                                HStack(spacing: 6) {
                                    Text("\(formatDuration(m.durationSec)) · \(m.id)")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                    if withAudio.contains(m.startedAt) {
                                        Image(systemName: "waveform")
                                            .font(.caption2)
                                            .foregroundStyle(.blue)
                                            .help("Audio saved")
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if withAudio.contains(m.startedAt) || controller.recoveryJob(for: m.startedAt) != nil {
                            recoveryControl(startedAt: m.startedAt, label: "Re-transcribe")
                        }
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
        .frame(minWidth: 320, minHeight: 240)
        .background(Color(NSColor.windowBackgroundColor))
        .onAppear { load() }
        // A finished job may have turned an unsaved recording into a saved
        // meeting; refresh quietly.
        .onChange(of: controller.recoveryJobs.filter { $0.status == .done }.count) { _ in
            load(showSpinner: false)
        }
    }

    /// Per-row queue control: a button to queue, or the job's live status.
    @ViewBuilder
    private func recoveryControl(startedAt: Int64, label: String) -> some View {
        let queueButton = Button(label) {
            controller.enqueueRecovery(startedAt: startedAt, kind: .retranscribe)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        if let job = controller.recoveryJob(for: startedAt) {
            switch job.status {
            case .queued, .running:
                HStack(spacing: 4) {
                    if case .running(let text) = job.status {
                        ProgressView().controlSize(.mini)
                        Text(text).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    } else {
                        Text("Queued").font(.caption2).foregroundStyle(.secondary)
                    }
                    Button {
                        controller.cancelRecovery(startedAt: startedAt)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Cancel")
                }
            case .done:
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).help("Re-transcribed")
                    queueButton
                }
            case .failed(let message):
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).help(message)
                    queueButton
                }
            }
        } else {
            queueButton
        }
    }

    private func load(showSpinner: Bool = true) {
        if showSpinner { loading = true }
        errorMessage = nil
        Task {
            var lastError: Error?
            if let u = URL(string: state.serverBaseURL) {
                let client = OasisClient(baseURL: u)
                do {
                    let list = try await client.listMeetings()
                    await MainActor.run {
                        meetings = list
                        applyRecordings(list)
                        loading = false
                    }
                    return
                } catch {
                    lastError = error
                }
            }
            // Same fallback as TurnController: stale default URL while server
            // wrote ~/.oasis-echo/listen-port after an ephemeral bind.
            if let d = state.discoveredListenPortURL() {
                let client = OasisClient(baseURL: d)
                do {
                    let list = try await client.listMeetings()
                    await MainActor.run {
                        if d.absoluteString != state.serverBaseURL {
                            state.serverBaseURL = d.absoluteString
                        }
                        meetings = list
                        applyRecordings(list)
                        loading = false
                    }
                    return
                } catch {
                    lastError = error
                }
            }
            await MainActor.run {
                errorMessage = lastError?.localizedDescription ?? "Could not reach the Oasis Echo server."
                loading = false
            }
        }
    }

    private func applyRecordings(_ meetings: [MeetingListItem]) {
        let saved = Set(meetings.map(\.startedAt))
        let onDisk = Set(MeetingRecovery.allRecordings().keys)
        unsavedRecordings = onDisk.subtracting(saved).sorted(by: >)
        withAudio = onDisk.intersection(saved)
    }

    private func formatDate(_ ms: Int64) -> String {
        let d = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f.string(from: d)
    }

    private func formatDuration(_ sec: Int) -> String {
        if sec < 60 { return "\(sec)s" }
        let m = sec / 60, s = sec % 60
        return s == 0 ? "\(m)m" : "\(m)m \(s)s"
    }
}
