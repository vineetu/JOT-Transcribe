import Foundation
import os.log

@MainActor
final class VoiceInputPipeline {
    enum Owner: Sendable {
        case recorder
        case rewrite
    }

    struct Token: Equatable, Sendable {
        let owner: Owner
        let generation: UInt64
    }

    enum PipelineError: Error {
        case busy
        case tokenStale
        case micNotGranted
        case engineStartTimeout
        case engineStart(Error)
        case modelMissing
        case audioTooShort(AudioRecording)
        case transcribeBusy
        case transcribeFailed(Error)
        /// The bound mic dropped off mid-recording during a Rewrite or
        /// Ask Jot voice-command session. Voice commands need to be heard
        /// in full, so we discard partial audio and surface this so the
        /// owning controller can show a clear pill error. Recorder-owned
        /// sessions don't see this — they get success-with-metadata via
        /// `StopAndTranscribeResult.partialDueToDisconnect`.
        case disconnectedMidVoiceCommand
        /// The active model is being self-healed (re-downloaded) and there is
        /// no installed alternate English model to fall back to, so recording
        /// cannot start yet (design §Phase 5). The persistent repairing pill
        /// (driven off `TranscriberHolder.$repairState`) is the surface; the
        /// recorder maps this to a clear "downloading model…" message rather
        /// than a bare error.
        case repairInProgress
    }

    /// Result tuple returned by `stopAndTranscribe(_:)`. Adds
    /// `partialDueToDisconnect` so the recorder can surface a "Mic
    /// disconnected — kept Ns of audio." notice while still treating the
    /// transcript as a successful delivery. See
    /// `docs/plans/mic-disconnect-handling.md`.
    struct StopAndTranscribeResult: Sendable {
        let text: String
        let recording: AudioRecording
        let partialDueToDisconnect: Bool
        /// Slice D: the gate's de-duped vocabulary corrections for this pass.
        /// The recorder carries these onto `lastResult` so the delivery bridge
        /// can hold the paste and ask for `askCandidate` ones. Empty for the
        /// no-vocab / no-correction path (the common case).
        let corrections: [VocabularyRescorerHolder.UXCorrection]
    }

    private enum Phase {
        case idle
        case recording(Token, startedAt: Date)
        case transcribing(Token)
    }

    private struct TranscribeTimeoutError: LocalizedError, Sendable {
        var errorDescription: String? {
            "Transcription is taking too long — try again."
        }
    }

    private let log = Logger(subsystem: "com.jot.Jot", category: "VoiceInputPipeline")

    // MARK: - Capture marker (mic-live signal for processes outside the app)

    /// Written while the mic is LIVE and removed the moment it stops, so
    /// anything outside the app — an install script, a backup job, a future
    /// updater — can tell whether it is about to interrupt someone speaking.
    ///
    /// This exists because every external heuristic is wrong. Watching the
    /// recording file grow reads an active dictation as idle: M4A audio is
    /// flushed in bursts, and a sampling window lands in a gap (it did, and it
    /// cost the owner a dictation). The app is the only thing that actually
    /// knows, so the app says so.
    ///
    /// The file carries the pid, so a reader can ignore a stale marker left by
    /// a crash rather than being blocked forever. `phase` is the single source
    /// of truth for the mic being open, hence publishing from its `didSet`:
    /// there is no path to `.recording` that can forget to announce itself.
    static let captureMarkerURL: URL = {
        #if DEBUG
        // The replay harness must never announce (or clear) a live mic on
        // behalf of the owner's installed Jot.
        if let root = DictationReplayEnvironment.sandboxRoot {
            return root.appendingPathComponent("Jot/capture-in-progress.json")
        }
        #endif
        return FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Jot/capture-in-progress.json")
    }()

    private static func publishCaptureMarker(for phase: Phase) {
        let fm = FileManager.default
        guard case .recording(let token, let startedAt) = phase else {
            try? fm.removeItem(at: captureMarkerURL)
            return
        }
        let payload: [String: Any] = [
            "pid": ProcessInfo.processInfo.processIdentifier,
            "owner": String(describing: token.owner),
            "startedAt": ISO8601DateFormatter().string(from: startedAt),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        try? fm.createDirectory(
            at: captureMarkerURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? data.write(to: captureMarkerURL, options: .atomic)
    }
    private let capture: any AudioCapturing
    /// Phase 3 F4: holder is the single source of truth for the active
    /// `Transcribing` instance. Reading `transcriber` always returns
    /// the live one, so a model swap mid-session propagates without
    /// re-wiring the pipeline.
    private let holder: TranscriberHolder
    /// Per-session transient transcriber override (design §Phase 5). When the
    /// active model is being self-healed and isn't loadable, recording-start
    /// resolves a transient alternate English model into this slot for the
    /// duration of the session; cleared in `clearPhase()`. When `nil`, reads
    /// fall through to the live active `holder.transcriber`. Resolved ONCE at
    /// recording start (never mid-session — review m6) so a model swap never
    /// becomes visible inside a recording.
    private var sessionTranscriberOverride: (any Transcribing)?
    var transcriber: any Transcribing { sessionTranscriberOverride ?? holder.transcriber }
    private let permissions: any PermissionsObserving

    /// One-shot notice surfaced when a session ran on a transient fallback
    /// transcriber during a repair (e.g. "Temporarily using <alt> while
    /// <active> re-downloads"). Read-and-cleared by `RecorderController`.
    /// NOTE: only the recorder path consumes this (via
    /// `consumeTransientFallbackNotice()`); it is reset to `nil` at the start
    /// of every `startRecording(...)`, so a `.rewrite`-owned session that used
    /// the fallback never leaves a stale notice for a later recorder session.
    private(set) var lastTransientFallbackNotice: String?

    private var phase: Phase = .idle {
        didSet { Self.publishCaptureMarker(for: phase) }
    }
    private var generationCounter: UInt64 = 0
    private var transcribeWatchdog: Task<Void, Never>?
    /// Per-token disconnect ledger. The pipeline records a token's
    /// generation here when a disconnect event lands; controllers
    /// inspect via `didDisconnect(_:)` so they survive the pre-
    /// continuation race documented in `docs/plans/mic-disconnect-handling.md`
    /// (fast Bluetooth glitch immediately after `startRecording` returns,
    /// before the controller has parked its stop continuation).
    private var disconnectedGenerations: Set<UInt64> = []
    /// On-disconnect closure registered by the controller at
    /// `startRecording(owner:onDisconnect:)`. Held strongly until the
    /// session ends; the closure itself captures `self` weakly.
    private var disconnectCallback: (@MainActor @Sendable () -> Void)?
    /// Live `Task` awaiting `capture.disconnectEvents()`. Cancelled via
    /// `clearPhase()` so a stuck listener can't outlive the session.
    private var disconnectListenerTask: Task<Void, Never>?
    /// Captured `DualPipelineTranscriber` for the active streaming
    /// session, set in `beginStreamingSession` and cleared in
    /// `endStreamingSession`. Storing the dual per session (rather
    /// than re-reading `holder.transcriber` on cleanup) protects
    /// against a mid-session `setPrimary` swap: the cleanup path
    /// always tears down the engine that was actually started, even
    /// when `holder.transcriber` has already moved on. (See plan
    /// §6.3 / §11 for the wider in-flight gate work; this is the
    /// minimum-viable defense.)
    private var activeStreamingDual: DualPipelineTranscriber?
    /// Per-session streaming CTC vocab spotter (Nemotron gate path only). Runs
    /// the spotter's heavy log-prob passes DURING recording so the vocab spot
    /// is ~done at stop instead of adding a 2–3 s post-stop wait.
    private var activeStreamingCtc: StreamingCtcSpotter?
    /// Generation of the session that owns `activeStreamingDual`. A graceful
    /// drain that the watchdog abandoned can finish after a new session has
    /// started (possibly on the same dual); comparing generations keeps it
    /// from touching the new session's state.
    private var activeStreamingGeneration: UInt64?

    /// "Never lose audio" safety net (docs/resilient-transcription/design.md).
    /// Set the instant `capture.stop()` finalizes the WAV inside
    /// `stopAndTranscribe`, BEFORE `transcribe()` runs — i.e. it captures
    /// audio that is on disk regardless of what transcription does next.
    /// Tagged with the token so a caller reading this after a *later*
    /// session's early failure (e.g. `capture.stop()` itself throwing,
    /// before this session ever sets the tuple) can tell a stale prior
    /// value apart from this session's own finalized audio — only a token
    /// match means "this session's audio". `RecorderController`'s failure
    /// catch clauses read this (still holding `pipelineToken` at that
    /// point) to persist a pending Recents row without reordering
    /// stop-vs-transcribe or splitting this method.
    private(set) var lastFinalizedRecording: (token: Token, recording: AudioRecording)?

    init(
        capture: any AudioCapturing = AudioCapture(),
        transcriberHolder: TranscriberHolder,
        permissions: (any PermissionsObserving)? = nil
    ) {
        self.capture = capture
        self.holder = transcriberHolder
        self.permissions = permissions ?? PermissionsService.shared
    }

    func setAmplitudePublisher(_ publisher: AmplitudePublisher) {
        let capture = self.capture
        Task {
            await capture.setAmplitudePublisher(publisher)
        }
    }

    func startRecording(owner: Owner) async throws -> Token {
        try await startRecording(owner: owner, onDisconnect: nil)
    }

    /// Start a recording session, optionally pre-registering a closure the
    /// pipeline invokes if the bound device drops off mid-recording (USB
    /// pull, AirPods drop). Recorder hands in a closure that resumes its
    /// stop-continuation so a partial transcript is salvaged.
    /// Rewrite / Ask Jot can register a closure that triggers
    /// `cancel()` directly.
    func startRecording(
        owner: Owner,
        onDisconnect: (@MainActor @Sendable () -> Void)?
    ) async throws -> Token {
        permissions.refreshAll()
        guard permissions.statuses[.microphone] == .granted else {
            throw PipelineError.micNotGranted
        }

        guard case .idle = phase else {
            throw PipelineError.busy
        }

        // Phase 5 ("never block"): resolve which transcriber this session
        // uses BEFORE issuing the token (review m6 — resolved at recording
        // start, never mid-session). In steady state this is the live active
        // transcriber; during a repair where the active model isn't loadable
        // it's a transient alternate English model. `nil` means a repair is in
        // flight and no alternate is installed → cannot record yet.
        lastTransientFallbackNotice = nil
        sessionTranscriberOverride = nil
        switch await holder.resolveSessionTranscriber() {
        case .active:
            // Steady-state path: keep the slot nil so reads track a live swap.
            break
        case .transient(let alt, let notice):
            sessionTranscriberOverride = alt
            lastTransientFallbackNotice = notice
        case .blocked:
            throw PipelineError.repairInProgress
        }

        let token = issueToken(owner: owner)
        phase = .recording(token, startedAt: Date())
        disconnectCallback = onDisconnect

        // "Take over the mic": silence other apps for the duration of the
        // recording. Hooked HERE rather than in the three controllers because
        // every recording path — dictation, Rewrite with Voice, the picker's
        // voice augment, Ask Jot voice — funnels through this one call. Opt-in,
        // and a no-op when nothing else is playing.
        var takeOverAudio = UserDefaults.standard.bool(forKey: "jot.audio.silenceOthersWhileRecording")
        #if DEBUG
        // The replay harness never mutes the owner's other audio.
        if DictationReplayEnvironment.isActive { takeOverAudio = false }
        #endif
        if takeOverAudio {
            AudioTakeover.shared.begin()
        }

        // Streaming option: bring up the streaming session BEFORE
        // `capture.start()` so the audio sink is wired and the
        // streaming engine has a per-session AsyncStream continuation
        // ready when the very first audio chunk lands. The streaming
        // engine loads its model lazily via its consumer task; chunks
        // captured before the model warms accumulate in the unbounded
        // stream and drain as soon as the model is ready. So even the
        // first recording after app launch shows a live preview (just
        // with a few extra seconds before the first partial appears).
        // Primaries with no live-preview engine (bare-batch v3) skip
        // entirely — the downcast fails and `dual` stays nil. JA is now a
        // `DualPipelineTranscriber` (batch final + `.batchPreview`
        // scheduler), so it streams its preview here like the other
        // streaming primaries.
        if let dual = transcriber as? DualPipelineTranscriber {
            await beginStreamingSession(token: token, dual: dual)
        }

        do {
            try await capture.start()
            do {
                try Task.checkCancellation()
            } catch is CancellationError {
                await capture.cancel()
                await endStreamingSession(graceful: false)
                invalidateIfMatching(token)
                throw CancellationError()
            }
            phase = .recording(token, startedAt: Date())
            // Fire and forget — the listener task resolves either when
            // the stream finishes (clean stop) or a disconnect event
            // lands. `clearPhase()` cancels it as defense-in-depth.
            startDisconnectListener(token: token)
            return token
        } catch is CancellationError {
            await capture.cancel()
            await endStreamingSession(graceful: false)
            invalidateIfMatching(token)
            throw CancellationError()
        } catch AudioCaptureError.engineStartTimeout {
            await endStreamingSession(graceful: false)
            clearIfMatching(token)
            throw PipelineError.engineStartTimeout
        } catch AudioCaptureError.engineStart(let error) {
            await endStreamingSession(graceful: false)
            clearIfMatching(token)
            throw PipelineError.engineStart(error)
        } catch {
            await endStreamingSession(graceful: false)
            clearIfMatching(token)
            throw PipelineError.engineStart(error)
        }
    }

    /// True iff a disconnect event landed during the session that
    /// produced `token`. Used by controllers to survive the pre-
    /// continuation race.
    func didDisconnect(_ token: Token) -> Bool {
        disconnectedGenerations.contains(token.generation)
    }

    private func startDisconnectListener(token: Token) {
        let capture = self.capture
        disconnectListenerTask?.cancel()
        disconnectListenerTask = Task { @MainActor [weak self] in
            let stream = await capture.disconnectEvents()
            for await _ in stream {
                guard let self else { return }
                // Race-safe: only flag the active token. If the session
                // already ended, the late event is dropped.
                guard self.stillActive(token) else { return }
                self.disconnectedGenerations.insert(token.generation)
                // The device vanished mid-recording. This is the path Wispr
                // Flow gets wrong (audio stays muted after a headphone pull),
                // so restore here too — the device we muted may itself be gone,
                // and end() is a no-op if there is nothing to undo.
                AudioTakeover.shared.end()
                self.disconnectCallback?()
                // One disconnect per session — bail out of the loop.
                break
            }
        }
    }

    func stopAndTranscribe(_ token: Token) async throws -> StopAndTranscribeResult {
        // Restore before anything that can throw. A stuck mute leaves the
        // machine silent with nothing on screen to explain it — Wispr Flow
        // ships that exact bug on mid-dictation headphone disconnect — so every
        // exit restores, unconditionally and idempotently.
        AudioTakeover.shared.end()
        guard case .recording(let current, _) = phase, current == token else {
            throw PipelineError.tokenStale
        }

        let recording: AudioRecording
        do {
            recording = try await capture.stop()
            // Readers only need the file on disk — don't pin the audio.
            lastFinalizedRecording = (token: token, recording: recording.droppingSamples())
        } catch {
            await endStreamingSession(graceful: false)
            clearIfMatching(token)
            throw PipelineError.transcribeFailed(error)
        }

        // Voice-command owners (Rewrite with Voice, future Ask Jot
        // voice input) explicitly do NOT persist the captured WAV.
        // Voice instruction audio is intentionally dropped — only the
        // transcribed text feeds the LLM and lands in the persisted
        // `RewriteSession`. The capture layer always writes to disk;
        // clean it up here so success, disconnect, model-missing,
        // ASR-failure, and short-audio paths all drop the file.
        // Recorder owners keep their WAV (it's referenced by the
        // persisted `Recording` row).
        if token.owner != .recorder {
            try? FileManager.default.removeItem(at: recording.fileURL)
        }

        // Capture is over: from here the session is transcribing, so an Esc
        // during the (possibly long) streaming drain takes `cancel`'s
        // transcribing branch, which deletes the finalized recorder WAV.
        phase = .transcribing(token)

        // The streaming drain, the readiness check, and the final decode all
        // run under the stop watchdog (see `transcribe(recording:token:)`).
        let output = try await transcribe(recording: recording, token: token)
        return StopAndTranscribeResult(
            text: output.text,
            recording: recording.droppingSamples(),
            partialDueToDisconnect: output.disconnected,
            corrections: output.corrections
        )
    }

    /// Stop-time work between capture stop and the final decode. Runs under
    /// the stop watchdog because the drain waits for the streaming engine to
    /// decode its whole backlog, which a hung model would never finish.
    /// Returns whether the input device disconnected mid-session.
    private func drainStreamingAndCheckReady(token: Token) async throws -> Bool {
        // Order: stop audio first → flush streaming engine's tail
        // (ordering matters; finishing before stop would race with
        // late buffers from the writer queue) → clear the partial
        // store. The audio sink was set in `beginStreamingSession`;
        // it's idempotent to clear it here on every path.
        await endStreamingSession(graceful: true)

        guard phaseMatches(token) else {
            throw PipelineError.tokenStale
        }

        let disconnected = didDisconnect(token)
        // Voice-command owners (Rewrite, Ask Jot) need the full
        // instruction or none — half a command produces nonsense
        // output. Recorder owners get success-with-metadata.
        if disconnected, token.owner == .rewrite {
            clearIfMatching(token)
            throw PipelineError.disconnectedMidVoiceCommand
        }

        // After the drain, never before: on a cold first dictation the
        // streaming consumer is what loads the model.
        let ready = await transcriber.isReady
        guard phaseMatches(token) else {
            throw PipelineError.tokenStale
        }
        guard ready else {
            clearIfMatching(token)
            throw PipelineError.modelMissing
        }
        return disconnected
    }

    func cancel(token: Token) async {
        AudioTakeover.shared.end()
        let isRecordingPhase: Bool
        switch phase {
        case .recording(let current, _) where current == token:
            isRecordingPhase = true
        case .transcribing(let current) where current == token:
            isRecordingPhase = false
        case .idle:
            guard stillActive(token) else { return }
            isRecordingPhase = false
        default:
            return
        }

        if isRecordingPhase {
            await capture.cancel()
        } else if token.owner == .recorder,
                  let finalized = lastFinalizedRecording, finalized.token == token {
            // Cancel during the TRANSCRIBING phase: `capture.stop()` already
            // finalized the recorder WAV on disk and (for recorder owners)
            // deliberately did NOT delete it. An explicit user cancel means
            // DISCARD — delete it now, otherwise `OrphanRecordingScanner`
            // would resurrect it as a "Needs transcription" row on the next
            // launch (review C1). Genuine crash-orphans are still recovered;
            // only an explicit cancel deletes.
            try? FileManager.default.removeItem(at: finalized.recording.fileURL)
            lastFinalizedRecording = nil
        }
        // No graceful flush on cancel — user is aborting, partial
        // text doesn't matter.
        await endStreamingSession(graceful: false)

        invalidateGenerationIfCurrent(token)
    }

    // MARK: - Streaming option wiring

    /// Bring up the streaming pipeline alongside the batch capture.
    /// - Sets the partial store's session token so late callbacks
    ///   from a prior session can't bleed into this one.
    /// - Wires the audio capture's streaming sink so each converted
    ///   16 kHz mono Float32 chunk reaches the active streaming engine.
    /// - Starts the streaming transcriber with a closure that
    ///   forwards partials into the store with the same token.
    /// Best-effort — failures degrade silently to batch-only delivery
    /// (the pill simply doesn't show streaming text). Batch is the
    /// authoritative source.
    ///
    /// The sink calls `enqueue(samples:)` synchronously — it is
    /// `nonisolated` on the actor and yields straight into a per-session
    /// AsyncStream. Spawning a `Task { await actor.feed(...) }` per
    /// chunk would re-order audio at the actor entry point because Swift
    /// doesn't guarantee FIFO when multiple Tasks await the same actor;
    /// scrambled audio prevents the EOU encoder from making progress and
    /// was the root cause of the ~30 s first-partial delay observed in
    /// the previous build.
    private func beginStreamingSession(token: Token, dual: DualPipelineTranscriber) async {
        let store = StreamingPartialStore.shared

        store.beginSession(token: token.generation)
        activeStreamingDual = dual
        activeStreamingGeneration = token.generation

        let publish: @Sendable (String, UInt64) -> Void = { text, generation in
            Task { @MainActor in
                StreamingPartialStore.shared.publish(text, token: generation)
            }
        }
        // Lazy-load consumer: returns immediately. The streaming engine
        // loads inside the consumer task; chunks yielded before load
        // completes accumulate in the unbounded AsyncStream and drain
        // once warm. No throwing path — load failures are logged and
        // the consumer task simply exits without firing partials.
        await dual.startStreaming(generation: token.generation, onPartial: publish)

        // Nemotron gate path only: spin up a streaming CTC vocab spotter and tee
        // the same audio to it, so its heavy log-prob passes run while the user
        // is still talking. `makeStreamingSpotter` returns nil when there's no
        // vocabulary, in which case the Nemotron path keeps using the one-shot.
        let ctc = dual.usesNemotronVocabGate
            ? await VocabularyRescorerHolder.shared.makeStreamingSpotter()
            : nil
        ctc?.begin()
        activeStreamingCtc = ctc

        // Wire sink BEFORE the caller starts capture so the very first
        // audio chunk flows through. `setStreamingSink` writes the
        // property synchronously; `configureAUHALWithTimeout` reads it
        // when AUHAL comes up.
        let sink: @Sendable ([Float]) -> Void = { samples in
            dual.enqueueStreaming(samples: samples)
            ctc?.enqueue(samples: samples)
        }
        await capture.setStreamingSink(sink)
    }

    /// Tear down the streaming pipeline. `graceful: true` flushes the
    /// trailing buffered samples through the EOU engine (ordering
    /// after `capture.stop` so we don't race late writer-queue
    /// buffers); `graceful: false` abandons immediately for cancel
    /// paths. Idempotent — safe to call on the v3 / JA path where
    /// `activeStreamingDual` is `nil`.
    ///
    /// Critically uses the *captured* `activeStreamingDual` rather
    /// than re-reading `holder.transcriber`. A mid-session
    /// `setPrimary` swap would change the holder's transcriber under
    /// us; without the captured reference, the downcast on cleanup
    /// would fail and the streaming engine that was actually started
    /// would leak (still running, still feeding the audio sink that
    /// will then be cleared by an unrelated session's setStreamingSink
    /// call). Capturing per session bounds the leak to "until the
    /// pipeline is cleared".
    private func endStreamingSession(graceful: Bool) async {
        guard let dual = activeStreamingDual,
              let generation = activeStreamingGeneration
        else { return }
        await capture.setStreamingSink(nil)
        let ctc = activeStreamingCtc
        activeStreamingCtc = nil
        if graceful {
            // Finish the Nemotron stream + the streaming CTC concurrently, then
            // hand the CTC payload to the Nemotron transcribe path (consumed in
            // `nemotronResult`). On cancel we just drop the CTC work.
            let t0 = Date()
            async let streamFinal: Double = {
                _ = await dual.finishStreaming()
                return Date().timeIntervalSince(t0)
            }()
            let payload = await ctc?.finish() ?? nil
            let ctcSeconds = Date().timeIntervalSince(t0)
            let streamSeconds = await streamFinal
            await ErrorLog.shared.info(
                component: "VoiceInputPipeline",
                message: "stop drain timing",
                context: ["streamFinish": String(format: "%.2f", streamSeconds),
                          "ctcFinish": String(format: "%.2f", ctcSeconds)]
            )
            // The stop watchdog may have abandoned this session mid-drain
            // (`abandonStreamingSession`) and a new one may own the state now.
            guard activeStreamingGeneration == generation else { return }
            await VocabularyRescorerHolder.shared.setPendingStreamedPayload(payload)
        } else {
            await dual.cancelStreaming(generation: generation)
            ctc?.cancel()
        }
        guard activeStreamingGeneration == generation else { return }
        detachStreamingSession()
    }

    /// Stop-watchdog cleanup for a session whose graceful drain hung. Clears
    /// the session state synchronously (so the next dictation starts clean)
    /// and cancels the Nemotron session, which ends its consumer. The sink
    /// was already cleared when the drain began; the streaming CTC spotter
    /// was handed to that drain and its payload is discarded by the
    /// generation check there.
    private func abandonStreamingSession(generation: UInt64) {
        guard activeStreamingGeneration == generation,
              let dual = activeStreamingDual
        else { return }
        detachStreamingSession()
        Task { await dual.cancelStreaming(generation: generation) }
    }

    private func detachStreamingSession() {
        activeStreamingDual = nil
        activeStreamingCtc = nil
        activeStreamingGeneration = nil
        StreamingPartialStore.shared.endSession()
    }

    func stillActive(_ token: Token) -> Bool {
        generationCounter == token.generation
    }

    var isTranscriberReady: Bool {
        get async {
            await transcriber.isReady
        }
    }

    func ensureTranscriberLoaded() async throws {
        try await transcriber.ensureLoaded()
    }

    /// Text + the gate's de-duped vocabulary corrections (Slice D). The
    /// corrections are carried alongside the text so the delivery bridge can
    /// hold the paste and ask for `askCandidate` ones.
    private struct TranscribeOutput {
        let text: String
        let corrections: [VocabularyRescorerHolder.UXCorrection]
        let disconnected: Bool
    }

    /// The stop-time watchdog exists to catch a HUNG model, not slow long
    /// audio. Batch models re-decode the full buffer at stop, and Nemotron
    /// still does when its streamed final can't be used (one-shot fallback),
    /// so the honest cost scales with length: Nemotron multilingual measured
    /// ~23–42 s for a 30-minute one-shot on an M2 Pro (~40–75× realtime),
    /// which a fixed 30 s budget killed. The budget also covers the
    /// streaming drain that precedes the final decode (one budget for the
    /// whole stop), since a model that hangs mid-drain would otherwise park
    /// the stop forever. Keep the 30 s floor for ordinary dictations and
    /// add a budget that assumes only 8× realtime, leaving headroom for
    /// slower chips and ANE contention.
    static func transcribeWatchdogSeconds(forAudioDuration duration: TimeInterval) -> Double {
        30 + max(0, duration) / 8
    }

    private func transcribe(recording: AudioRecording, token: Token) async throws -> TranscribeOutput {
        // True iff this session is running on the ACTIVE model (no Phase-5
        // transient fallback override). A successful transcription on the
        // active model proves it loaded fine — used to self-clear a stale
        // `repairState` (design self-heal Fix-a).
        let usedActiveModel = (sessionTranscriberOverride == nil)

        return try await withCheckedThrowingContinuation { continuation in
            let lock = NSLock()
            var hasResumed = false

            func resumeOnce(_ result: Result<TranscribeOutput, Error>) {
                lock.lock()
                defer { lock.unlock() }
                guard !hasResumed else { return }
                hasResumed = true
                switch result {
                case .success(let output):
                    continuation.resume(returning: output)
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }

            let watchdogSeconds = Self.transcribeWatchdogSeconds(forAudioDuration: recording.duration)
            transcribeWatchdog?.cancel()
            let watchdog = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: .seconds(watchdogSeconds))
                } catch {
                    return
                }
                guard let self, self.phaseMatches(token) else { return }
                self.log.warning("Transcribing watchdog fired after \(Int(watchdogSeconds)) s — invalidating token")
                // A hung drain still holds the streaming session; release it
                // so the next dictation starts clean.
                self.abandonStreamingSession(generation: token.generation)
                self.invalidateIfMatching(token)
                resumeOnce(.failure(PipelineError.transcribeFailed(TranscribeTimeoutError())))
            }
            transcribeWatchdog = watchdog

            Task {
                do {
                    let disconnected = try await self.drainStreamingAndCheckReady(token: token)
                    let transcriber = self.transcriber
                    // Only recorder-owned dictations own the shared provenance
                    // slot. Rewrite / Ask-Jot voice flows (other `Owner`s) run
                    // during a real dictation's async transform window, so they
                    // must NOT touch it — see `Transcriber.transcribe`.
                    let result = try await transcriber.transcribe(
                        recording.audio,
                        recordsProvenance: token.owner == .recorder
                    )
                    await MainActor.run {
                        self.cancelTranscribeWatchdog(watchdog)
                        guard self.phaseMatches(token) else {
                            resumeOnce(.failure(PipelineError.tokenStale))
                            return
                        }
                        self.phase = .idle
                        // Proven-healthy signal: a successful transcription on
                        // the ACTIVE model clears any stale `.failed` repair
                        // state so the failure pill never nags after the model
                        // is actually working (self-heal Fix-a).
                        if usedActiveModel {
                            self.holder.noteActiveModelHealthy()
                        }
                        resumeOnce(.success(TranscribeOutput(
                            text: result.text,
                            corrections: result.corrections,
                            disconnected: disconnected
                        )))
                    }
                } catch let error as PipelineError {
                    // From `drainStreamingAndCheckReady`, which already
                    // cleared the phase where needed.
                    await MainActor.run {
                        self.cancelTranscribeWatchdog(watchdog)
                        resumeOnce(.failure(error))
                    }
                } catch TranscriberError.audioTooShort {
                    await MainActor.run {
                        self.cancelTranscribeWatchdog(watchdog)
                        guard self.phaseMatches(token) else {
                            resumeOnce(.failure(PipelineError.tokenStale))
                            return
                        }
                        self.phase = .idle
                        resumeOnce(.failure(PipelineError.audioTooShort(recording.droppingSamples())))
                    }
                } catch TranscriberError.busy {
                    await MainActor.run {
                        self.cancelTranscribeWatchdog(watchdog)
                        guard self.phaseMatches(token) else {
                            resumeOnce(.failure(PipelineError.tokenStale))
                            return
                        }
                        self.phase = .idle
                        resumeOnce(.failure(PipelineError.transcribeBusy))
                    }
                } catch TranscriberError.modelMissing, TranscriberError.modelNotLoaded {
                    await MainActor.run {
                        self.cancelTranscribeWatchdog(watchdog)
                        guard self.phaseMatches(token) else {
                            resumeOnce(.failure(PipelineError.tokenStale))
                            return
                        }
                        self.phase = .idle
                        resumeOnce(.failure(PipelineError.modelMissing))
                    }
                } catch {
                    await MainActor.run {
                        self.cancelTranscribeWatchdog(watchdog)
                        guard self.phaseMatches(token) else {
                            resumeOnce(.failure(PipelineError.tokenStale))
                            return
                        }
                        self.phase = .idle
                        resumeOnce(.failure(PipelineError.transcribeFailed(error)))
                    }
                }
            }
        }
    }

    /// Cancels `watchdog`, and clears the slot only if it still holds it: a
    /// drain that finishes after the watchdog fired must not cancel the
    /// watchdog a newer session armed.
    private func cancelTranscribeWatchdog(_ watchdog: Task<Void, Never>) {
        watchdog.cancel()
        if transcribeWatchdog == watchdog {
            transcribeWatchdog = nil
        }
    }

    private func issueToken(owner: Owner) -> Token {
        generationCounter += 1
        return Token(owner: owner, generation: generationCounter)
    }

    private func phaseMatches(_ token: Token) -> Bool {
        switch phase {
        case .idle:
            false
        case .recording(let current, _):
            current == token
        case .transcribing(let current):
            current == token
        }
    }

    private func clearIfMatching(_ token: Token) {
        guard phaseMatches(token) else { return }
        clearPhase()
    }

    private func invalidateIfMatching(_ token: Token) {
        guard phaseMatches(token) else { return }
        generationCounter += 1
        clearPhase()
    }

    private func invalidateGenerationIfCurrent(_ token: Token) {
        guard stillActive(token) else { return }
        generationCounter += 1
        clearPhase()
    }

    private func clearPhase() {
        transcribeWatchdog?.cancel()
        transcribeWatchdog = nil
        disconnectListenerTask?.cancel()
        disconnectListenerTask = nil
        disconnectCallback = nil
        // Trim the disconnect ledger so it doesn't grow unboundedly. Keep
        // only the last 16 generations — enough for a controller still
        // racing to inspect a freshly-cancelled session.
        if disconnectedGenerations.count > 16 {
            disconnectedGenerations = Set(disconnectedGenerations.suffix(16))
        }
        // Drop the per-session transient transcriber so the next session
        // re-resolves against the (possibly now-healed) active model.
        sessionTranscriberOverride = nil
        phase = .idle
    }

    /// Read-and-clear accessor for the one-shot transient-fallback notice
    /// (Phase 5). `RecorderController` surfaces it as a pill `.notice(...)`
    /// after a successful delivery, the same way mic-fallback notices flow.
    func consumeTransientFallbackNotice() -> String? {
        let notice = lastTransientFallbackNotice
        if notice != nil { lastTransientFallbackNotice = nil }
        return notice
    }

    /// Async accessor for the active capture's fallback info — used by
    /// controllers after a successful delivery to decide whether to
    /// surface the "Recorded with system default" notice pill.
    func lastFallbackInfo() async -> AudioCaptureFallbackInfo? {
        await capture.lastFallbackInfo()
    }
}
