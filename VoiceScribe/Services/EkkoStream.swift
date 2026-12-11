import Foundation

/// One live Ekko dictation over `ws://<host>:<port>/v1/stream`: text while the user talks.
///
/// Protocol (Ekko 1.0.0 usage manual, Operator record `9dl6fh5dzm72`): the first frame is the JSON
/// `start` message, then binary 16 kHz mono PCM16 frames of 20–100 ms, then `{"type":"stop"}`. The
/// server pushes `partial` (replaces the current sentence) and `final` (the sentence is done) per
/// sentence number `utt`, and after `stop` finalizes the last sentence and closes with code 1000.
/// Errors come as `{"type":"error","code":…}` followed by a close (1008).
///
/// The microphone starts without waiting for the handshake: chunks wait in `pendingAudio` until the
/// socket opens, then follow the `start` message in order.
///
/// Streamed text is used only when `stop` is followed by a clean close. Any other ending (an error
/// frame, a refused handshake, a dropped connection, an early close, or no close within
/// `finishTimeout` of Stop) uploads the recorded WAV instead (`docs/decisions.md` D-002). The
/// recording is never aborted because of the stream.
@MainActor
final class EkkoStream: LiveTranscriptionStream, EkkoSocketDelegate {
    /// Called after every result with the transcript so far.
    var onUpdate: ((TranscriptAccumulator) -> Void)?
    /// Called once if the stream fails while recording. The recording goes on; Stop uploads it.
    var onInterrupted: ((EkkoStreamError) -> Void)?
    /// Called after Stop when the stream failed and the recording is about to be uploaded, so the
    /// UI can stop saying "Finalizing…". Not cleared when the socket closes.
    var onUploadStarted: (() -> Void)?

    /// Why the stream failed, if it did.
    private(set) var failure: EkkoStreamError?

    /// Ekko wants frames of 20–100 ms; 3,200 bytes is 100 ms of 16 kHz mono PCM16.
    nonisolated static let maxFrameBytes = 3_200

    private let url: URL
    private let startMessage: String
    private let socket: EkkoSocket
    private let finishTimeout: Duration
    private let fallback: (URL) async throws -> String

    private var transcript = EkkoTranscript()
    private var pendingAudio: [Data] = []
    private var isOpen = false
    /// Set at Stop. Audio after it is dropped: it would follow the `stop` message. Readable for the tests.
    private(set) var isClosing = false
    private var isClosed = false
    private var wasCancelled = false
    /// True once the wait for the end of the stream is over (clean close, failure, cap or cancel).
    private var isFinishResolved = false
    private var finishContinuation: CheckedContinuation<Void, Never>?
    private var finishTimerTask: Task<Void, Never>?
    private var connectStartedAt = ContinuousClock.now
    private var closeStartedAt = ContinuousClock.now
    private var sentFrames = 0
    private var sentBytes = 0

    /// - Parameters:
    ///   - socket: the WebSocket; tests pass a fake.
    ///   - finishTimeout: how long after Stop to wait for the clean close before uploading instead.
    ///   - fallback: uploads the recording when the stream failed; by default `EkkoService` with the
    ///     same server, language and keywords.
    init(baseURL: String, language: EkkoLanguage, keywords: [String], removeFillers: Bool,
         socket: EkkoSocket? = nil, finishTimeout: Duration = .seconds(5),
         fallback: ((URL) async throws -> String)? = nil) throws {
        url = try Self.streamURL(base: baseURL)
        startMessage = Self.startMessage(language: language, keywords: keywords, removeFillers: removeFillers)
        self.socket = socket ?? URLSessionEkkoSocket()
        self.finishTimeout = finishTimeout
        self.fallback = fallback ?? { file in
            try await EkkoService.shared.transcribe(fileURL: file, baseURL: baseURL,
                                                    language: language, keywords: keywords)
        }
    }

    // MARK: - Public API

    func connect() {
        connectStartedAt = .now
        print("[Ekko] Connecting: \(url.absoluteString)")
        socket.connect(to: url, delegate: self)
    }

    func send(_ chunk: Data) {
        guard !isClosing, !isClosed, failure == nil else { return }
        if isOpen {
            sendAudio(chunk)
        } else {
            pendingAudio.append(chunk)
        }
    }

    func finish(fallbackFile: URL) async throws -> String {
        let streamed = await finishStreaming()
        guard !wasCancelled, let failure else { return streamed }
        print("[Ekko] Stream failed (\(failure.localizedDescription)); uploading the recording instead")
        onUploadStarted?()
        return try await fallback(fallbackFile)
    }

    func cancel() {
        wasCancelled = true
        guard !isClosed else { return }
        print("[Ekko] Cancelled")
        resolveFinish("cancellation")
        close()
    }

    /// Streams one second of silence and stops. Ekko answers a good `start` with no message and a
    /// clean close, and a bad one with an error frame, so this checks the address and every setting.
    /// Used by Settings' Test Connection (it takes one of Ekko's 4 live slots for about a second).
    /// `socket` and `finishTimeout` are for the unit tests.
    static func testConnection(baseURL: String, language: EkkoLanguage, keywords: [String],
                               removeFillers: Bool, socket: EkkoSocket? = nil,
                               finishTimeout: Duration = .seconds(5)) async throws {
        let stream = try EkkoStream(baseURL: baseURL, language: language, keywords: keywords,
                                    removeFillers: removeFillers, socket: socket,
                                    finishTimeout: finishTimeout, fallback: { _ in "" })
        stream.connect()
        stream.send(Data(count: 32_000))   // 1 s of 16 kHz PCM16 silence, sliced into 100 ms frames
        _ = await stream.finishStreaming()
        if let failure = stream.failure { throw failure }
        print("[Ekko] Test connection OK")
    }

    // MARK: - Finish

    /// Sends `stop`, then waits for the clean close, a failure, or `finishTimeout`.
    private func finishStreaming() async -> String {
        // The recorder queues chunks on the main queue. Give the ones queued before the tap was
        // removed one turn to go out first: they hold the last word.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }

        if !isClosed && failure == nil {
            isClosing = true
            closeStartedAt = .now
            // Not open yet: socketDidOpen sends start, the buffered audio, then stop.
            if isOpen { sendStop() }
            await withCheckedContinuation { continuation in
                if isFinishResolved {
                    continuation.resume()
                } else {
                    finishContinuation = continuation
                    startFinishTimer()
                }
            }
        }

        close()
        guard failure == nil, !wasCancelled else { return transcript.accumulator.text }
        transcript.promoteInterim()
        print("[Ekko] Transcript ready (\(transcript.accumulator.text.count) chars)")
        return transcript.accumulator.text
    }

    private func startFinishTimer() {
        let timeout = finishTimeout
        finishTimerTask = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard let self, !Task.isCancelled, !self.isFinishResolved else { return }
            self.fail(self.isOpen ? .timedOut : .connectionLost("timed out while connecting"))
        }
    }

    private func resolveFinish(_ reason: String) {
        guard !isFinishResolved else { return }
        isFinishResolved = true
        finishTimerTask?.cancel()
        if isClosing {
            print("[Ekko] Finished by \(reason), \(milliseconds(since: closeStartedAt)) ms after Stop")
        }
        finishContinuation?.resume()
        finishContinuation = nil
    }

    private func fail(_ error: EkkoStreamError) {
        guard failure == nil, !isClosed else { return }
        failure = error
        print("[Ekko] ERROR: \(error.localizedDescription)")
        if !isClosing { onInterrupted?(error) }
        resolveFinish("an error")
        close()
    }

    private func close() {
        guard !isClosed else { return }
        isClosed = true
        finishTimerTask?.cancel()
        onUpdate = nil
        onInterrupted = nil
        pendingAudio.removeAll()
        socket.close()
    }

    // MARK: - EkkoSocketDelegate

    func socketDidOpen() {
        guard !isClosed, failure == nil else { return }
        isOpen = true
        print("[Ekko] Connected in \(milliseconds(since: connectStartedAt)) ms; flushing \(pendingAudio.count) buffered chunks")
        socket.send(text: startMessage)   // must be the first frame
        pendingAudio.forEach(sendAudio)
        pendingAudio.removeAll()
        if isClosing { sendStop() }       // Stop came before the handshake finished
    }

    func socketDidReceive(_ text: String) {
        guard !isClosed, failure == nil else { return }
        let message = Self.parseMessage(text)
        switch message {
        case .partial, .final:
            if transcript.apply(message) { onUpdate?(transcript.accumulator) }
        case .error(let code, let message, let retryAfter):
            fail(.server(code: code, message: message, retryAfter: retryAfter))
        case .ignored(let what):
            print("[Ekko] Ignored message: \(what)")
        }
    }

    func socketDidEnd(closeCode: Int, httpStatus: Int?, error: Error?) {
        // After a failure (an error frame is followed by a close) or our own close, nothing to do.
        guard !isClosed, failure == nil else { return }
        if closeCode == 1000 {
            if isClosing {
                print("[Ekko] Server closed the stream (1000)")
                resolveFinish("the socket closing")
            } else {
                fail(.closedEarly)
            }
        } else if let httpStatus, httpStatus != 101 {
            fail(.handshake(statusCode: httpStatus))
        } else if closeCode != 0 {
            fail(.connectionLost("the server closed the stream (\(closeCode))"))
        } else {
            fail(.connectionLost(error?.localizedDescription ?? "unknown error"))
        }
    }

    // MARK: - Sending

    private func sendAudio(_ chunk: Data) {
        for frame in Self.frames(of: chunk) {
            socket.send(data: frame)
            sentFrames += 1
            sentBytes += frame.count
        }
    }

    private func sendStop() {
        let seconds = String(format: "%.1f", Double(sentBytes) / 32_000)
        print("[Ekko] stop after \(sentFrames) frames (\(seconds) s of audio)")
        socket.send(text: #"{"type":"stop"}"#)
    }

    private func milliseconds(since start: ContinuousClock.Instant) -> Int {
        Int((ContinuousClock.now - start) / .milliseconds(1))
    }

    // MARK: - Static seams (internal, not private, for the unit tests)

    /// `ws://<host>:<port>/v1/stream?model=stream&client=VoiceScribe` (`wss` for an https root).
    nonisolated static func streamURL(base: String) throws -> URL {
        let http = try EkkoService.endpointURL(base: base, path: "v1/stream")
        guard var components = URLComponents(url: http, resolvingAgainstBaseURL: false) else {
            throw EkkoService.EkkoError.invalidEndpoint(base)
        }
        components.scheme = components.scheme?.lowercased() == "https" ? "wss" : "ws"
        components.queryItems = [URLQueryItem(name: "model", value: "stream"),
                                 URLQueryItem(name: "client", value: EkkoService.clientName)]
        guard let url = components.url else { throw EkkoService.EkkoError.invalidEndpoint(base) }
        return url
    }

    /// The `start` message: 16 kHz, `clean` (remove fillers and stutters), `language` unless
    /// auto-detect, `keywords` when there are any. Keys sorted so the output is stable.
    nonisolated static func startMessage(language: EkkoLanguage, keywords: [String], removeFillers: Bool) -> String {
        var fields: [String: Any] = ["type": "start", "sample_rate": 16_000, "clean": removeFillers]
        if let code = language.code { fields["language"] = code }
        if !keywords.isEmpty { fields["keywords"] = keywords }
        let data = (try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// Splits a recorder chunk into frames of at most `maxFrameBytes` (whole 16-bit samples). A
    /// 4096-frame tap buffer is about 85–93 ms at 44.1–48 kHz, but can be up to 256 ms if the
    /// input runs at 16 kHz (some Bluetooth headsets; not measured).
    nonisolated static func frames(of chunk: Data, maxBytes: Int = maxFrameBytes) -> [Data] {
        let size = max(2, maxBytes - maxBytes % 2)
        return stride(from: 0, to: chunk.count, by: size).map { start in
            chunk.subdata(in: chunk.startIndex + start ..< chunk.startIndex + min(start + size, chunk.count))
        }
    }

    enum Message: Equatable {
        case partial(utt: Int, text: String)
        case final(utt: Int, text: String)
        case error(code: String, message: String, retryAfter: Int?)
        case ignored(String)
    }

    /// Reads one server message.
    nonisolated static func parseMessage(_ text: String) -> Message {
        guard let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            return .ignored("not JSON")
        }
        let type = json["type"] as? String ?? ""
        switch type {
        case "partial", "final":
            guard let utt = json["utt"] as? Int else { return .ignored("\(type) without utt") }
            let text = json["text"] as? String ?? ""
            return type == "final" ? .final(utt: utt, text: text) : .partial(utt: utt, text: text)
        case "error":
            return .error(code: json["code"] as? String ?? "unknown",
                          message: json["message"] as? String ?? "",
                          retryAfter: json["retry_after"] as? Int)
        default:
            return .ignored(type.isEmpty ? "no type" : type)
        }
    }
}

// MARK: - Transcript

/// Ekko's per-sentence results on top of `TranscriptAccumulator`: a `partial` replaces the current
/// sentence, a `final` commits it, and the sentences join into one paragraph (a space between
/// Latin text, none between CJK characters). Messages for a sentence that is already final are
/// ignored, and a partial for a new sentence keeps the old one if its final never came.
struct EkkoTranscript {
    private(set) var accumulator = TranscriptAccumulator()
    private(set) var lastFinalUtt = 0
    /// The sentence the interim text belongs to, if any.
    private(set) var interimUtt: Int?

    /// Applies a partial or final; returns whether the text changed.
    mutating func apply(_ message: EkkoStream.Message) -> Bool {
        switch message {
        case .partial(let utt, let text):
            guard utt > lastFinalUtt else { return false }
            if let interimUtt, utt > interimUtt { accumulator.promoteInterim() }
            interimUtt = utt
            accumulator.apply(text, isFinal: false)
            return true
        case .final(let utt, let text):
            guard utt > lastFinalUtt else { return false }
            if let interimUtt, utt > interimUtt { accumulator.promoteInterim() }
            lastFinalUtt = utt
            interimUtt = nil
            accumulator.apply(text, isFinal: true)
            return true
        case .error, .ignored:
            return false
        }
    }

    /// Makes any interim text final (used only after a clean close).
    mutating func promoteInterim() {
        accumulator.promoteInterim()
        interimUtt = nil
    }
}

// MARK: - Errors

enum EkkoStreamError: LocalizedError, Equatable {
    /// An error frame: `busy`, `bad_request`, `engine_unavailable`, `engine_error`, `model_not_found`, `server_error`.
    case server(code: String, message: String, retryAfter: Int?)
    /// The server refused the WebSocket upgrade with this HTTP status.
    case handshake(statusCode: Int)
    case connectionLost(String)
    /// A clean close before Stop.
    case closedEarly
    /// No clean close within the finish timeout after Stop.
    case timedOut

    var errorDescription: String? {
        switch self {
        case .server("busy", _, let seconds):
            return "Ekko's live transcription is busy (all 4 sessions in use)\(seconds.map { "; try again in \($0) s" } ?? "")."
        case .server(let code, let message, _):
            return "Ekko stream error (\(code))\(message.isEmpty ? "" : ": \(message)")."
        case .handshake(let code):
            return "Ekko refused the live connection (HTTP \(code))."
        case .connectionLost(let reason):
            // System messages already end with a period ("Could not connect to the server.").
            let trimmed = reason.hasSuffix(".") ? String(reason.dropLast()) : reason
            return "Lost the live connection to Ekko: \(trimmed)."
        case .closedEarly:
            return "Ekko closed the live connection early."
        case .timedOut:
            return "Ekko did not finish the live transcript in time."
        }
    }
}

// MARK: - Socket

/// What `EkkoStream` needs from a WebSocket, so the unit tests can drive it with a fake (they run in
/// the sandboxed app, which cannot listen for connections).
@MainActor
protocol EkkoSocket: AnyObject {
    func connect(to url: URL, delegate: EkkoSocketDelegate)
    func send(text: String)
    func send(data: Data)
    /// Closes the connection; no delegate calls follow.
    func close()
}

@MainActor
protocol EkkoSocketDelegate: AnyObject {
    func socketDidOpen()
    func socketDidReceive(_ text: String)
    /// The socket ended without `close()` being called. `closeCode` is the close frame's code (0 when
    /// none arrived); `httpStatus` is set when the server answered the upgrade with HTTP.
    func socketDidEnd(closeCode: Int, httpStatus: Int?, error: Error?)
}

/// `URLSessionWebSocketTask` behind `EkkoSocket`. Explicitly `@MainActor`: as an `NSObject` subclass
/// it would otherwise not get the module's default isolation. Delegate calls come on the main queue.
@MainActor
final class URLSessionEkkoSocket: NSObject, EkkoSocket, URLSessionWebSocketDelegate {
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private weak var delegate: EkkoSocketDelegate?
    private var isClosed = false

    func connect(to url: URL, delegate: EkkoSocketDelegate) {
        self.delegate = delegate
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: .main)
        let task = session.webSocketTask(with: url)
        self.session = session
        self.task = task
        task.resume()
        Task { await receiveLoop(task) }
    }

    func send(text: String) { send(.string(text)) }
    func send(data: Data) { send(.data(data)) }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        task?.cancel(with: .normalClosure, reason: nil)
        // The session keeps its delegate (self) alive until it is invalidated.
        session?.invalidateAndCancel()
        task = nil
        session = nil
    }

    private func send(_ message: URLSessionWebSocketTask.Message) {
        task?.send(message) { error in
            // A dead socket also ends the receive loop, which reports the failure.
            if let error { print("[Ekko] Send failed: \(error.localizedDescription)") }
        }
    }

    nonisolated func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                                didOpenWithProtocol protocol: String?) {
        MainActor.assumeIsolated {
            guard webSocketTask === task, !isClosed else { return }
            delegate?.socketDidOpen()
        }
    }

    private func receiveLoop(_ task: URLSessionWebSocketTask) async {
        while !isClosed {
            do {
                let message = try await task.receive()
                guard !isClosed else { return }
                switch message {
                case .string(let text): delegate?.socketDidReceive(text)
                case .data(let data):   delegate?.socketDidReceive(String(decoding: data, as: UTF8.self))
                @unknown default:       break
                }
            } catch {
                guard !isClosed else { return }
                let status = (task.response as? HTTPURLResponse)?.statusCode
                delegate?.socketDidEnd(closeCode: task.closeCode.rawValue, httpStatus: status, error: error)
                return
            }
        }
    }
}
