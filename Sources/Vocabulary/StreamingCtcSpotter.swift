import FluidAudio
import Foundation

/// Streams the CTC keyword-spotter's expensive log-prob computation ACROSS the
/// recording instead of one-shotting it after stop, so the 2–3 s spotter pass
/// is mostly done by the time the user stops talking.
///
/// FluidAudio's `spotKeywordsWithLogProbs` is one-shot, but its internal
/// `computeLogProbsChunked` processes audio in **independent** 15 s chunks
/// (`maxModelSamples`) with a 2 s overlap (`chunkOverlapSamples`), concatenating
/// per-chunk log-probs with a log-sum-exp overlap average. We replicate that
/// exact chunking here using only PUBLIC FluidAudio API:
///   - per chunk → `spotKeywordsWithLogProbs(chunk)` exposes `.logProbs` +
///     `.frameDuration` (we discard its detections),
///   - at stop → `spotKeywordsFromLogProbs(accumulated)` runs the cheap DP.
/// Because the chunk boundaries + overlap merge match FluidAudio exactly, the
/// final log-probs (and thus detections) are **identical** to the one-shot —
/// for clips under 15 s it's literally a single chunk, i.e. the same call. The
/// only difference is *when* the heavy chunks run: during recording, not after.
///
/// A `class` with a lock-based continuation (mirroring
/// `NemotronStreamingTranscriber`) so `enqueue` never hops an actor on the
/// audio thread; the consumer task serializes chunk processing in order.
final class StreamingCtcSpotter: @unchecked Sendable {

    // FluidAudio chunking constants (public: ASRConstants / CtcKeywordSpotter).
    private static let chunkSize = ASRConstants.maxModelSamples       // 240_000 (15 s @ 16 kHz)
    private static let overlapSamples = 32_000                        // 2 s
    private static var stride: Int { chunkSize - overlapSamples }     // 208_000

    private let spotter: CtcKeywordSpotter
    private let vocabulary: CustomVocabularyContext
    private let log = ErrorLog.shared

    private let box = CtcContinuationBox()
    private var consumerTask: Task<Void, Never>?

    // Consumer-owned state (only touched inside `consumerTask`).
    /// Audio not yet covered by a processed chunk: samples from `bufferStart`
    /// on. Older audio is dropped — a chunk never reaches back before
    /// `nextChunkStart` — so this stays ~15 s instead of the whole session.
    private var buffer: [Float] = []
    private var bufferStart = 0
    private var totalSamples = 0
    private var nextChunkStart = 0
    /// Log-probs not yet handed to `wordSpot`: only the trailing overlap,
    /// which the next chunk's log-sum-exp merge may still revise. Everything
    /// before it is final and consumed immediately, so the session's log-probs
    /// are never held in full.
    private var accumulated: [[Float]] = []
    private var hasProcessedChunk = false
    private var frameDuration: Double = 0
    private var wordSpot: StreamingCtcWordSpot
    #if DEBUG
    /// `JOT_CTC_VERIFY=1`: also keep every final frame and check the streamed
    /// detections against FluidAudio's one-shot search at `finish()`.
    private let verify = ProcessInfo.processInfo.environment["JOT_CTC_VERIFY"] == "1"
    private var verifyFrames: [[Float]] = []
    #endif
    /// True if any chunk inference threw — finish() then falls back to a clean
    /// one-shot so a streaming bug can never corrupt detections.
    private var failed = false

    init(spotter: CtcKeywordSpotter, vocabulary: CustomVocabularyContext) {
        self.spotter = spotter
        self.vocabulary = vocabulary
        self.wordSpot = StreamingCtcWordSpot(vocabulary: vocabulary)
    }

    /// Begin consuming. Call once before the first `enqueue`.
    func begin() {
        var holder: AsyncStream<[Float]>.Continuation!
        let stream = AsyncStream<[Float]>(bufferingPolicy: .unbounded) { holder = $0 }
        box.set(holder)
        consumerTask = Task.detached { [weak self] in
            guard let self else { return }
            for await samples in stream {
                if Task.isCancelled { break }
                await self.ingest(samples)
            }
        }
    }

    /// Feed audio (16 kHz mono). Safe to call from the audio thread — no await.
    nonisolated func enqueue(samples: [Float]) {
        guard !samples.isEmpty else { return }
        box.yield(samples)
    }

    /// Stop, process the final (partial) chunk, and run the cheap keyword DP.
    /// Returns the same `SpotPayload` the one-shot would, or `nil` if streaming
    /// failed (caller falls back to the one-shot `spotDetections`).
    func finish() async -> VocabularyRescorerHolder.SpotPayload? {
        box.finish()
        await drainConsumer()
        if failed { return nil }

        // Final chunk: [nextChunkStart, end] — mirrors computeLogProbsChunked's
        // terminating chunk (end >= total). Skip only if the last full chunk
        // already reached the end.
        if nextChunkStart < totalSamples {
            let tail = Array(buffer[(nextChunkStart - bufferStart)...])
            do {
                try await processChunk(tail)
            } catch {
                await log.warn(
                    component: "StreamingCtcSpotter",
                    message: "final chunk failed; falling back to one-shot",
                    context: ["error": ErrorLog.redactedAppleError(error)])
                return nil
            }
        }
        buffer = []
        // Nothing follows, so the held overlap frames are final too.
        consumeFinalFrames(keeping: 0)

        guard wordSpot.frameCount > 0, frameDuration > 0 else {
            // No usable frames (e.g. empty/too-short audio) — treat as no
            // detections rather than forcing a redundant one-shot.
            return VocabularyRescorerHolder.SpotPayload(
                detections: [],
                totalAudioDuration: TimeInterval(totalSamples) / 16_000)
        }

        let detections = wordSpot.finish(frameDuration: frameDuration)
        #if DEBUG
        if verify { await verifyAgainstOneShot(detections) }
        #endif
        return VocabularyRescorerHolder.makeSpotPayload(
            detections: detections,
            vocabulary: vocabulary,
            totalSamples: totalSamples)
    }

    #if DEBUG
    private func verifyAgainstOneShot(_ streamed: [CtcKeywordSpotter.KeywordDetection]) async {
        let oneShot = spotter.spotKeywordsFromLogProbs(
            logProbs: verifyFrames,
            frameDuration: frameDuration,
            customVocabulary: vocabulary,
            minScore: nil
        ).detections
        func key(_ d: CtcKeywordSpotter.KeywordDetection) -> String {
            "\(d.term.text)|\(d.score.bitPattern)|\(d.startFrame)|\(d.endFrame)|\(d.totalFrames)"
        }
        let match = streamed.map(key) == oneShot.map(key)
        await log.info(
            component: "StreamingCtcSpotter",
            message: match ? "verify: streamed == one-shot" : "verify: MISMATCH",
            context: ["streamed": "\(streamed.count)", "oneShot": "\(oneShot.count)",
                      "frames": "\(verifyFrames.count)"])
        assert(match, "streamed CTC detections differ from the one-shot search")
    }
    #endif

    func cancel() {
        box.finish()
        consumerTask?.cancel()
        consumerTask = nil
    }

    // MARK: - Consumer

    private func ingest(_ samples: [Float]) async {
        guard !failed else { return }
        buffer.append(contentsOf: samples)
        totalSamples += samples.count
        // Process every full, NON-final chunk that's now available. A chunk is
        // safe to process the moment `chunkSize` samples past its start exist;
        // the terminating (possibly-partial) chunk is handled in `finish()`.
        while totalSamples >= nextChunkStart + Self.chunkSize {
            let from = nextChunkStart - bufferStart
            let chunk = Array(buffer[from..<(from + Self.chunkSize)])
            do {
                try await processChunk(chunk)
            } catch {
                failed = true
                await log.warn(
                    component: "StreamingCtcSpotter",
                    message: "chunk failed; will fall back to one-shot at finish",
                    context: ["error": ErrorLog.redactedAppleError(error)])
                return
            }
            nextChunkStart += Self.stride
            // No later chunk starts before `nextChunkStart`.
            buffer.removeFirst(nextChunkStart - bufferStart)
            bufferStart = nextChunkStart
        }
    }

    private var overlapFrames: Int {
        frameDuration > 0 ? Int(Double(Self.overlapSamples) / 16_000 / frameDuration) : 0
    }

    /// Hand every frame the next chunk can no longer revise to the search,
    /// keeping the trailing `keeping` frames (the overlap the next merge reads).
    private func consumeFinalFrames(keeping: Int) {
        let finalCount = max(0, accumulated.count - keeping)
        guard finalCount > 0 else { return }
        for frame in accumulated[..<finalCount] {
            wordSpot.consume(frame: frame)
            #if DEBUG
            if verify { verifyFrames.append(frame) }
            #endif
        }
        accumulated.removeFirst(finalCount)
    }

    /// Run one chunk through the spotter for its log-probs and merge into the
    /// accumulator with FluidAudio's overlap log-sum-exp average.
    private func processChunk(_ chunk: [Float]) async throws {
        let r = try await spotter.spotKeywordsWithLogProbs(
            audioSamples: chunk, customVocabulary: vocabulary, minScore: nil)
        let logProbs = r.logProbs
        guard !logProbs.isEmpty else { return }
        if frameDuration == 0 { frameDuration = r.frameDuration }
        defer {
            hasProcessedChunk = true
            consumeFinalFrames(keeping: overlapFrames)
        }

        if !hasProcessedChunk || accumulated.isEmpty {
            accumulated.append(contentsOf: logProbs)
            return
        }
        let overlapCount = min(self.overlapFrames, accumulated.count, logProbs.count)
        if overlapCount > 0 {
            let base = accumulated.count - overlapCount
            for i in 0..<overlapCount {
                accumulated[base + i] = Self.mergeOverlapFrame(
                    existing: accumulated[base + i], incoming: logProbs[i])
            }
        }
        if overlapCount < logProbs.count {
            accumulated.append(contentsOf: logProbs.suffix(from: overlapCount))
        }
    }

    /// Verbatim port of FluidAudio's `mergeOverlapFrame` (log-sum-exp average).
    private static func mergeOverlapFrame(existing: [Float], incoming: [Float]) -> [Float] {
        let v = min(existing.count, incoming.count)
        if v == 0 { return existing }
        let log2: Float = 0.69314718
        var out = [Float](repeating: 0, count: v)
        for j in 0..<v {
            let a = existing[j], b = incoming[j]
            let m = max(a, b)
            out[j] = m == -Float.infinity ? -Float.infinity
                : m + logf(expf(a - m) + expf(b - m)) - log2
        }
        return out
    }

    private func drainConsumer() async {
        guard let task = consumerTask else { return }
        consumerTask = nil
        await task.value
    }
}

private final class CtcContinuationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncStream<[Float]>.Continuation?
    func set(_ c: AsyncStream<[Float]>.Continuation?) {
        lock.lock(); let prev = continuation; continuation = c; lock.unlock(); prev?.finish()
    }
    func yield(_ samples: [Float]) {
        lock.lock(); let c = continuation; lock.unlock(); c?.yield(samples)
    }
    func finish() {
        lock.lock(); let c = continuation; continuation = nil; lock.unlock(); c?.finish()
    }
}
