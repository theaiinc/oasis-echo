import SwiftUI
import KeyboardShortcuts

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralTab().tabItem { Label("General", systemImage: "gear") }
            ShortcutsTab().tabItem { Label("Shortcuts", systemImage: "keyboard") }
            DictionaryTab().tabItem { Label("Dictionary", systemImage: "character.book.closed") }
            PrivacyTab().tabItem { Label("Privacy", systemImage: "lock") }
        }
        .padding(20)
    }
}

struct GeneralTab: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var controller: TurnController

    var body: some View {
        Form {
            Section("Startup") {
                Toggle(
                    "Open Oasis Echo at login",
                    isOn: Binding(
                        get: { state.launchAtLogin },
                        set: { newValue in
                            state.launchAtLogin = newValue
                            LaunchAtLogin.apply(newValue)
                        }
                    )
                )
                Text("Uses the standard macOS login item for this app. You may need to approve it once under System Settings → General → Login Items & Extensions.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Toggle("Listen for \"Hey Echo\"", isOn: $state.wakeWordEnabled)
                Text("When enabled, the mic stays on and listens for the phrase \"Hey Echo\" to start an Echo session. Uses on-device Apple Speech recognition.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Section("Server") {
                TextField("Oasis Echo URL", text: $state.serverBaseURL)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                HStack {
                    Circle().fill(state.serverReachable ? Color.green : Color.gray).frame(width: 8, height: 8)
                    Text(state.serverReachable ? "Connected" : "Offline")
                    if !state.serverModel.isEmpty {
                        Text("· \(state.serverModel)").foregroundStyle(.secondary)
                    }
                }.font(.caption)
                Toggle("Use Docker (instead of npm)", isOn: $state.useDocker)
                Text(state.useDocker
                    ? "Runs `docker compose up -d` from the repo root. Requires Docker Desktop. The container uses a private 10.89.87.0/24 network that won't conflict with common API endpoints."
                    : "Runs `npm run server` from your oasis-echo checkout. Requires `node` / `npm` on your PATH."
                ).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                TextField("Repository folder (optional)", text: $state.serverRepoRootPath)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                Text("Leave the folder blank if you build OasisEcho.app from this repo (the app walks up from the bundle to find the root).")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Section("Pill") {
                Toggle("Anchor to bottom of screen", isOn: $state.pillAtBottom)
                Toggle("Show mic indicator in menu bar", isOn: $state.showMenuBarLevel)
                Toggle("Auto-paste transcription at cursor", isOn: $state.autoPaste)
                HStack {
                    Button(state.isMoveModeActive ? "Confirm Position" : "Move Indicator Overlay") {
                        state.isMoveModeActive.toggle()
                    }
                    if state.pillUseCustomPosition {
                        Button("Reset to Default Position") {
                            controller.resetPillPosition()
                        }
                    }
                }
                if state.isMoveModeActive {
                    Text("Drag the orb anywhere on screen, then come back here and click Confirm Position.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Section("Meetings") {
                Toggle("Record call audio (other participants)", isOn: $state.meetingCaptureSystemAudio)
                Text(SystemAudioCapture.isSupported
                     ? "Captures what your Mac plays, so people on Zoom, Meet, or Teams are transcribed even with headphones on. macOS asks once for System Audio Recording permission."
                     : "Needs macOS 14.2 or later. Without it only your microphone is recorded.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Toggle("Offer to record when a call starts", isOn: $state.meetingAutoDetect)
                Text("Shows the \"Recording a meeting?\" prompt when Zoom, Teams, a browser, or another call app starts using the microphone.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Section("Focus") {
                Toggle("Pause other media while listening", isOn: $state.pauseOtherMedia)
                Text("Pauses YouTube, Spotify, Apple Music, and any app that responds to the system Play/Pause key when you start dictating. Auto-resumes when the pill returns to idle.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Section("Transcription engine") {
                Picker("Engine", selection: Binding(
                    get: { state.sttEngine },
                    set: { state.sttEngine = $0 }
                )) {
                    ForEach(STTEngineKind.allCases, id: \.self) { kind in
                        Text(kind.label).tag(kind)
                    }
                }
                Text(engineDescription(state.sttEngine))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private func engineDescription(_ kind: STTEngineKind) -> String {
    switch kind {
    case .appleSpeech:
        return "Apple's on-device Speech framework. Fastest to start (no model to load), works without the Oasis server. Weaker accuracy on proper nouns and technical vocabulary."
    case .serverWhisper:
        return "Sends audio to the Oasis Echo server over a local WebSocket. Uses Whisper for much higher accuracy, and the same post-process pipeline as the voice agent. Requires the server to be running."
    }
}

struct ShortcutsTab: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var controller: TurnController

    var body: some View {
        Form {
            Section("Dictation") {
                KeyboardShortcuts.Recorder("Push-to-talk (hold, default ⌥ Space)", name: .pushToTalk)
                KeyboardShortcuts.Recorder("Hands-free (toggle)", name: .handsFree)
                Toggle("Also use Fn / 🌐 key (hold)", isOn: Binding(
                    get: { state.useFnKey },
                    set: { newValue in
                        state.useFnKey = newValue
                        HotkeyManager.shared.setFnKeyEnabled(newValue, controller: controller)
                    }
                ))
                Text("If Fn doesn't trigger anything, open System Settings → Keyboard → \"Press 🌐 key to…\" and set it to \"Do Nothing\" so macOS stops intercepting it.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text("Brainstorming: while holding Fn, press Space once to keep recording after releasing Fn; press Fn+Space again to commit.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Section("Modes") {
                KeyboardShortcuts.Recorder("Switch mode", name: .toggleMode)
            }
            Text("Hold push-to-talk to dictate; release to commit. Press Switch mode to flip between Transcribe and Echo.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct DictionaryTab: View {
    @EnvironmentObject var controller: TurnController
    @State private var original: String = ""
    @State private var corrected: String = ""
    @State private var message: String = ""

    @State private var wordRules: [(wrong: String, right: String)] = []
    @State private var phrases: [String] = []
    @State private var loading = true
    @State private var loadError: String?

    var body: some View {
        Form {
            Section("Teach a correction") {
                TextField("Heard as (e.g. popeye place)", text: $original)
                    .textFieldStyle(.roundedBorder)
                TextField("Should be (e.g. Poppy Place)", text: $corrected)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Button("Save") {
                        let o = original.trimmingCharacters(in: .whitespaces)
                        let c = corrected.trimmingCharacters(in: .whitespaces)
                        guard !o.isEmpty, !c.isEmpty else { return }
                        Task {
                            do {
                                try await controller.teachCorrection(original: o, corrected: c)
                                await MainActor.run {
                                    message = "Saved — post-process pipeline updated."
                                    original = ""; corrected = ""
                                }
                                await load()
                            } catch {
                                await MainActor.run { message = "Failed: \(error.localizedDescription)" }
                            }
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    if !message.isEmpty { Text(message).foregroundStyle(.secondary).font(.caption) }
                }
            }

            Section {
                HStack {
                    Text("Learned corrections").font(.headline)
                    Spacer()
                    Button {
                        Task { await load() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .help("Refresh")
                }
                if loading {
                    HStack { Spacer(); ProgressView().controlSize(.small); Spacer() }
                } else if let err = loadError {
                    Text("Couldn't load: \(err)").font(.caption).foregroundStyle(.secondary)
                } else if wordRules.isEmpty && phrases.isEmpty {
                    Text("Nothing learned yet. Corrections you accept — from the review bubble, the auto-detected edit, or the form above — show up here.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    if !wordRules.isEmpty {
                        Text("Word / phrase rules").font(.caption).foregroundStyle(.secondary)
                        ForEach(wordRules, id: \.wrong) { rule in
                            HStack {
                                Text(rule.wrong).strikethrough().foregroundStyle(.secondary)
                                Image(systemName: "arrow.right").font(.caption2).foregroundStyle(.tertiary)
                                Text(rule.right)
                                Spacer()
                                Button {
                                    Task { await remove(.word, rule.wrong) }
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                    if !phrases.isEmpty {
                        Text("Whole-sentence phrase matches").font(.caption).foregroundStyle(.secondary)
                        ForEach(phrases, id: \.self) { phrase in
                            HStack {
                                Text(phrase).lineLimit(2)
                                Spacer()
                                Button {
                                    Task { await remove(.phrase, phrase) }
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                }
            }

            Section {
                Text("Corrections are stored server-side and feed the same STT post-process pipeline used by the voice agent. New rules apply to the next utterance.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .task { await load() }
    }

    private func load() async {
        loading = true
        loadError = nil
        do {
            let resp = try await controller.listCorrections()
            await MainActor.run {
                wordRules = resp.wordRules
                    .map { (wrong: $0.key, right: $0.value) }
                    .sorted { $0.wrong < $1.wrong }
                phrases = resp.phrases.sorted()
                loading = false
            }
        } catch {
            await MainActor.run {
                loadError = error.localizedDescription
                loading = false
            }
        }
    }

    private func remove(_ kind: CorrectionKind, _ value: String) async {
        do {
            try await controller.deleteCorrection(type: kind, value: value)
            await load()
        } catch {
            await MainActor.run { message = "Couldn't remove: \(error.localizedDescription)" }
        }
    }
}

struct PrivacyTab: View {
    var body: some View {
        Form {
            Section("On-device") {
                Label("Speech-to-text runs locally via Apple Speech.", systemImage: "mic")
                Label("Audio never leaves your Mac.", systemImage: "lock.shield")
            }
            Section("Server") {
                Label("Text (post-STT) is sent to your Oasis Echo server for dictionary post-processing.", systemImage: "server.rack")
                Label("Echo mode forwards text to the configured reasoner (Anthropic / OpenAI / Ollama).", systemImage: "brain")
            }
        }
    }
}
