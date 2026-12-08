import { spawn, type ChildProcess } from 'node:child_process';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import type { Logger } from '@oasis-echo/telemetry';

/**
 * Streaming speech-to-text via FunASR (SenseVoiceSmall) in a Python
 * subprocess bridge.
 *
 * Same public API as `WhisperStreamingStt` — feed PCM frames, produce
 * partial transcripts, finalize the utterance.
 *
 * Input: `Float32Array` samples at 16 kHz mono, range [-1, 1].
 */
export type FunasrStreamingSttOpts = {
  /** Path to the Python interpreter. Default: repo-local .venv-funasr. */
  pythonPath?: string;
  /** Max seconds of audio to keep in the rolling buffer. Default 30. */
  maxBufferSeconds?: number;
  /**
   * How often to produce a partial once there's enough audio. Default 900ms.
   */
  partialEveryMs?: number;
  /** Minimum buffered audio before running inference. Default 1.2s. */
  minBufferSeconds?: number;
  logger?: Logger;
};

const SAMPLE_RATE = 16000;
/** Cooldown before retrying a failed bridge load. */
const LOAD_RETRY_MS = 15_000;

/**
 * A JSON response from the Python bridge process.
 */
type BridgeResponse =
  | { type: 'ready' }
  | { type: 'ack' }
  | { type: 'partial'; text: string }
  | { type: 'final'; text: string }
  | { type: 'speaker'; ok: boolean; operation?: string; score?: number; references?: number; reason?: string }
  | { type: 'error'; message: string };

/**
 * One instance per active session / WebSocket connection. Not thread-
 * safe — caller serializes feed() / partial() calls.
 */
/** An utterance against the owner's voice: a match score, or the result of enrolling it. */
export type OwnerVoiceResult = { score?: number; references: number };

export class FunasrStreamingStt {
  private readonly maxBufferSamples: number;
  private readonly partialEveryMs: number;
  private readonly minBufferSamples: number;
  private readonly logger: Logger | undefined;
  private readonly pythonPath: string;
  private readonly bridgeScript: string;

  private proc: ChildProcess | null = null;
  private ready = false;
  /**
   * When the last load failed. A failed load is retried after a cooldown
   * rather than latched: the bridge can die mid-preload under memory
   * pressure (SIGBUS), and a permanent flag left every later /stt/clip
   * failing with "funasr-stt not available" until the server restarted.
   */
  private loadFailedAt = 0;
  private loadPromise: Promise<boolean> | null = null;

  // Rolling buffer + committed segments (mirrors WhisperStreamingStt).
  private buffer = new Float32Array(0);
  // Audio dropped off the head since the last commit, piling up until
  // there's enough to bother transcribing — see feed().
  private pendingDrop = new Float32Array(0);
  private lastPartialAt = 0;
  private lastPartialText = '';
  private committedSegments = '';
  private headCommitPromise: Promise<void> | null = null;
  private inferenceChain: Promise<unknown> = Promise.resolve();
  /** Inferences queued or running on the bridge. */
  private inferencesPending = 0;

  // Subprocess communication.
  private responseQueue: Array<{
    resolve: (val: BridgeResponse) => void;
    reject: (err: Error) => void;
  }> = [];
  private lineBuffer = '';
  private processExited = false;
  private lastSpeakerMatch: number | null = null;

  constructor(opts: FunasrStreamingSttOpts = {}) {
    this.maxBufferSamples = (opts.maxBufferSeconds ?? 30) * SAMPLE_RATE;
    this.partialEveryMs = opts.partialEveryMs ?? 900;
    this.minBufferSamples = (opts.minBufferSeconds ?? 1.2) * SAMPLE_RATE;
    this.logger = opts.logger;

    // Resolve python path — prefer the repo-level venv, then fall back to
    // whatever is on PATH.
    const modulePath = fileURLToPath(import.meta.url);
    const packageRoot = resolve(dirname(modulePath), '..');
    const repoRoot = resolve(packageRoot, '..', '..');
    this.pythonPath =
      opts.pythonPath ?? join(repoRoot, '.venv-funasr', 'bin', 'python3');

    // The bridge script lives alongside the TypeScript source.
    this.bridgeScript = join(packageRoot, 'src', 'funasr-bridge.py');
  }

  // ------------------------------------------------------------------
  // Public API — matches WhisperStreamingStt
  // ------------------------------------------------------------------

  /** Ensure the Python process + model are loaded. */
  preload(): Promise<boolean> {
    if (this.ready) return Promise.resolve(true);
    if (this.loadFailedAt && Date.now() - this.loadFailedAt < LOAD_RETRY_MS) {
      return Promise.resolve(false);
    }
    if (!this.loadPromise) {
      this.loadPromise = this.spawnAndLoad();
    }
    return this.loadPromise;
  }

  /** Append PCM (Float32, 16 kHz mono, range [-1, 1]) to the buffer. */
  feed(samples: Float32Array): void {
    if (!samples.length) return;
    const needed = this.buffer.length + samples.length;
    if (needed <= this.maxBufferSamples) {
      const merged = new Float32Array(needed);
      merged.set(this.buffer, 0);
      merged.set(samples, this.buffer.length);
      this.buffer = merged;
      return;
    }
    // Overflow — the head we're about to drop needs to be transcribed
    // before it's gone, or a long capture just loses its beginning.
    // Once the buffer is full, every subsequent feed() only overflows
    // by about one chunk (tens of ms) — far short of minBufferSamples,
    // so committing each overflow individually meant commitDroppedHead
    // discarded it outright (see its own guard) and long dictations
    // silently lost more and more of their start the longer they ran.
    // Pile up drops here across calls and only commit once there's
    // enough to be worth an inference pass.
    const dropCount = needed - this.maxBufferSamples;
    const droppedHead = this.buffer.subarray(0, dropCount);
    const keepFromExisting = Math.max(
      0,
      this.maxBufferSamples - samples.length,
    );
    const merged = new Float32Array(keepFromExisting + samples.length);
    if (keepFromExisting > 0) {
      merged.set(
        this.buffer.subarray(this.buffer.length - keepFromExisting),
        0,
      );
    }
    merged.set(samples, keepFromExisting);
    this.buffer = merged;

    const combinedDrop = new Float32Array(this.pendingDrop.length + droppedHead.length);
    combinedDrop.set(this.pendingDrop, 0);
    combinedDrop.set(droppedHead, this.pendingDrop.length);
    if (combinedDrop.length >= this.minBufferSamples) {
      this.pendingDrop = new Float32Array(0);
      this.commitDroppedHead(combinedDrop);
    } else {
      this.pendingDrop = combinedDrop;
    }
  }

  /** Duration of buffered audio in seconds. */
  get bufferSeconds(): number {
    return this.buffer.length / SAMPLE_RATE;
  }

  /**
   * Try to produce a partial transcription. Returns `null` if:
   *   - not enough audio buffered, OR
   *   - model not loaded yet, OR
   *   - it's been less than `partialEveryMs` since the last partial AND
   *     `force` is false.
   */
  async partial(force = false): Promise<string | null> {
    if (this.buffer.length < this.minBufferSamples) return null;
    const now = Date.now();
    if (!force && now - this.lastPartialAt < this.partialEveryMs) return null;
    // Partials are best-effort. When the bridge is slower than the partial
    // loop (large buffer, memory pressure) queueing another one only grows
    // a backlog that meeting clips and finals then wait behind.
    if (!force && this.inferencesPending > 0) return null;
    const ok = await this.preload();
    if (!ok) return null;
    this.lastPartialAt = now;
    const text = await this.runInference(this.buffer, 'partial');
    this.lastPartialText = text;
    return this.joinCommitted(text);
  }

  /** Best available transcript of the entire buffer. Always runs a fresh inference. */
  async transcribeAll(): Promise<string> {
    // Whatever's still piled up in pendingDrop lost its chance to reach
    // minBufferSamples naturally — this is the last call, so commit it
    // now regardless of size rather than silently dropping it.
    if (this.pendingDrop.length > 0) {
      const drop = this.pendingDrop;
      this.pendingDrop = new Float32Array(0);
      this.commitDroppedHead(drop, /* force */ true);
    }
    await this.awaitHeadCommits();
    if (this.buffer.length < this.minBufferSamples) {
      return this.joinCommitted(this.lastPartialText);
    }
    const ok = await this.preload();
    if (!ok) return this.joinCommitted(this.lastPartialText);
    const text = await this.runInference(this.buffer, 'finalize');
    this.lastPartialText = text;
    this.lastSpeakerMatch = await this.compareCurrentSpeaker();
    this.lastOwnerVoice = await this.ownerVoiceForUtterance();
    return this.joinCommitted(text);
  }

  // ------------------------------------------------------------------
  // The owner's voice: a few enrolled sentences; each utterance is scored against them.
  // ------------------------------------------------------------------

  private lastOwnerVoice: OwnerVoiceResult | null = null;

  /** Adds the last finalized utterance to the owner's voice; returns how many sentences it has. */
  async enrollLastAsOwner(): Promise<{ ok: boolean; references: number }> {
    const r = await this.sendCommand({ type: 'speaker', op: 'owner-enroll-last' });
    return { ok: r.type === 'speaker' && r.ok === true, references: r.type === 'speaker' && typeof r.references === 'number' ? r.references : 0 };
  }

  async ownerVoiceStatus(): Promise<{ references: number }> {
    const r = await this.sendCommand({ type: 'speaker', op: 'owner-status' }).catch(() => null);
    return { references: r?.type === 'speaker' && typeof r.references === 'number' ? r.references : 0 };
  }

  async clearOwnerVoice(): Promise<void> {
    await this.sendCommand({ type: 'speaker', op: 'owner-clear' });
  }

  /** The last finalized utterance against the owner's voice. */
  getLastOwnerVoice(): OwnerVoiceResult | null {
    return this.lastOwnerVoice;
  }

  private async ownerVoiceForUtterance(): Promise<OwnerVoiceResult | null> {
    try {
      const r = await this.sendCommand({ type: 'speaker', op: 'owner-compare' });
      if (r.type !== 'speaker') return null;
      const references = typeof r.references === 'number' ? r.references : 0;
      return r.ok === true && typeof r.score === 'number' ? { score: r.score, references } : { references };
    } catch {
      return null;
    }
  }

  /**
   * Transcribe a standalone clip (Float32, 16 kHz mono) without touching
   * the rolling buffer, so meeting segments can share the bridge with a
   * live /audio session.
   */
  async transcribeClip(samples: Float32Array, signal?: AbortSignal): Promise<string> {
    if (samples.length < SAMPLE_RATE * 0.3) return '';
    const ok = await this.preload();
    if (!ok) throw new Error('funasr-stt not available');
    return (await this.runInference(samples, 'finalize', /* clip */ true, signal)).trim();
  }

  /** Enroll Echo playback PCM as a recent speaker reference. */
  async enrollSpeakerPcm(pcm: Int16Array | Float32Array, sampleRate: number): Promise<boolean> {
    const samples =
      pcm instanceof Int16Array
        ? Float32Array.from(pcm, (value) => value / 32768)
        : pcm;
    const response = await this.sendCommand({
      type: 'speaker',
      op: 'enroll',
      samples: Buffer.from(samples.buffer, samples.byteOffset, samples.byteLength).toString('base64'),
      sampleRate,
    });
    return response.type === 'speaker' && response.ok === true;
  }

  /** Match the last finalized command against Echo's recent playback. */
  getLastSpeakerMatch(): number | null {
    return this.lastSpeakerMatch;
  }

  /** Drop the rolling buffer — start fresh for a new utterance. */
  reset(): void {
    this.lastOwnerVoice = null;
    this.buffer = new Float32Array(0);
    this.pendingDrop = new Float32Array(0);
    this.lastPartialAt = 0;
    this.lastPartialText = '';
    this.lastSpeakerMatch = null;
    this.committedSegments = '';
    this.headCommitPromise = null;
    // Also tell the Python bridge to reset its buffer.
    this.sendCommand({ type: 'reset' }).catch(() => {
      /* ignore — process may not be alive yet */
    });
  }

  private async compareCurrentSpeaker(): Promise<number | null> {
    try {
      const response = await this.sendCommand({ type: 'speaker', op: 'compare' });
      return response.type === 'speaker' && response.ok === true &&
        typeof response.score === 'number'
        ? response.score
        : null;
    } catch {
      return null;
    }
  }

  // ------------------------------------------------------------------
  // Private helpers
  // ------------------------------------------------------------------

  private joinCommitted(tail: string): string {
    const t = tail.trim();
    if (!this.committedSegments) return t;
    if (!t) return this.committedSegments;
    return `${this.committedSegments} ${t}`.trim();
  }

  private async awaitHeadCommits(): Promise<void> {
    if (this.headCommitPromise) {
      await this.headCommitPromise;
    }
  }

  private commitDroppedHead(head: Float32Array, force = false): void {
    // The Python bridge itself skips sub-300ms windows (returns empty
    // text), so a floor here just avoids the round-trip for a tail
    // that's guaranteed to produce nothing.
    if (force ? head.length < SAMPLE_RATE * 0.3 : head.length < this.minBufferSamples) return;
    const prev = this.headCommitPromise;
    this.headCommitPromise = (async () => {
      if (prev) await prev;
      try {
        const text = (await this.runInference(head, 'partial')).trim();
        if (!text) return;
        this.committedSegments = this.committedSegments
          ? `${this.committedSegments} ${text}`
          : text;
      } catch {
        /* best-effort */
      }
    })();
  }

  /**
   * Send the current buffer to the bridge and run inference.
   *
   * Two messages: `feed` (replace bridge buffer) then `partial` or
   * `finalize` depending on `mode`.
   */
  private runInference(
    samples: Float32Array,
    mode: 'partial' | 'finalize',
    clip = false,
    signal?: AbortSignal,
  ): Promise<string> {
    // `feed` + `partial`/`finalize` are two separate bridge commands over
    // one stateful buffer. Without serialization, a partial-loop tick, a
    // head commit, and a meeting clip can interleave their feeds and each
    // transcribe someone else's audio.
    this.inferencesPending += 1;
    const run = this.inferenceChain
      .then(() =>
        // A clip whose HTTP client already gave up is skipped rather than
        // run for nobody while everything behind it waits.
        signal?.aborted ? '' : this.runInferenceUnlocked(samples, mode, clip),
      )
      .finally(() => {
        this.inferencesPending -= 1;
      });
    this.inferenceChain = run.catch(() => undefined);
    return run;
  }

  private async runInferenceUnlocked(
    samples: Float32Array,
    mode: 'partial' | 'finalize',
    clip: boolean,
  ): Promise<string> {
    // Clip failures throw: an empty string would read as "no speech" to
    // the meeting client, and the rolling buffer's last partial belongs
    // to a different caller.
    const fail = (stage: string, error: string): string => {
      this.logger?.warn(`funasr ${stage} failed`, { error });
      if (clip) throw new Error(`funasr ${stage} failed: ${error}`);
      return this.lastPartialText;
    };
    const b64 = Buffer.from(
      samples.buffer,
      samples.byteOffset,
      samples.byteLength,
    ).toString('base64');

    const feedResp = await this.sendCommand({
      type: 'feed',
      samples: b64,
    });
    if (!feedResp || feedResp.type === 'error') {
      return fail(
        'feed',
        feedResp && feedResp.type === 'error' ? String(feedResp.message) : 'no response',
      );
    }

    const inferResp = await this.sendCommand({
      type: mode,
    });
    if (!inferResp || inferResp.type === 'error') {
      return fail(
        mode,
        inferResp && inferResp.type === 'error' ? String(inferResp.message) : 'no response',
      );
    }
    if (inferResp.type === 'partial' || inferResp.type === 'final') {
      return inferResp.text;
    }
    return fail(mode, `unexpected response ${inferResp.type}`);
  }

  // ------------------------------------------------------------------
  // Subprocess management
  // ------------------------------------------------------------------

  private async spawnAndLoad(): Promise<boolean> {
    try {
      this.spawnProcess();
      const resp = await this.sendCommand({ type: 'preload' });
      if (resp && resp.type === 'ready') {
        this.ready = true;
        this.loadFailedAt = 0;
        this.logger?.info('funasr-stt ready', {
          python: this.pythonPath,
          model: 'iic/SenseVoiceSmall',
        });
        return true;
      }
      throw new Error(
        resp?.type === 'error'
          ? String(resp.message)
          : 'unexpected preload response',
      );
    } catch (err) {
      this.loadFailedAt = Date.now();
      this.loadPromise = null;
      // A bridge that answered preload with an error (or never answered)
      // is in an unknown state; kill it so the retry spawns a fresh one.
      if (this.proc) {
        this.proc.kill();
        this.proc = null;
      }
      this.logger?.warn('funasr-stt load failed', {
        error: String(err),
        retryInMs: LOAD_RETRY_MS,
      });
      return false;
    }
  }

  private spawnProcess(): void {
    if (this.proc) return;
    this.processExited = false;

    const proc = spawn(this.pythonPath, [this.bridgeScript], {
      stdio: ['pipe', 'pipe', 'inherit'],
    });
    this.proc = proc;

    proc.stdout!.on('data', (data: Buffer) => {
      this.onStdoutData(data);
    });

    // If Python dies (e.g. SIGBUS under memory pressure) a write can land
    // before 'exit' fires and fail with EPIPE. Without a listener that
    // error is uncaught and aborts the whole server. The 'exit' handler
    // below does the actual cleanup.
    proc.stdin!.on('error', (err) => {
      this.logger?.warn('funasr-stt stdin error', { error: err.message });
    });

    proc.on('exit', (code, signal) => {
      // A bridge killed after a failed load may exit after its
      // replacement spawned; don't tear down the new one.
      if (this.proc !== proc && this.proc !== null) return;
      this.processExited = true;
      this.proc = null;
      this.ready = false;
      // Drop the cached (resolved) load so the next preload() respawns
      // the bridge instead of reporting ready for a dead process.
      this.loadPromise = null;
      // Reject any pending response promises so callers don't hang forever.
      this.drainResponseQueue(
        new Error(
          `Python process exited (code=${code}, signal=${String(signal)})`,
        ),
      );
      this.logger?.warn('funasr-stt process exited', {
        code,
        signal: signal ?? undefined,
      });
    });

    proc.on('error', (err) => {
      if (this.proc !== proc && this.proc !== null) return;
      this.processExited = true;
      this.proc = null;
      this.ready = false;
      this.loadPromise = null;
      this.drainResponseQueue(
        new Error(`Python process error: ${err.message}`),
      );
      this.logger?.warn('funasr-stt process error', {
        error: err.message,
      });
    });
  }

  private drainResponseQueue(err: Error): void {
    while (this.responseQueue.length > 0) {
      const pending = this.responseQueue.shift()!;
      pending.reject(err);
    }
  }

  private onStdoutData(data: Buffer): void {
    this.lineBuffer += data.toString('utf-8');
    const lines = this.lineBuffer.split('\n');
    // Keep the last (possibly incomplete) line in the buffer.
    this.lineBuffer = lines.pop() ?? '';
    for (const line of lines) {
      const trimmed = line.trim();
      if (!trimmed) continue;
      try {
        const response = JSON.parse(trimmed) as BridgeResponse;
        const pending = this.responseQueue.shift();
        if (pending) pending.resolve(response);
      } catch (err) {
        // FunASR/modelscope can print tqdm/status noise to stdout during
        // inference. That output is not part of our protocol; do not consume
        // a queued response or the real JSON line that follows will orphan.
        this.logger?.warn('ignoring non-json funasr bridge stdout', {
          line: trimmed.slice(0, 200),
        });
      }
    }
  }

  private async sendCommand(cmd: object): Promise<BridgeResponse> {
    if (!this.proc || !this.proc.stdin || this.processExited) {
      throw new Error('Python bridge process is not running');
    }
    return new Promise<BridgeResponse>((resolve, reject) => {
      this.responseQueue.push({ resolve, reject });
      this.proc!.stdin!.write(JSON.stringify(cmd) + '\n');
    });
  }
}
