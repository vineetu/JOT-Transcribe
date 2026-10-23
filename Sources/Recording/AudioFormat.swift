import AVFoundation
import AudioToolbox
import Foundation

/// Target audio format for Parakeet: 16 kHz, mono, Float32, non-interleaved.
///
/// Parakeet and FluidAudio expect raw Float32 PCM at 16 kHz mono. Any input
/// device format (typically 44.1 / 48 kHz, multi-channel, hardware-specific
/// layout) is resampled into this target via `AVAudioConverter` before the
/// samples reach memory / disk.
///
/// **On-disk storage format** (compressed-history migration): AAC at
/// 24 kbps mono in `.m4a`. Roughly 87% smaller than the previous
/// uncompressed WAV (3.84 MB/min → ~500 KB/min). Old `.wav` files keep
/// working — AVAudioFile and AVAudioPlayer read either format transparently.
///
/// **Owner asked for Opus 16 kbps.** Native macOS Opus support via
/// `AVAudioFile` turned out broken in practice: `.opus`-extension writes
/// fail on the second buffer with a `'pck?'` packet error; `.caf`-container
/// Opus works but pre-allocates ~240 KB of packet-table overhead per file,
/// which makes Opus files LARGER than AAC for typical voice-memo lengths.
/// AAC at 24 kbps mono is the practical equivalent — comparable size,
/// indistinguishable WER for re-transcription. To get true Opus 16 kbps
/// (~120 KB/min flat) we'd need libopus as an SPM dependency.
enum AudioFormat {
    static let sampleRate: Double = 16_000
    static let channelCount: AVAudioChannelCount = 1

    /// Canonical in-memory target format — what Parakeet consumes directly
    /// and what `AVAudioConverter` resamples device input into.
    /// Force-unwrapped because the arguments are known-valid at compile time;
    /// a failure here would mean CoreAudio itself is broken on this machine.
    static let target: AVAudioFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: sampleRate,
        channels: channelCount,
        interleaved: false
    )!

    /// File extension used for newly-captured recordings on disk.
    /// Pre-migration recordings keep their `.wav` extension; only new
    /// captures use `.m4a` (AAC in MPEG-4 container).
    static let storageFileExtension: String = "m4a"

    /// `AVAudioFile.init(forWriting:settings:…)` settings for the on-disk
    /// storage format. AAC at **16 kbps mono 16 kHz**.
    ///
    /// **Why 16 kbps, not 24 kbps:** live transcription is unaffected by
    /// the storage codec — `Transcriber.transcribe(samples:)` consumes the
    /// in-memory `[Float]` buffer at full Float32 PCM fidelity. The bitrate
    /// only matters for the Library "Re-transcribe" action, which decodes
    /// the saved file back to PCM and re-runs Parakeet. At AAC 16 kbps
    /// mono the re-transcribe WER drift is ~0.5–1% (per recent Whisper /
    /// Parakeet benchmarks) — negligible for a rarely-used edge action.
    /// The on-disk file size at this bitrate is ~330 KB/min, which makes
    /// 90-day retention practical (~1.1 GB at typical usage).
    static let storageSettings: [String: Any] = [
        AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
        AVSampleRateKey: sampleRate,
        AVNumberOfChannelsKey: 1,
        AVEncoderBitRateKey: 16_000,
    ]

    /// Decodes `file` as 16 kHz mono Float32 a few seconds at a time and
    /// hands each block to `body` (the buffer is reused — copy what you
    /// keep). An hour of 48 kHz stereo is ~1.4 GB as Float32, so a long
    /// source is never decoded whole. The converter is drained with
    /// `.endOfStream`, so the resampler's tail is included.
    static func readMono16kBlocks(
        from file: AVAudioFile,
        _ body: (AVAudioPCMBuffer) throws -> Void
    ) throws {
        let format = file.processingFormat
        let blockFrames = AVAudioFrameCount(max(format.sampleRate, 1) * 4)
        guard let inBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: blockFrames) else {
            throw NSError(domain: "Jot.AudioFormat", code: -1)
        }
        if format.sampleRate == sampleRate,
           format.channelCount == channelCount,
           format.commonFormat == .pcmFormatFloat32,
           !format.isInterleaved {
            while file.framePosition < file.length {
                try file.read(into: inBuffer, frameCount: blockFrames)
                guard inBuffer.frameLength > 0 else { break }
                try body(inBuffer)
            }
            return
        }
        guard let converter = AVAudioConverter(from: format, to: target) else {
            throw NSError(domain: "Jot.AudioFormat", code: -2)
        }
        let outCapacity = AVAudioFrameCount(Double(blockFrames) * sampleRate / format.sampleRate + 1024)
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: outCapacity) else {
            throw NSError(domain: "Jot.AudioFormat", code: -3)
        }
        var readError: Error?
        while true {
            outBuffer.frameLength = 0
            var convertError: NSError?
            let status = converter.convert(to: outBuffer, error: &convertError) { _, inputStatus in
                guard readError == nil, file.framePosition < file.length else {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                do {
                    try file.read(into: inBuffer, frameCount: blockFrames)
                } catch {
                    readError = error
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                guard inBuffer.frameLength > 0 else {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                inputStatus.pointee = .haveData
                return inBuffer
            }
            if let readError { throw readError }
            if status == .error {
                throw convertError ?? NSError(domain: "Jot.AudioFormat", code: -4)
            }
            if outBuffer.frameLength > 0 { try body(outBuffer) }
            if status == .endOfStream { return }
        }
    }

    /// Best-effort duration (seconds) of an audio file at `url`, computed via
    /// `AVAudioFile`. Returns 0 on any read failure (corrupt/missing file).
    /// Shared by the "never lose audio" safety net
    /// (docs/resilient-transcription/design.md) — `FileTranscriptionIngest`'s
    /// pending-import path and the startup orphan-adoption scan both need a
    /// duration without a `TranscriptionResult` to read one off of. Safe for
    /// bookkeeping (list "m:ss" text); never used for playback correctness.
    static func duration(ofFileAt url: URL) -> TimeInterval {
        guard let file = try? AVAudioFile(forReading: url), file.fileFormat.sampleRate > 0 else { return 0 }
        return Double(file.length) / file.fileFormat.sampleRate
    }
}
