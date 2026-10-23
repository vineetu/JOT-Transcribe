import AVFoundation
import Combine
import Foundation
import os

@MainActor
public final class AmplitudePublisher: ObservableObject {
    @Published private(set) var history: [Float] = Array(repeating: 0, count: 24)

    func append(rms: Float) {
        // Store the instantaneous level per slot. An earlier implementation
        // pushed values through a peak follower (`max(rms, peak * 0.8)`),
        // which ratcheted upward during sustained speech and hid valleys —
        // the line only ever climbed. Raw rms preserves per-syllable peaks
        // AND the troughs between them, which is what the waveform is for.
        let clamped = min(max(rms, 0), 1)
        history.removeFirst()
        history.append(clamped)
    }

    func reset() {
        _ = inbox.drain()
        history = Array(repeating: 0, count: 24)
    }

    /// Levels posted from the audio render thread, applied to `history` in
    /// one batch at most ~30 times a second. The render callback runs ~90
    /// times a second; spawning a main-actor Task and republishing `history`
    /// for each one re-rendered the pill at that rate. Same slots, same
    /// waveform — just fewer redraws and no allocation per callback.
    nonisolated let inbox = LevelInbox()

    /// Real-time safe apart from the occasional main-queue hop (one per
    /// batch). Callable from any thread.
    nonisolated func post(rms: Float) {
        guard inbox.push(rms) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(33)) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let levels = self.inbox.drain()
                guard !levels.isEmpty else { return }
                var next = self.history
                for level in levels { next.removeFirst(); next.append(min(max(level, 0), 1)) }
                self.history = next
            }
        }
    }

    nonisolated static func rms(from buffer: AVAudioPCMBuffer) -> Float {
        guard
            buffer.frameLength > 0,
            let channelData = buffer.floatChannelData
        else {
            return 0
        }

        let samples = UnsafeBufferPointer(start: channelData[0], count: Int(buffer.frameLength))
        let meanSquare = samples.reduce(Float.zero) { partial, sample in
            partial + sample * sample
        } / Float(buffer.frameLength)
        let rms = sqrt(meanSquare)
        let dbfs = 20 * log10(max(rms, 1e-7))
        // Map -50..-15 dBFS to 0..1. Typical conversational speech sits around
        // -30 to -15 dBFS, so this puts normal voice at 0.55..1.0. Paired with
        // a sqrt power curve in the renderer, quiet phonemes still register
        // visibly instead of flatlining near the midline.
        let normalized = (dbfs + 50) / 35
        return min(max(normalized, 0), 1)
    }
}

/// Lock-guarded hand-off of meter levels from the render thread. Holds at
/// most `capacity` pending levels (older ones are dropped — the waveform
/// only shows the last 24 anyway). Storage is preallocated.
final class LevelInbox: @unchecked Sendable {
    private static let capacity = 24
    private let lock = OSAllocatedUnfairLock()
    private var pending = [Float](repeating: 0, count: LevelInbox.capacity)
    private var count = 0
    private var start = 0
    private var drainScheduled = false

    /// Returns true when the caller should schedule a drain.
    func push(_ level: Float) -> Bool {
        lock.withLock {
            if count == Self.capacity {
                start = (start + 1) % Self.capacity
                count -= 1
            }
            pending[(start + count) % Self.capacity] = level
            count += 1
            if drainScheduled { return false }
            drainScheduled = true
            return true
        }
    }

    func drain() -> [Float] {
        lock.withLock {
            let out = (0..<count).map { pending[(start + $0) % Self.capacity] }
            count = 0
            start = 0
            drainScheduled = false
            return out
        }
    }
}
