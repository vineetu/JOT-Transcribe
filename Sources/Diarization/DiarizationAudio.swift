@preconcurrency import AVFoundation
import Foundation

/// Shared "decode a recording's audio file to 16 kHz mono Float32" helper.
/// Recordings on disk are `.m4a` (AAC) with some legacy `.wav` rows
/// (`RecordingStore.audioURL(for:)`); `AVAudioFile` reads either natively.
enum DiarizationAudio {
    /// `nonisolated` — safe to call from a detached task off the main
    /// actor; touches no shared mutable state. Decodes block-wise
    /// (`AudioFormat.readMono16kBlocks`), so only the result is held.
    nonisolated static func readMono16kFloat(url: URL) throws -> [Float] {
        try Transcriber.readMono16kFloat(file: AVAudioFile(forReading: url))
    }
}
