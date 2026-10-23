import FluidAudio
import Foundation

/// Frame-by-frame port of FluidAudio's CTC keyword search
/// (`CtcKeywordSpotter.spotKeywordsFromLogProbs` → `CtcDPAlgorithm
/// .ctcWordSpotMultiple` / `fillDPTable`, which are internal to FluidAudio).
///
/// Why: the one-shot search needs the whole session's log-probs in memory —
/// 1025 floats per CTC frame, hundreds of MB for a long dictation — plus a
/// `(T+1) × (2N+1)` table per term. The recurrence only ever reads the previous
/// frame's row, so this keeps one row per term and consumes each frame once,
/// as soon as it is final. Candidate selection needs one frame of look-ahead
/// (the local-max test), which `pending` provides.
///
/// Same arithmetic, in the same order, as FluidAudio's code, so the detections
/// are identical — DEBUG builds check that against the one-shot search
/// (`StreamingCtcSpotter`, `JOT_CTC_VERIFY=1`). If FluidAudio's DP changes,
/// this must change with it.
struct StreamingCtcWordSpot {

    private enum Symbol { case blank, token(Int), wildcard }

    private struct TermState {
        let term: CustomVocabularyTerm
        let symbols: [Symbol]
        let canSkip: [Bool]
        let tokenCount: Int
        let normFactor: Float
        let minScore: Float
        // Row t of the expanded DP (`dpI`, `startI`, `lastTokI`).
        var dp: [Float]
        var start: [Int]
        var lastTok: [Int]
        /// Projected `dp[t][N]` for the last frame not yet judged, with its
        /// start / last-match frames (the local-max test needs frame t+1).
        var pending: (t: Int, score: Float, start: Int, lastMatch: Int)?
        /// Normalized score of the frame before `pending` (`dp[t-1][N] / norm`).
        var prevNormalized: Float = -Float.greatestFiniteMagnitude
        var candidates: [(score: Float, startFrame: Int, endFrame: Int)] = []
        /// Running best over t ∈ N...T for the no-local-max fallback.
        var best: (score: Float, start: Int, lastMatch: Int)?
    }

    private static let neg = -Float.greatestFiniteMagnitude
    private let blankId = ContextBiasingConstants.defaultBlankId
    private var terms: [TermState] = []
    /// Frames consumed so far (`T` once finished).
    private(set) var frameCount = 0

    init(vocabulary: CustomVocabularyContext, minScore: Float? = nil) {
        for term in vocabulary.terms {
            guard term.text.count >= vocabulary.minTermLength else { continue }
            guard let ids = term.ctcTokenIds ?? term.tokenIds, !ids.isEmpty else { continue }
            let tokenCount = ids.count
            let threshold: Float = minScore.map { base in
                let extra = max(0, tokenCount - ContextBiasingConstants.baselineTokenCountForThreshold)
                return base - Float(extra) * ContextBiasingConstants.thresholdRelaxationPerToken
            } ?? ContextBiasingConstants.defaultMinSpotterScore

            var symbols: [Symbol] = []
            for id in ids {
                symbols.append(.blank)
                symbols.append(id == ContextBiasingConstants.wildcardTokenId ? .wildcard : .token(id))
            }
            symbols.append(.blank)
            let canSkip = symbols.indices.map { Self.canSkipBlank(symbols, at: $0) }
            let wildcardFree = ids.filter { $0 != ContextBiasingConstants.wildcardTokenId }.count

            var dp = Array(repeating: Self.neg, count: symbols.count)
            dp[0] = 0   // free start: row t = 0
            terms.append(TermState(
                term: term,
                symbols: symbols,
                canSkip: canSkip,
                tokenCount: tokenCount,
                normFactor: wildcardFree > 0 ? Float(wildcardFree) : 1.0,
                minScore: threshold,
                dp: dp,
                start: Array(repeating: 0, count: symbols.count),
                lastTok: Array(repeating: 0, count: symbols.count)
            ))
        }
    }

    /// Consume one final CTC frame (log-probs over the vocabulary).
    mutating func consume(frame: [Float]) {
        frameCount += 1
        let t = frameCount
        for i in terms.indices {
            step(&terms[i], frame: frame, t: t)
        }
    }

    /// Finish the search and return detections in the one-shot's order
    /// (vocabulary order; within a term, sorted and overlap-merged).
    mutating func finish(frameDuration: Double) -> [CtcKeywordSpotter.KeywordDetection] {
        let total = frameCount
        guard total > 0 else { return [] }
        var results: [CtcKeywordSpotter.KeywordDetection] = []
        for i in terms.indices {
            var state = terms[i]
            guard total >= state.tokenCount else { continue }
            // The last frame has no successor: next = -greatest.
            if let p = state.pending {
                judge(&state, pending: p, nextNormalized: Self.neg)
            }
            var candidates = state.candidates
            if candidates.isEmpty, let best = state.best, best.score >= state.minScore {
                candidates.append((score: best.score, startFrame: best.start, endFrame: best.lastMatch))
            }
            for c in Self.mergeOverlaps(candidates) {
                results.append(CtcKeywordSpotter.KeywordDetection(
                    term: state.term,
                    score: c.score,
                    totalFrames: total,
                    startFrame: c.startFrame,
                    endFrame: c.endFrame,
                    startTime: TimeInterval(c.startFrame) * frameDuration,
                    endTime: TimeInterval(c.endFrame) * frameDuration
                ))
            }
        }
        return results
    }

    // MARK: - DP (mirrors CtcDPAlgorithm.fillDPTable)

    private func step(_ s: inout TermState, frame: [Float], t: Int) {
        let n = s.symbols.count
        var dp = Array(repeating: Self.neg, count: n)
        var start = Array(repeating: 0, count: n)
        var lastTok = Array(repeating: 0, count: n)
        dp[0] = 0
        start[0] = t
        for idx in 1..<n {
            let sym = s.symbols[idx]
            let isWildcard: Bool
            let isToken: Bool
            let emit: Float
            switch sym {
            case .blank:
                isWildcard = false; isToken = false
                emit = blankId >= 0 && blankId < frame.count ? frame[blankId] : 0
            case .token(let id):
                isWildcard = false; isToken = true
                emit = id >= 0 && id < frame.count ? frame[id] : -Float.greatestFiniteMagnitude
            case .wildcard:
                isWildcard = true; isToken = false
                emit = 0
            }
            let added: Float = isWildcard ? 0 : emit

            let stay = s.dp[idx]
            let advance = s.dp[idx - 1]
            let skipBlank = s.canSkip[idx] ? s.dp[idx - 2] : Self.neg

            var bestPred = stay
            var predKind = 0
            if advance > bestPred { bestPred = advance; predKind = 1 }
            if skipBlank > bestPred { bestPred = skipBlank; predKind = 2 }

            if bestPred <= Self.neg / 2 {
                dp[idx] = Self.neg
                continue
            }
            dp[idx] = bestPred + added
            let isMatchFrame = isToken || isWildcard
            switch predKind {
            case 0:
                start[idx] = s.start[idx]
                lastTok[idx] = isMatchFrame ? t : s.lastTok[idx]
            case 1:
                start[idx] = idx == 1 ? t - 1 : s.start[idx - 1]
                lastTok[idx] = isMatchFrame ? t : s.lastTok[idx - 1]
            default:
                start[idx] = s.start[idx - 2]
                lastTok[idx] = isMatchFrame ? t : s.lastTok[idx - 2]
            }
        }
        s.dp = dp
        s.start = start
        s.lastTok = lastTok

        // Project to the public dp[t][N] (token vs. trailing-blank state).
        let N = s.tokenCount
        let sTok = 2 * N - 1, sBlank = 2 * N
        let scTok = sTok < n ? dp[sTok] : Self.neg
        let scBlank = sBlank < n ? dp[sBlank] : Self.neg
        let projected: (score: Float, start: Int, lastMatch: Int) = scTok >= scBlank
            ? (scTok, start[sTok], lastTok[sTok])
            : (scBlank, start[sBlank], lastTok[sBlank])

        // Candidate loop of ctcWordSpotMultiple runs over t ∈ N...T.
        guard t >= N else { return }
        let normalized = projected.score / s.normFactor
        if s.best == nil || normalized > s.best!.score {
            s.best = (normalized, projected.start, projected.lastMatch)
        }
        if let p = s.pending {
            judge(&s, pending: p, nextNormalized: normalized)
        }
        s.pending = (t, projected.score, projected.start, projected.lastMatch)
    }

    /// The local-max / threshold test for frame `pending.t`, now that frame
    /// t+1 is known. `prevNormalized` is `-greatest` for t == N, exactly as
    /// the one-shot treats the first candidate frame.
    private func judge(
        _ s: inout TermState,
        pending p: (t: Int, score: Float, start: Int, lastMatch: Int),
        nextNormalized: Float
    ) {
        let normalized = p.score / s.normFactor
        let prev = p.t > s.tokenCount ? s.prevNormalized : Self.neg
        if normalized >= prev && normalized > nextNormalized && normalized >= s.minScore {
            s.candidates.append((score: normalized, startFrame: p.start, endFrame: p.lastMatch))
        }
        s.prevNormalized = normalized
    }

    // MARK: - Helpers (mirror CtcDPAlgorithm)

    private static func canSkipBlank(_ s: [Symbol], at idx: Int) -> Bool {
        guard idx >= 2 else { return false }
        switch s[idx] {
        case .blank:
            return false
        case .token(let cur):
            if case .token(let prev) = s[idx - 2], prev == cur { return false }
            return true
        case .wildcard:
            if case .wildcard = s[idx - 2] { return false }
            return true
        }
    }

    private static func mergeOverlaps(
        _ candidates: [(score: Float, startFrame: Int, endFrame: Int)]
    ) -> [(score: Float, startFrame: Int, endFrame: Int)] {
        let sorted = candidates.sorted { $0.startFrame < $1.startFrame }
        var merged: [(score: Float, startFrame: Int, endFrame: Int)] = []
        for candidate in sorted {
            if let last = merged.last {
                if candidate.startFrame <= last.endFrame {
                    var best = candidate.score > last.score ? candidate : last
                    best.endFrame = max(last.endFrame, candidate.endFrame)
                    merged[merged.count - 1] = best
                } else {
                    merged.append(candidate)
                }
            } else {
                merged.append(candidate)
            }
        }
        return merged
    }
}
