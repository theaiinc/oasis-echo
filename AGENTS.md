# Oasis Echo — Agent Guidelines

## Recent implementation notes

- **2026-07-17 — Optional Echo speaker verification**
  - FunASR transcription remains SenseVoice; speaker verification is a separate CAM++/CAMPPlus embedding model (`iic/speech_campplus_sv_zh-cn_16k-common`).
  - The coordinator enrolls a bounded bank of recent Kokoro answer PCM clips and returns an `echoMatchScore` with `stt.final` for R1 command captures.
  - The bridge rejects a whole candidate only for a high-confidence match during the recent assistant playback window; `r1-barge-in-command` remains trusted and bypasses this transcript/speaker filter.
  - Set `R1_SPEAKER_VERIFY_REJECTION=0` for diagnostics-only rollout. Thresholds are `R1_SPEAKER_VERIFY_THRESHOLD` (default `0.78`) and `R1_SPEAKER_VERIFY_HIGH_THRESHOLD` (default `0.88`).

## macOS App Development

### Code signing & TCC (Accessibility / Automation)

- The Mac app is **ad-hoc signed** on every local build (no stable cert).
- Ad-hoc signing changes the `CDHash` each build, which **invalidates Accessibility and Automation TCC grants**.
- After a rebuild, `AXIsProcessTrusted()` returns `false` even if the toggle appears ON in System Settings.
- The fix: `tccutil reset Accessibility` on the terminal, re-launch the app, and re-grant the permission.

### Single instance

- Aha (2026-09-30): after a crash/reboot the Mac came back with FOUR OasisEcho processes — the app plus three copies of a bare debug binary that Terminal.app re-executed when restoring windows that had been running it. They were a stale Aug 24 binary at the legacy `.build/arm64-apple-macosx/debug/OasisEcho` path (SwiftPM now builds to `.build/out/Products/…`; `.build/debug` is a symlink there), so it never picked up fixes. An earlier "fix" only killed a zombie process; nothing prevented duplicates.
- `SingleInstanceLock` now takes an `flock` on `~/Library/Application Support/OasisEcho/instance.lock` at the top of `applicationDidFinishLaunching`; a second instance (bundle or bare binary) exits before touching mic/hotkeys/server. The kernel releases the lock on crash, so it can't go stale.
- Launching the bare binary from a non-Terminal shell SIGABRTs in TCC (no Info.plist usage strings) — test duplicates with `open -n OasisEcho.app`.

### Auto-paste

- Paster.swift tries these paths in order:
  1. **AppleScript** (`osascript` with System Events `keystroke`).
  2. **CGEventPost to `.cghidEventTap`** — only if `AXIsProcessTrusted()`.
  3. **AX insertion** (`AXUIElementSetAttributeValue` on focused element) — final fallback only.
- Direct `CGEventPostToPid` injection was removed after it produced duplicate pastes in Electron targets despite a single `Paster.paste` call and successful API results.
- Do not run another paste strategy after a direct AX insertion attempt; some apps mutate the focused element even when AX reports a non-success result, which can duplicate text if followed by Cmd+V.
- Aha (2026-07-29): keep the paste boundary idempotent too. Duplicate hotkey/STT lifecycle callbacks can invoke `Paster.paste` twice even when `finishCommitted` is intended to guard the turn; suppress an identical successful transcript repeated within one second and log the suppression.
- On macOS 14+, all paths require Accessibility permission. Without it, auto-paste falls back to clipboard-only.
- The permission gate window shows Automation (System Events) instructions, but `keystroke` in System Events also requires Accessibility.

### Audio engine lifecycle (mic-in-use indicator)

- `TurnController` shares ONE `AVAudioEngine` between `mic` (`MicCapture`) and `player` (`AudioPlayer`), with Voice-Processing I/O enabled on both nodes for AEC (`player`'s TTS/backchannel output gets cancelled out of `mic`'s input). `MicCapture(engine:)` with an external engine never calls `engine.start()`/`.stop()` itself — see the comment on `ownsEngine` — that's deliberately left to whoever else uses the engine (`AudioPlayer`). `bootstrap()` starts it once at launch, and nothing stops it again until the app quits (`shutdown()` → `player.stop()`).
- Aha (2026-08-21): first tried making this lazy — start on first `beginCapture()`, release via `player.stop()` once idle, to fix the mic-in-use indicator staying lit for the app's whole lifetime — and it broke recording outright. Initially suspected a stop()→start() restart problem with Voice-Processing I/O; **that diagnosis was wrong**. The real cause, found via Console (`log show --predicate 'subsystem == "ai.oasis.echo.mac"'`, note `log` is shadowed by a zsh builtin — use `/usr/bin/log` or `command log`): Voice-Processing I/O (AUVoiceIO) can fail `kAUInitialize` on the very FIRST ever `engine.start()`, no restart involved, in some audio-device configurations — observed here with an external DisplayPort monitor's audio output and a virtual "Microsoft Teams Audio" device both present alongside the built-in mic/speakers (`system_profiler SPAudioDataType` to inspect). `try? player.prepare()` swallowed that error silently, so the shared engine simply never started: no tap ever produced buffers, no OS mic indicator, "no mic detected" from every capture attempt regardless of hotkey state.
- Fixed with a fallback, not a revert of the lazy-release idea (which was reverted separately and is still parked — see below): `bootstrap()` now retries `player.prepare()` once with `setVoiceProcessingEnabled(false)` on both nodes if the first attempt throws. Verified live: retry log showed `AudioPlayer ready (output=48000.000000 Hz)` immediately after the VPIO failure. Losing AEC on an audio setup where VPIO won't initialize is far better than losing capture entirely.
- The lazy-start/idle-release approach for the mic-in-use indicator is still shelved pending real-hardware verification of repeated start→stop→start cycles specifically WITH Voice-Processing enabled (this session's single failure was a first-start failure, not conclusively a restart failure, so the original suspicion is unconfirmed either way) — or sidestep the restart question by using a separate plain (non-VPIO) engine for capture that stops/starts freely like `MeetingController`'s already does.
- `MeetingController` is unaffected by any of the above — it owns a fully separate `MicCapture()` with its OWN private (non-shared, non-voice-processing) `AVAudioEngine`, and already correctly calls `engine.stop()` on every `stop()`/`cancel()`/`fail()` path (`ownsEngine == true` there).
- If wake word ("Hey Echo") is enabled, `WakeWordDetector` holds its own separate always-on `AVAudioEngine` for VAD — the mic indicator will legitimately stay lit continuously while it's active. That's expected/by-design for an always-listening feature.
- Aha (2026-10-01): a meeting "hung" for 45 min then segfaulted on a button click. Cause: a hotkey capture mid-meeting called `installTap` on the shared engine after its input device had changed (hw 16 kHz, cached node format 48 kHz) → AVAudioEngine raised an **NSException** ("Failed to create tap due to format mismatch"). Swift can't catch those; it unwound through the main actor and wedged Swift concurrency — clip uploads, `/config` heartbeats and draft autosave all stopped while audio threads kept writing CAFs. All taps now go through `MicCapture.installTap(on:block:)`, which uses the `ObjCExceptionCatcher` target (`OEExceptionCatcher.catchException`) and retries once at the hardware sample rate. Never call `installTap` / `AVAudioFile.write` directly without that shim. Diagnose with `~/Library/Logs/DiagnosticReports/OasisEcho-*.ips` + `/usr/bin/log show --predicate 'processID == <pid>'` (look for `HIExceptions FAULT`).
- AppleScript error `1002` = "not allowed to send keystrokes" = no AX permission.

### Permission gate

- `PermissionGateController` shows a modal window with instructions.
- No polling — there's no API to verify Automation permission at runtime.
- The Continue button always works; it just dismisses the gate.

### Fn / Globe key hotkey

- `FnKeyMonitor` owns a `CGEventTap` for `.flagsChanged` because Fn is a modifier and cannot be bound by KeyboardShortcuts.
- macOS can disable event taps mid-session (`tapDisabledByTimeout` / `tapDisabledByUserInput`); re-enable the tap and synthesize a release if Fn was down so push-to-talk state does not get stuck.
- Aha (2026-10-15): after a meeting the orb stayed in `.listening` (red recording dot) forever — push-to-talk ends ONLY on a key-up, and that key-up can be lost (Secure Event Input from a browser/call app, tap disabled mid-press, Carbon dropping the release). `KeyReleaseWatchdog` now polls HID key state while Fn or the push-to-talk shortcut is held and synthesizes the release once the key has been seen down and then reads up twice. It stays inert if HID never reports the key down, so it can't cut captures short.
- Fn still requires Accessibility trust, and System Settings → Keyboard → "Press 🌐 key to" should be "Do Nothing" if macOS consumes the key.
- Fn+Space brainstorming: Fn starts push-to-talk; pressing Space while Fn is held toggles a capture into brainstorming mode, so releasing Fn keeps recording. A second Fn+Space commits the capture. Space key repeats are ignored.
- The Fn event tap must use `.defaultTap` and consume Fn+Space key-down events; `.listenOnly` detects the gesture but leaks Space into the focused chat/editor.

### Wake word ("Hey Echo")

- `WakeWordDetector` uses RMS VAD (threshold 0.018) + one-shot `SFSpeechRecognizer`.
- Captures ~3.0s of audio on VAD trigger.
- Debug logs in Console.app (filter `wakeword`).
- The Node server defaults to `127.0.0.1` for local clients. Set `OASIS_LISTEN_HOST=0.0.0.0` in launchd when LAN devices such as the Phicomm R1 companion must connect to `/audio`.

### Transcript finalization

- Treat STT finals as potentially repeated or overlapping hypotheses; merge idempotently in `TurnController` before paste/echo instead of blindly appending.
- Rolling-buffer STT partials/finals can rewrite earlier words with near-overlap substitutions (not just exact suffix/prefix matches); use `TranscriptAssembler`-style token overlap merging before paste/echo.
- Aha (2026-07-28): the merge rules above apply to SEGMENT engines (Apple Speech). Server STT hypotheses are CUMULATIVE — every partial/final already covers the whole utterance — so `TranscriptAssembler.cumulativeHypotheses` must be set for `ServerSTTEngine`: unrelated re-hearings replace the pending hypothesis (append duplicates the utterance: "Current Re The The enrollment …"), and the server final replaces the assembled text outright. Committing partial fragments and overlap-merging the final back in is what mangled pasted transcripts.
- Server `/audio` messages carry `utteranceId`; the Mac client must ignore partial/final STT messages whose id does not match the active/finishing capture.

## Docker

- Port 9187, subnet 10.89.87.0/24.
- `docker-compose.yml` uses static IP 10.89.87.10.
- `host.docker.internal` for Ollama access.

## Local Model Runtime

- Aha: the live local LLM stack can run from Avalon (`/Users/stevetran/llama-dash`) instead of separate LM Studio/Ollama servers. Current `.env` maps the OpenAI reasoner to `http://localhost:8787/v1` model `google_gemma-4-E4B-it-qat-q4_0-gguf`, the Arch classifier to `katanemo_Arch-Router-1.5B.gguf`, and the SLM/filler Ollama-compatible path to `http://localhost:8787` model `Qwen_Qwen3-4B-GGUF`.
- Aha: Avalon currently serves GGUF through `llama-cli` subprocess calls, not a resident LM Studio server, so router timeouts must be higher than the old hot-model defaults. Use `OASIS_ARCH_TIMEOUT_MS=15000` and `OASIS_SLM_TIMEOUT_MS=20000` for this setup.
- Aha: medium-complexity Oasis turns should prefer Qwen for speed while preserving Gemma for harder reasoning. `OASIS_MEDIUM_REASONER_MODEL=Qwen_Qwen3-4B-GGUF` makes the pipeline pass a per-turn model override for `question_simple` / `factual-lookup` escalations only; complex/tool turns keep `OPENAI_MODEL=google_gemma-4-E4B-it-qat-q4_0-gguf`.
- Aha: Avalon currently exposes `ewinregirgojr_MiniCPM5-1B-Agentic-Tooluse-GGUF`, `google_gemma-4-E4B-it-qat-q4_0-gguf`, `ankk98_dspark-gemma4-12b-block7-Q4_0-GGUF`, `Qwen_Qwen3-4B-GGUF`, and `katanemo_Arch-Router-1.5B.gguf`. For the router's strict JSON/reply call, MiniCPM5-1B is the first smaller replacement to benchmark; Arch-Router remains the fastest option for classification but does not generate JSON replies.
- Aha: for a new local formatting/JSON model, Qwen3.5-2B Instruct in non-thinking mode is a better current target than Qwen3-4B: it is much smaller while retaining stronger instruction/structured-output behavior. Qwen3.5-0.8B is the speed-first fallback; Ministral 3 3B Instruct is the quality-first structured-output alternative.
- Aha (2026-07-28): Avalon's model list drifts between restarts — `Qwen_Qwen3-4B-GGUF` and `google_gemma-4-E4B-it-qat-q4_0-gguf` were replaced by `unsloth_Qwen3.5-4B-GGUF`, `lmstudio-community_gemma-4-E4B-it-GGUF`, and `mradermacher_Qwen3.5-2B-GPT-5.1-HighIQ-INSTRUCT-GGUF`. A stale model name 404s instantly and the STT semantic/formatting stage silently never applies ("always failed to format"). The server now probes `/v1/models` at startup and logs `configured model missing from model server`; check that log line first when formatting or routing degrades.
- Aha (2026-07-28): the STT correction model and timeout are now `OASIS_STT_CORRECT_MODEL` / `OASIS_STT_CORRECT_TIMEOUT_MS` (default: medium-reasoner model, 10s). The old hardcoded 2.5s timeout aborted nearly every correction on Avalon's llama-cli cold starts. Postprocess stage failures surface in `PostProcessResult.errors` and are logged as `stt.postprocess stage failed`.

## Speech Text

- Aha: user-facing model text may contain markdown (`*anime title*`, `**bold**`, bullets, links). Do not pass raw markdown to TTS, because the R1/Kokoro path can literally read punctuation such as `asterisk`. `sanitizeMarkdownForSpeech()` now strips common markdown before `PassthroughTts` and before `Pipeline.streamTts()` calls any backend, while preserving the spoken words.
- Aha: Gemma can emit its hidden reasoning in normal content as `[Start thinking] ... [End thinking]` or markdown-wrapped `**Thought:** ... **Answer:**`, not only OpenAI-style `reasoning_content` or `<think>` tags. The pipeline `ThinkingFilter` now routes those bracketed/markdown thought blocks to `think.token` diagnostics and strips leading `Final Answer:` labels before TTS. Live Gemma smoke for `what is two plus two?` emitted TTS `Two plus two is four.` while the reasoning stayed out of speech.
- Default policy: keep model thinking off unless the user explicitly asks for reasoning. `OpenAIReasoner` now injects a reasoning policy system message that forbids hidden scratchpad output (`Thought`, `Thinking Process`, `[Start thinking]`, etc.) and asks for direct final answers by default. If reasoning is explicitly requested, the model should provide only a concise user-facing rationale, not private chain-of-thought. Live Gemma smoke emitted `Two plus two equals four.` to TTS with no spoken thinking.

## STT Backends

- Aha (2026-07-28): SenseVoice emits internal tags (`<|en|>`, `<|NEUTRAL|>`, …) that can sit directly between words; stripping them with an empty string welds the neighboring words together ("word<|en|>Next" → "wordNext"). `funasr-bridge.py` must replace tags with a space and collapse runs. Also pass `use_itn=True` to `model.generate` or the transcript has no punctuation/casing.

### API startup
- Aha: a Finder-launched app may no longer be adjacent to the checkout; `make-app.sh` embeds the build checkout in `OasisEchoServerRepoRoot`, while `RepoRoot` still validates configured, current-directory, and bundle candidates before spawning the local API.
- Aha: launching through `npm run server` can leave the npm parent alive for minutes before the workspace child starts when invoked from the GUI; the Mac launcher now executes the workspace server entrypoint directly with Node and logs spawn/exit diagnostics.
- Aha (2026-08-01): Finder-launched macOS apps inherit launchd's minimal `PATH` (`/usr/bin:/bin:/usr/sbin:/sbin`), so bare `node` exits with status 127 even when Node works in Terminal. `ServerLaunchCommand` must resolve executable Node paths such as `/opt/homebrew/bin/node` before spawning the API.
- Aha: the macOS app must always probe `/config` during launch and start the local API when it is unavailable; do not gate this recovery path on the legacy `autoStartServer` preference. Docker vs `npm run server` remains selectable.
- Aha: heartbeat recovery must probe `/config` even when `serverReachable` is already true; otherwise an API process can die behind a stale SSE state and never reach `ServerAutoLauncher`.
- Aha: Echo mode initially displays raw STT text, so the Mac client must apply the server's `stt.postprocess` event to the latest user message; otherwise spacing and phonetic corrections are only used for reasoning while malformed text remains visible.
- Aha: applying a postprocess result by mutating `agentMessages[index]` in place can bypass SwiftUI `@Published` notification; replace the whole message array when formatting the latest user transcript.
- Aha: short STT artifacts such as `u`, `ur`, and `r` should trigger semantic correction; the local Ollama-compatible SLM can repair ambiguous transcripts even when the primary dialogue reasoner is OpenAI or Anthropic.
- Aha: Avalon exposes the correction model through OpenAI-compatible `/v1/chat/completions`, not Ollama `/api/generate`; when `OPENAI_BASE_URL` points at Avalon, semantic STT correction must use that protocol or it silently falls back to raw text.
- Aha: transcript corrections must never block dictation; deliver the raw transcript immediately, surface semantic proposals as a bounded non-blocking review queue, and persist only explicitly accepted corrections.
- Aha (2026-08-21): "Accept" on the correction review bubble used to force `phraseOnly: true`, so `CorrectionStore.addCorrection` skipped word-pair extraction entirely — an accepted fix only persisted as a fuzzy match on the WHOLE accepted sentence (`PhraseMatcherStage` compares full-string similarity, not substrings). A misheard name/term corrected once never generalized to a different sentence containing the same word — this is what "vocabulary correction doesn't work" reports were about. `TurnController.acceptCorrectionReview` now omits `phraseOnly`, letting the server's `analyzeDiff` decide (see next entry for how that decision works now).
- Aha (2026-08-21): the correction-review bubble itself almost never appeared for ordinary misheard words. `client.transcribe(_:)` never sends STT confidence (nothing in the Mac client tracks it), so `/transcribe`'s `postprocess.process()` call left `confidence` undefined; `SemanticCorrectionStage.shouldRun` then defaults `ctx.confidence ?? 1` to full confidence and only runs the LLM when text matches a fixed filler-word/duplicate-word regex. A misheard proper noun or technical term ("cubernetes" for "kubernetes") reads as a perfectly ordinary sentence to that regex, so the semantic pass — and the `reviewCandidate` flag that drives the bubble — silently never fired. Verified A/B: identical request against the pre-fix code returned `stagesApplied: [], reviewCandidate: false`; post-fix returns the LLM correction with `reviewCandidate: true`. Fix: `/transcribe` now passes `confidence: 0` unconditionally — it's a fire-and-forget background call that runs after paste already happened, so there's no latency cost to always checking. Do NOT do this for the live `/turn` path (Echo mode) — that one is genuinely latency-sensitive and should keep the confidence gate.
- Aha (2026-08-21): `analyzeDiff` (packages/coordinator/src/postprocess/corrections.ts) used to only extract a word-level rule when original/corrected had the EXACT SAME token count with exactly one mismatch — so any replacement that changes the token count (e.g. "P, N, L" collapsing into "PNL") could never qualify, and fell back to indexing the WHOLE sentence as a phrase, which then essentially never matches anything else verbatim. Rewritten to trim the longest common prefix/suffix (case-insensitive, token-wise) and promote whatever's left in the middle, on EITHER side, as the rule — works regardless of token-count changes. Span capped at 6 words per side (longer = treated as an unrelated rewrite, phrase-only); edge punctuation stripped so the extracted phrase matches cleanly against `RuleStage`'s `\b`-anchored regex (a trailing comma left in place means the boundary check right after it never fires — non-word char followed by non-word char is not a `\b` transition). `CorrectionStore.addCorrection` now also skips adding the whole-sentence phrase when a targeted pair WAS found (no point keeping both — the phrase is strictly worse for generalizing). `POST /correction`'s `addedAsPhrase` response field reports whether the phrase actually landed in the store (`correctionStore.phrases().includes(...)`), not the analyzer's raw recommendation — those diverged once the skip-when-pair-found behavior shipped.
- Aha (2026-08-21): added `PostPasteWatcher` (apps/mac/Sources/OasisEcho/Paste/PostPasteWatcher.swift) — after a Transcribe-mode paste, polls the target app's focused element for edits the user makes themselves and routes a settled diff into the same correction-review bubble, no manual copy/menu action needed. Two real findings from getting this working against Claude Desktop (Electron):
  1. The obvious approach — `AXUIElementCreateSystemWide()` + `kAXFocusedApplicationAttribute` ("who's focused, system-wide?") — consistently failed with AXError -25212 (`kAXErrorNoValue`), apparently because OasisEcho (an accessory app with no windows) had just driven Claude Desktop frontmost via synthetic activation rather than a real user click, and the system's AX-focus tracking didn't resolve from that state. Fix: skip that question entirely — we already know the PID we pasted into, so build its AXUIElement directly via `AXUIElementCreateApplication(targetPID)` and ask IT which of its own elements is focused.
  2. Even asking the app directly still got -25212 at first. Chromium/Electron computes its accessibility tree LAZILY — a caller asking for `kAXFocusedUIElement` before that's happened gets exactly this error, not because nothing is focused but because the tree was never built. Setting `AXManualAccessibility` / `AXEnhancedUserInterface` (both, since different Electron/Chromium versions respond to different ones) to `kCFBooleanTrue` on the app element is the documented way to force activation — and it can take ~2s the first time, so this needs the retry loop (already had one for a different reason) rather than a single attempt.
  - Debugging note: `log` is shadowed by a zsh builtin — use `command log` or `/usr/bin/log`. `log show` (archived query) can lag confusingly after a fresh launch; `log stream` (live) is more reliable when actively testing against a process that just started.

### Whisper (default)
- Uses `@huggingface/transformers` with `Xenova/whisper-base.en` ONNX model.
- Rolling buffer approach: accumulates PCM, re-transcribes the tail periodically.
- **ONNX Runtime limitation**: only one instance can preload at a time (two concurrent ONNX sessions SIGABRT).

### FunASR (SenseVoiceSmall) — added 2026-06-21
- **Python subprocess bridge** via `packages/coordinator/src/funasr-bridge.py`.
- Uses ModelScope's `iic/SenseVoiceSmall` model (234M params, 17x realtime on CPU).
- Communication: line-delimited JSON on stdin/stdout (`child_process.spawn`).
- The TypeScript side (`FunasrStreamingStt`) manages the rolling buffer identically to `WhisperStreamingStt`.
- The buffer is sent to Python per-inference (bridge is stateless between feeds).
- Virtual environment at repo root `.venv-funasr/` with Python 3.14.5.
- Set `OASIS_STT_BACKEND=funasr` env var to use FunASR instead of Whisper.
- Aha: manual live restart commands must include `OASIS_STT_BACKEND=funasr`, or Oasis silently falls back to Whisper because `config.ts` defaults unknown/missing values to `whisper`. `/config` now exposes `stt.backend`; verify it says `funasr` after restarts, and watch for `funasr-stt ready` rather than `streaming-stt ready ... Xenova/whisper-base.en`.
- **Key files**:
  - `packages/coordinator/src/funasr-bridge.py` — Python bridge script
  - `packages/coordinator/src/funasr-streaming-stt.ts` — TypeScript wrapper
  - `packages/app/src/config.ts` — `SttBackend` type + `OASIS_STT_BACKEND` env
  - `packages/app/src/server.ts` — conditional instantiation based on config

### Protocol (Python bridge)
Commands (JSON lines to stdin):
- `{"type":"preload"}` — load model, responds `{"type":"ready"}`
- `{"type":"feed","samples":"<base64_float32>"}` — replace buffer, responds `{"type":"ack"}`
- `{"type":"partial"}` — transcribe buffer, responds `{"type":"partial","text":"..."}`
- `{"type":"finalize"}` — transcribe buffer, responds `{"type":"final","text":"..."}`
- `{"type":"reset"}` — clear buffer, responds `{"type":"ack"}`
- On error: `{"type":"error","message":"..."}`
- stderr is inherited by parent (not part of protocol).

### Meeting mode reliability
- Meeting transcripts are autosaved locally in macOS `UserDefaults` after each
  final segment and notes edit, with a server-side `.oasis-meetings/current-draft.json`
  backup when the API is reachable. An interrupted meeting can be resumed from
  the Meeting window instead of being discarded on app/server restart.
- The meeting prompt starts at `8` and uses an observable main-run-loop timer
  to count down visibly to zero before dismissing.
- Meeting microphone buffers are also written to local CAF files under
  `~/Library/Application Support/OasisEcho/Meetings/`; transcript recovery and
  raw audio recovery are separate so a server failure does not lose either.
- Aha (2026-09-29): meetings used to stream the whole meeting into the server's
  single shared `/audio` rolling buffer as ONE utterance — the transcript only
  arrived as a single final on Stop, and any Transcribe/Echo hotkey mid-meeting
  sent `start` → `stt.reset()` on that shared STT and wiped it. Meetings now
  VAD-segment each channel client-side (`SpeechSegmenter`) and POST each
  utterance to `/stt/clip` (`transcribeClip`, never touches the rolling buffer).
  `FunasrStreamingStt.runInference` is now serialized: `feed` + `partial`/
  `finalize` are two bridge commands on one stateful buffer, so concurrent
  callers (partial loop, head commits, clips) could transcribe each other's audio.
- Meeting mode captures the call's audio ("Others") via a Core Audio process tap
  (`SystemAudioCapture`, macOS 14.2+, `NSAudioCaptureUsageDescription`) next to
  the mic ("You"; "Speaker" when there's no call channel). A denied System Audio
  Recording grant yields SILENCE, not an error — the meeting window shows
  `.listening` until the first call-audio segment transcribes. Like other TCC
  grants, ad-hoc rebuilds can invalidate it. Call audio is saved as
  `meeting-<ts>.call.caf`. `MeetingEchoFilter` drops mic segments that re-hear
  call audio when the user is on speakers.
- Aha (2026-09-30): first live meeting "froze" and was lost. (1) All clips were
  POSTed at once; under swap pressure they waited in the server's serialized
  FunASR queue past the client timeout, the client retried, and the server kept
  running abandoned requests — a backlog that never drained, while `stop()`
  awaited every clip with no UI change. Now: one clip in flight at a time (45s
  timeout), the server skips clips whose HTTP client disconnected, partials are
  skipped while the bridge is busy, and Stop shows "Finishing transcription (N
  left)" with a 60s cap. (2) Quitting the app mid-meeting called
  `MeetingController.cancel()`, which DELETES the CAF recordings and the draft —
  so did the failed view's "Retry" and loading a history item. Those now use
  `suspend()` / `retryNotes()`; only the explicit Discard may call `cancel()`,
  and even that no longer deletes audio — the app never deletes recordings
  (a discarded meeting shows up under History › Unsaved recordings). The Sep 29
  recording was lost the same way: `cancel()` deleted `currentAudioURL` even for
  an already-COMPLETED meeting, so any quit after a meeting deleted its audio.
  Check a meeting isn't in progress before relaunching the app during dev.
  (3) The first meeting's call-audio tap delivered zero buffers — the TCC prompt
  appeared after the tap was created. A watchdog now rebuilds the tap once after
  6s without buffers, then reports the permission problem.
- `MeetingDetector` polls Core Audio's process list (`kAudioProcessPropertyIsRunningInput`,
  macOS 14+) and shows the meeting toast when a call app or browser holds the mic
  for ~4s. Previously the only trigger was a >30s push-to-talk capture, so a
  Meet/Zoom call never prompted.
- Aha (2026-09-30): "notes always fail" had three stacked causes. (1) Avalon's
  long-running `avalon-backend` sidecar (spawns `llama-cli`; survives quitting the
  Avalon app) lost its Metal compiler connection — every model failed with
  `Unable to reach MTLCompilerService`. Fix: kill the `avalon-backend` AND
  `avalon-gateway` sidecars, reopen Avalon. (2) Both Gemma GGUFs on disk
  (`gemma-4-E4B-it-Q4_K_M`, `gemma-4-E2B-it-qat-UD-Q4_K_XL`) are TRUNCATED
  ("data is not within the file bounds") — they need re-downloading; only the
  Qwen models load. (3) Avalon streams llama-cli console output as content —
  banner + echoed prompt for long prompts, `[ Prompt: … t/s | Generation: … ]`
  and `Exiting...` after every reply. `OpenAIReasoner` now sniffs local streams
  for the banner and holds back a 96-char tail to cut the trailer (it would
  otherwise reach TTS). `/meeting/notes` also accepts **bold**/bullet structure,
  not only `##` — Qwen3.5-2B uses bold section titles.
- Aha (2026-10-05): Retranscribe said "No speech was found" for a 6-min
  recording full of (Vietnamese) speech. The FunASR bridge died mid-preload
  under swap pressure on Oct 3, and `FunasrStreamingStt` latched
  `loadFailed = true` forever, so every `/stt/clip` returned 503 "funasr-stt
  not available" until a server restart — that also explains the empty live
  transcript of the same meeting. The Mac client swallowed the 503s as "no
  text" and reported silence. Now: failed loads retry after a 15s cooldown
  (killing the half-loaded bridge), clip feed/inference errors throw instead
  of returning `''`, and Retranscribe stops after 3 straight failures with
  "Transcription failed — … (server 503: …)". To check STT directly, POST
  raw Float32 16 kHz PCM to `/stt/clip`.
- `OASIS_MEETING_NOTES_MODEL` overrides the model for `/meeting/notes`; use a
  small model so notes still generate when Avalon refuses the main model with
  `resource_pressure` (see memory-pressure notes).
