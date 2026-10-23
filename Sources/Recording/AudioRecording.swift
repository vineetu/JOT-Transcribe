import Foundation

/// A completed audio capture: the 16 kHz mono Float32 audio plus the
/// compressed file written alongside it on disk.
///
/// The audio is a `CapturedSamples` — live captures spool it to a temp file
/// instead of RAM, so a long session doesn't hold its whole buffer resident
/// (~3.8 MB per minute). `fileURL` is the persisted (lossy) recording used
/// by Library playback / re-transcribe; the spool is the exact decode input.
public struct AudioRecording: Sendable {
    public let audio: CapturedSamples
    public let fileURL: URL
    public let duration: TimeInterval
    public let createdAt: Date

    public init(audio: CapturedSamples, fileURL: URL, duration: TimeInterval, createdAt: Date) {
        self.audio = audio
        self.fileURL = fileURL
        self.duration = duration
        self.createdAt = createdAt
    }

    public init(samples: [Float], fileURL: URL, duration: TimeInterval, createdAt: Date) {
        self.init(audio: CapturedSamples(samples), fileURL: fileURL, duration: duration, createdAt: createdAt)
    }

    /// Reads the full buffer into memory. Prefer passing `audio` through to
    /// `Transcribing.transcribe(_:recordsProvenance:)`, which loads only when
    /// the decode actually needs the samples.
    public func loadSamples() throws -> [Float] { try audio.load() }

    /// The same recording with its audio released. Everything after
    /// transcription (persisting the row, pending/failed recovery, delivery)
    /// works from `fileURL`; holding the audio past the decode kept a whole
    /// session's buffer around until the next one. The spool file is deleted
    /// once nothing references it.
    public func droppingSamples() -> AudioRecording {
        AudioRecording(audio: CapturedSamples([]), fileURL: fileURL, duration: duration, createdAt: createdAt)
    }
}

/// 16 kHz mono Float32 audio, either in memory or spooled to a raw temp file
/// (native-endian Float32, no header). A spool file is owned by this object
/// and deleted when it is released.
public final class CapturedSamples: @unchecked Sendable {
    public let count: Int
    private let inMemory: [Float]?
    private let spoolURL: URL?

    public init(_ samples: [Float]) {
        count = samples.count
        inMemory = samples
        spoolURL = nil
    }

    fileprivate init(spoolURL: URL, count: Int) {
        self.count = count
        inMemory = nil
        self.spoolURL = spoolURL
    }

    deinit {
        if let spoolURL { try? FileManager.default.removeItem(at: spoolURL) }
    }

    public func load() throws -> [Float] {
        if let inMemory { return inMemory }
        guard let spoolURL, count > 0 else { return [] }
        let handle = try FileHandle(forReadingFrom: spoolURL)
        defer { try? handle.close() }
        let byteCount = count * MemoryLayout<Float>.size
        var readError: Error?
        let samples = [Float](unsafeUninitializedCapacity: count) { buffer, initialized in
            initialized = 0
            do {
                guard let data = try handle.read(upToCount: byteCount), data.count == byteCount else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                _ = data.copyBytes(to: buffer)
                initialized = count
            } catch {
                readError = error
            }
        }
        if let readError { throw readError }
        return samples
    }
}

/// Write side of a live capture's audio: appends converted chunks to a temp
/// file. Falls back to memory if the file can't be created or written, so a
/// full disk never loses a dictation. Not thread-safe — the capture's writer
/// queue owns it.
final class CapturedSamplesSpool {
    private static let filePrefix = "jot-capture-"

    private var handle: FileHandle?
    private var url: URL?
    private var memory: [Float] = []
    private var spooledCount = 0

    init() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(Self.filePrefix)\(UUID().uuidString).f32")
        if FileManager.default.createFile(atPath: url.path, contents: nil),
           let handle = try? FileHandle(forWritingTo: url) {
            self.url = url
            self.handle = handle
        }
    }

    deinit {
        try? handle?.close()
        if let url { try? FileManager.default.removeItem(at: url) }
    }

    func append(_ samples: UnsafeBufferPointer<Float>) {
        if let handle {
            do {
                try handle.write(contentsOf: Data(buffer: samples))
                spooledCount += samples.count
                return
            } catch {
                // Disk write failed: move what's spooled into memory and
                // continue there.
                try? handle.close()
                self.handle = nil
                if let url, let spooled = try? CapturedSamples(spoolURL: url, count: spooledCount).load() {
                    memory = spooled
                }
                self.url = nil
            }
        }
        memory.append(contentsOf: samples)
    }

    /// Ends writing and hands the audio (and the spool file's ownership) over.
    func finish() -> CapturedSamples {
        guard let handle, let url else { return CapturedSamples(memory) }
        try? handle.close()
        self.handle = nil
        self.url = nil
        return CapturedSamples(spoolURL: url, count: spooledCount)
    }

    /// Spool files left behind by a crash mid-recording. A live session
    /// writes its spool every few milliseconds, so only files untouched for
    /// ten minutes are removed — another running Jot (e.g. a replay harness)
    /// may be recording right now.
    static func removeStaleFiles() {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
        let cutoff = Date().addingTimeInterval(-600)
        for name in names where name.hasPrefix(filePrefix) {
            let url = dir.appendingPathComponent(name)
            let modified = (try? fm.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
            if let modified, modified < cutoff { try? fm.removeItem(at: url) }
        }
    }
}
