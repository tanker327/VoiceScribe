import Foundation

/// A streaming STT connection that lives for one recording: `ContentView` creates it at Record,
/// hands it every PCM16 chunk, and calls `finish` after Stop (or `cancel` on Abort, Clear or close).
/// `DeepgramStream` and `EkkoStream` conform.
@MainActor
protocol LiveTranscriptionStream: AnyObject {
    /// Called with the transcript so far whenever a result arrives.
    var onUpdate: ((TranscriptAccumulator) -> Void)? { get set }
    /// Opens the connection. Audio sent before it opens is buffered.
    func connect()
    /// Sends one 16 kHz mono PCM16 chunk, or buffers it until the connection opens.
    func send(_ chunk: Data)
    /// Ends the stream after Stop and returns the text. If the stream failed, the recording at
    /// `fallbackFile` is uploaded instead (each provider decides when that is worth trying).
    func finish(fallbackFile: URL) async throws -> String
    /// Drops the stream without waiting for results.
    func cancel()
}

extension DeepgramStream: LiveTranscriptionStream {}
