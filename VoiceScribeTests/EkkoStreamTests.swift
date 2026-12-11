import Testing
import Foundation
@testable import VoiceScribe

// Ekko's live stream. The unit tests run inside the sandboxed app, which cannot accept connections,
// so `EkkoStream` is driven through a fake `EkkoSocket` and an upload spy: no network, no microphone.

// MARK: - Fakes

@MainActor
final class FakeEkkoSocket: EkkoSocket {
    enum Frame: Equatable {
        case text(String)
        case data(Int)
    }

    private(set) var url: URL?
    private(set) weak var delegate: EkkoSocketDelegate?
    private(set) var frames: [Frame] = []
    private(set) var closeCount = 0
    /// Called for each text frame the stream sends, e.g. to answer `stop`.
    var onText: ((String) -> Void)?
    /// Opens on a later turn by itself, for code that connects and streams in one call (`testConnection`).
    var opensByItself = false

    func connect(to url: URL, delegate: EkkoSocketDelegate) {
        self.url = url
        self.delegate = delegate
        if opensByItself {
            Task { @MainActor [weak self] in self?.delegate?.socketDidOpen() }
        }
    }

    func send(text: String) {
        frames.append(.text(text))
        onText?(text)
    }

    func send(data: Data) { frames.append(.data(data.count)) }

    func close() { closeCount += 1 }

    /// Answers `stop` the way Ekko does: the last finals, then a clean close (code 1000), on a later turn.
    func answerStop(withFinals finals: [(utt: Int, text: String)] = []) {
        onText = { [weak self] text in
            guard text == EkkoStreamTests.stop else { return }
            Task { @MainActor in
                for final in finals {
                    self?.delegate?.socketDidReceive(#"{"type":"final","utt":\#(final.utt),"text":"\#(final.text)","audio_ms":1000}"#)
                }
                self?.delegate?.socketDidEnd(closeCode: 1000, httpStatus: nil, error: nil)
            }
        }
    }
}

@MainActor
final class UploadSpy {
    private(set) var files: [URL] = []
    var error: Error?

    func upload(_ file: URL) async throws -> String {
        files.append(file)
        if let error { throw error }
        return "uploaded text"
    }
}

// MARK: - Stream behavior

@MainActor
struct EkkoStreamTests {
    nonisolated static let stop = #"{"type":"stop"}"#
    let file = URL(fileURLWithPath: "/tmp/voicescribe-recording.wav")
    let start = EkkoStream.startMessage(language: .auto, keywords: [], removeFillers: true)

    func makeStream(_ socket: FakeEkkoSocket, _ spy: UploadSpy,
                    timeout: Duration = .seconds(5)) throws -> EkkoStream {
        try EkkoStream(baseURL: "http://100.91.237.44:8100", language: .auto, keywords: [], removeFillers: true,
                       socket: socket, finishTimeout: timeout, fallback: { try await spy.upload($0) })
    }

    /// Waits until a `finish` started in a task has sent (or queued) `stop`. Tests run in parallel
    /// on the main actor, so a fixed sleep is not enough.
    func waitUntilFinishing(_ stream: EkkoStream) async throws {
        for _ in 0..<500 where !stream.isClosing {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(stream.isClosing, "finish never started")
    }

    func receive(_ socket: FakeEkkoSocket, _ json: String) {
        socket.delegate?.socketDidReceive(json)
    }

    @Test func connectsToTheStreamURL() throws {
        let socket = FakeEkkoSocket()
        let stream = try makeStream(socket, UploadSpy())
        stream.connect()
        #expect(socket.url?.absoluteString == "ws://100.91.237.44:8100/v1/stream?model=stream&client=VoiceScribe")
    }

    @Test func startIsTheFirstFrameAndBufferedAudioFollowsInOrder() throws {
        let socket = FakeEkkoSocket()
        let stream = try makeStream(socket, UploadSpy())
        stream.connect()
        stream.send(Data(count: 100))
        stream.send(Data(count: 200))
        #expect(socket.frames.isEmpty, "nothing goes out before the socket opens")

        socket.delegate?.socketDidOpen()
        stream.send(Data(count: 300))
        #expect(socket.frames == [.text(start), .data(100), .data(200), .data(300)])
    }

    /// A tap buffer can be up to 256 ms if the input runs at 16 kHz; Ekko wants frames of at most 100 ms.
    @Test func longChunksAreSlicedInto100msFrames() throws {
        let socket = FakeEkkoSocket()
        let stream = try makeStream(socket, UploadSpy())
        stream.connect()
        socket.delegate?.socketDidOpen()
        stream.send(Data(count: 8_192))
        #expect(socket.frames == [.text(start), .data(3_200), .data(3_200), .data(1_792)])
    }

    @Test func finalsAndACleanCloseGiveOneParagraphWithoutUploading() async throws {
        let socket = FakeEkkoSocket()
        let spy = UploadSpy()
        let stream = try makeStream(socket, spy)
        var shown: [String] = []
        stream.onUpdate = { shown.append($0.text) }
        stream.connect()
        socket.delegate?.socketDidOpen()

        receive(socket, #"{"type":"partial","utt":1,"text":"Hello","audio_ms":300}"#)
        receive(socket, #"{"type":"final","utt":1,"text":"Hello world.","audio_ms":900}"#)
        receive(socket, #"{"type":"partial","utt":2,"text":"今天","audio_ms":1300}"#)
        socket.answerStop(withFinals: [(2, "今天天气很好。")])

        let text = try await stream.finish(fallbackFile: file)
        #expect(text == "Hello world. 今天天气很好。")
        #expect(shown == ["Hello", "Hello world.", "Hello world. 今天", "Hello world. 今天天气很好。"],
                "the last final arrives after stop and is shown too")
        #expect(spy.files.isEmpty)
        #expect(socket.frames.last == .text(Self.stop))
        #expect(socket.closeCount == 1)
    }

    /// The server always sends the last final before closing; if a partial is still open at a clean
    /// close, its words are kept.
    @Test func aPartialLeftAtACleanCloseIsKept() async throws {
        let socket = FakeEkkoSocket()
        let stream = try makeStream(socket, UploadSpy())
        stream.connect()
        socket.delegate?.socketDidOpen()
        receive(socket, #"{"type":"partial","utt":1,"text":"almost done","audio_ms":300}"#)
        socket.answerStop()
        #expect(try await stream.finish(fallbackFile: file) == "almost done")
    }

    @Test func stopBeforeTheSocketOpensStillSendsStartAudioThenStop() async throws {
        let socket = FakeEkkoSocket()
        let spy = UploadSpy()
        let stream = try makeStream(socket, spy)
        stream.connect()
        stream.send(Data(count: 640))

        let finishing = Task { try await stream.finish(fallbackFile: file) }
        try await waitUntilFinishing(stream)
        #expect(socket.frames.isEmpty)

        socket.answerStop(withFinals: [(1, "Short.")])
        socket.delegate?.socketDidOpen()
        #expect(try await finishing.value == "Short.")
        #expect(socket.frames == [.text(start), .data(640), .text(Self.stop)])
        #expect(spy.files.isEmpty)
    }

    @Test func audioAfterStopIsDropped() async throws {
        let socket = FakeEkkoSocket()
        let stream = try makeStream(socket, UploadSpy())
        stream.connect()
        socket.delegate?.socketDidOpen()

        let finishing = Task { try await stream.finish(fallbackFile: file) }
        try await waitUntilFinishing(stream)
        stream.send(Data(count: 100))   // a late chunk from the tap
        socket.delegate?.socketDidEnd(closeCode: 1000, httpStatus: nil, error: nil)
        _ = try await finishing.value
        #expect(socket.frames == [.text(start), .text(Self.stop)])
    }

    // MARK: Every failure uploads the recording (D-002)

    @Test func anErrorFrameUploadsOnceAndIgnoresTheCloseThatFollows() async throws {
        let socket = FakeEkkoSocket()
        let spy = UploadSpy()
        let stream = try makeStream(socket, spy)
        var interruptions: [EkkoStreamError] = []
        stream.onInterrupted = { interruptions.append($0) }
        stream.connect()
        socket.delegate?.socketDidOpen()

        receive(socket, #"{"type":"error","code":"busy","retry_after":10,"message":"4 sessions"}"#)
        socket.delegate?.socketDidEnd(closeCode: 1008, httpStatus: nil, error: nil)
        stream.send(Data(count: 100))   // the recording goes on; its audio is no longer streamed

        #expect(try await stream.finish(fallbackFile: file) == "uploaded text")
        #expect(spy.files == [file])
        #expect(interruptions == [.server(code: "busy", message: "4 sessions", retryAfter: 10)])
        #expect(stream.failure == .server(code: "busy", message: "4 sessions", retryAfter: 10))
        #expect(socket.frames == [.text(start)], "no audio and no stop after the failure")
        #expect(socket.closeCount == 1)
    }

    /// The plan once said these two abort the recording; the upload needs neither, so it is tried too.
    @Test(arguments: ["bad_request", "model_not_found", "engine_unavailable", "engine_error", "server_error"])
    func everyErrorCodeUploads(code: String) async throws {
        let socket = FakeEkkoSocket()
        let spy = UploadSpy()
        let stream = try makeStream(socket, spy)
        stream.connect()
        socket.delegate?.socketDidOpen()
        receive(socket, #"{"type":"error","code":"\#(code)","message":"x"}"#)
        #expect(try await stream.finish(fallbackFile: file) == "uploaded text")
        #expect(spy.files == [file])
    }

    @Test func aDroppedConnectionUploads() async throws {
        let socket = FakeEkkoSocket()
        let spy = UploadSpy()
        let stream = try makeStream(socket, spy)
        stream.connect()
        socket.delegate?.socketDidOpen()
        receive(socket, #"{"type":"partial","utt":1,"text":"half a sen","audio_ms":300}"#)
        socket.delegate?.socketDidEnd(closeCode: 0, httpStatus: nil, error: URLError(.networkConnectionLost))

        #expect(try await stream.finish(fallbackFile: file) == "uploaded text", "a half-recognized partial is not used")
        #expect(spy.files == [file])
        guard case .connectionLost = stream.failure else {
            Issue.record("expected connectionLost, got \(String(describing: stream.failure))")
            return
        }
    }

    @Test func aNonNormalCloseCodeUploads() async throws {
        let socket = FakeEkkoSocket()
        let spy = UploadSpy()
        let stream = try makeStream(socket, spy)
        stream.connect()
        socket.delegate?.socketDidOpen()
        socket.delegate?.socketDidEnd(closeCode: 1011, httpStatus: nil, error: nil)
        #expect(stream.failure == .connectionLost("the server closed the stream (1011)"))
        #expect(try await stream.finish(fallbackFile: file) == "uploaded text")
    }

    @Test func aRefusedHandshakeUploads() async throws {
        let socket = FakeEkkoSocket()
        let spy = UploadSpy()
        let stream = try makeStream(socket, spy)
        stream.connect()
        socket.delegate?.socketDidEnd(closeCode: 0, httpStatus: 404, error: URLError(.badServerResponse))
        #expect(stream.failure == .handshake(statusCode: 404))
        #expect(try await stream.finish(fallbackFile: file) == "uploaded text")
        #expect(spy.files == [file])
    }

    @Test func aCleanCloseBeforeStopIsAFailure() async throws {
        let socket = FakeEkkoSocket()
        let spy = UploadSpy()
        let stream = try makeStream(socket, spy)
        var interrupted = 0
        stream.onInterrupted = { _ in interrupted += 1 }
        stream.connect()
        socket.delegate?.socketDidOpen()
        socket.delegate?.socketDidEnd(closeCode: 1000, httpStatus: nil, error: nil)
        #expect(stream.failure == .closedEarly)
        #expect(interrupted == 1)
        #expect(try await stream.finish(fallbackFile: file) == "uploaded text")
    }

    @Test func noCloseAfterStopUploadsWhenTheTimeoutEnds() async throws {
        let socket = FakeEkkoSocket()
        let spy = UploadSpy()
        let stream = try makeStream(socket, spy, timeout: .milliseconds(100))
        stream.connect()
        socket.delegate?.socketDidOpen()
        receive(socket, #"{"type":"partial","utt":1,"text":"stuck","audio_ms":300}"#)

        #expect(try await stream.finish(fallbackFile: file) == "uploaded text")
        #expect(stream.failure == .timedOut)
        #expect(spy.files == [file])
    }

    @Test func aSocketThatNeverOpensUploadsWhenTheTimeoutEnds() async throws {
        let socket = FakeEkkoSocket()
        let spy = UploadSpy()
        let stream = try makeStream(socket, spy, timeout: .milliseconds(100))
        stream.connect()
        stream.send(Data(count: 100))
        #expect(try await stream.finish(fallbackFile: file) == "uploaded text")
        #expect(stream.failure == .connectionLost("timed out while connecting"))
        #expect(socket.frames.isEmpty)
    }

    @Test func aFailedUploadIsThrown() async throws {
        let socket = FakeEkkoSocket()
        let spy = UploadSpy()
        spy.error = EkkoService.EkkoError.busy(retryAfter: 10)
        let stream = try makeStream(socket, spy)
        stream.connect()
        socket.delegate?.socketDidEnd(closeCode: 0, httpStatus: nil, error: URLError(.cannotConnectToHost))
        await #expect(throws: EkkoService.EkkoError.self) {
            try await stream.finish(fallbackFile: file)
        }
    }

    /// Stop was already pressed, so the failure is not an interruption: the upload follows at once.
    @Test func aFailureWhileFinishingIsNotReportedAsAnInterruption() async throws {
        let socket = FakeEkkoSocket()
        let spy = UploadSpy()
        let stream = try makeStream(socket, spy)
        var interrupted = 0
        stream.onInterrupted = { _ in interrupted += 1 }
        stream.connect()
        socket.delegate?.socketDidOpen()

        let finishing = Task { try await stream.finish(fallbackFile: file) }
        try await waitUntilFinishing(stream)
        receive(socket, #"{"type":"error","code":"engine_error","message":"x"}"#)
        #expect(try await finishing.value == "uploaded text")
        #expect(interrupted == 0)
    }

    @Test func theUploadIsSignaledOnlyWhenItHappensAndBeforeItStarts() async throws {
        let socket = FakeEkkoSocket()
        let spy = UploadSpy()
        let stream = try makeStream(socket, spy, timeout: .milliseconds(100))
        var filesWhenSignaled: [Int] = []
        stream.onUploadStarted = { filesWhenSignaled.append(spy.files.count) }
        stream.connect()
        socket.delegate?.socketDidOpen()
        _ = try await stream.finish(fallbackFile: file)   // no close: times out, then uploads
        #expect(filesWhenSignaled == [0], "signaled once, before the upload")

        let cleanSocket = FakeEkkoSocket()
        let clean = try makeStream(cleanSocket, UploadSpy())
        var signaled = 0
        clean.onUploadStarted = { signaled += 1 }
        clean.connect()
        cleanSocket.delegate?.socketDidOpen()
        cleanSocket.answerStop(withFinals: [(1, "Fine.")])
        _ = try await clean.finish(fallbackFile: file)
        #expect(signaled == 0)
    }

    // MARK: Test Connection

    @Test func testConnectionPassesOnACleanCloseWithNoMessages() async throws {
        let socket = FakeEkkoSocket()
        socket.opensByItself = true
        socket.answerStop()
        try await EkkoStream.testConnection(baseURL: "http://100.91.237.44:8100", language: .chinese,
                                            keywords: ["Brewer"], removeFillers: false, socket: socket)
        let start = EkkoStream.startMessage(language: .chinese, keywords: ["Brewer"], removeFillers: false)
        #expect(socket.frames.first == .text(start), "the settings under test go in the start message")
        #expect(socket.frames.filter { $0 == .data(3_200) }.count == 10, "1 s of silence in 100 ms frames")
        #expect(socket.frames.last == .text(Self.stop))
    }

    @Test func testConnectionThrowsTheErrorFrame() async throws {
        let socket = FakeEkkoSocket()
        socket.opensByItself = true
        socket.onText = { [weak socket] text in
            guard text.contains("\"start\"") else { return }
            Task { @MainActor in
                socket?.delegate?.socketDidReceive(#"{"type":"error","code":"bad_request","message":"sample_rate"}"#)
            }
        }
        await #expect(throws: EkkoStreamError.server(code: "bad_request", message: "sample_rate", retryAfter: nil)) {
            try await EkkoStream.testConnection(baseURL: "http://100.91.237.44:8100", language: .auto,
                                                keywords: [], removeFillers: true, socket: socket)
        }
    }

    @Test func testConnectionThrowsARefusedHandshake() async throws {
        let socket = FakeEkkoSocket()
        let testing = Task {
            try await EkkoStream.testConnection(baseURL: "http://100.91.237.44:8100", language: .auto,
                                                keywords: [], removeFillers: true, socket: socket)
        }
        for _ in 0..<500 where socket.delegate == nil { try await Task.sleep(for: .milliseconds(10)) }
        socket.delegate?.socketDidEnd(closeCode: 0, httpStatus: 404, error: URLError(.badServerResponse))
        await #expect(throws: EkkoStreamError.handshake(statusCode: 404)) { try await testing.value }
    }

    @Test func testConnectionThrowsWhenTheServerNeverAnswers() async throws {
        await #expect(throws: EkkoStreamError.connectionLost("timed out while connecting")) {
            try await EkkoStream.testConnection(baseURL: "http://100.91.237.44:8100", language: .auto,
                                                keywords: [], removeFillers: true, socket: FakeEkkoSocket(),
                                                finishTimeout: .milliseconds(100))
        }
    }

    // MARK: Cancel

    @Test func cancelWhileFinishingReturnsWithoutUploading() async throws {
        let socket = FakeEkkoSocket()
        let spy = UploadSpy()
        let stream = try makeStream(socket, spy)
        stream.connect()
        socket.delegate?.socketDidOpen()

        let finishing = Task { try await stream.finish(fallbackFile: file) }
        try await waitUntilFinishing(stream)
        stream.cancel()
        _ = try await finishing.value
        #expect(spy.files.isEmpty)
        #expect(socket.closeCount == 1)
    }

    @Test func cancelAfterAFailureStillUploadsNothing() async throws {
        let socket = FakeEkkoSocket()
        let spy = UploadSpy()
        let stream = try makeStream(socket, spy)
        stream.connect()
        socket.delegate?.socketDidEnd(closeCode: 0, httpStatus: nil, error: URLError(.cannotConnectToHost))
        stream.cancel()
        _ = try await stream.finish(fallbackFile: file)
        #expect(spy.files.isEmpty)
        #expect(socket.closeCount == 1)
    }

    @Test func messagesAfterCancelAreIgnored() throws {
        let socket = FakeEkkoSocket()
        let stream = try makeStream(socket, UploadSpy())
        var updates = 0
        stream.onUpdate = { _ in updates += 1 }
        stream.connect()
        socket.delegate?.socketDidOpen()
        stream.cancel()
        receive(socket, #"{"type":"partial","utt":1,"text":"late","audio_ms":300}"#)
        socket.delegate?.socketDidEnd(closeCode: 1006, httpStatus: nil, error: nil)
        #expect(updates == 0)
        #expect(stream.failure == nil)
    }

    @Test func anInvalidServerAddressFailsBeforeConnecting() {
        #expect(throws: EkkoService.EkkoError.self) {
            try EkkoStream(baseURL: "http://:8100", language: .auto, keywords: [], removeFillers: true,
                           socket: FakeEkkoSocket(), fallback: { _ in "" })
        }
    }
}

// MARK: - Static seams

struct EkkoStreamRequestTests {

    @Test func streamURLUsesWebSocketSchemesAndNamesTheClient() throws {
        #expect(try EkkoStream.streamURL(base: "http://192.168.10.7:8100/").absoluteString
                == "ws://192.168.10.7:8100/v1/stream?model=stream&client=VoiceScribe")
        #expect(try EkkoStream.streamURL(base: "https://ekko.example").absoluteString
                == "wss://ekko.example/v1/stream?model=stream&client=VoiceScribe")
    }

    @Test(arguments: ["http://:8100", "192.168.10.7:8100", ""])
    func invalidRootThrows(base: String) {
        #expect(throws: EkkoService.EkkoError.self) { try EkkoStream.streamURL(base: base) }
    }

    @Test func startMessageWithDefaults() {
        // Auto-detect sends no language, and no keywords means no keywords field.
        #expect(EkkoStream.startMessage(language: .auto, keywords: [], removeFillers: true)
                == #"{"clean":true,"sample_rate":16000,"type":"start"}"#)
    }

    @Test func startMessageWithEverySetting() throws {
        let message = EkkoStream.startMessage(language: .chinese, keywords: ["Brewer", "语音转文字"], removeFillers: false)
        let json = try #require(try JSONSerialization.jsonObject(with: Data(message.utf8)) as? [String: Any])
        #expect(json["type"] as? String == "start")
        #expect(json["sample_rate"] as? Int == 16_000)
        #expect(json["language"] as? String == "zh")
        #expect(json["keywords"] as? [String] == ["Brewer", "语音转文字"])
        #expect(json["clean"] as? Bool == false)
    }

    @Test func framesAreAtMost100msOfWholeSamples() {
        #expect(EkkoStream.frames(of: Data()).isEmpty)
        #expect(EkkoStream.frames(of: Data(count: 2_730)).map(\.count) == [2_730], "a 48 kHz tap buffer is one frame")
        #expect(EkkoStream.frames(of: Data(count: 3_200)).map(\.count) == [3_200])
        #expect(EkkoStream.frames(of: Data(count: 8_192)).map(\.count) == [3_200, 3_200, 1_792])
        #expect(EkkoStream.frames(of: Data(count: 10), maxBytes: 5).map(\.count) == [4, 4, 2], "never splits a 16-bit sample")
    }

    @Test func framesOfASliceKeepTheBytes() {
        let slice = Data([0, 1, 2, 3, 4, 5, 6, 7, 8, 9])[2...]
        let frames = EkkoStream.frames(of: slice, maxBytes: 4)
        #expect(frames.map { Array($0) } == [[2, 3, 4, 5], [6, 7, 8, 9]])
    }
}

struct EkkoStreamParsingTests {

    @Test func partialAndFinal() {
        #expect(EkkoStream.parseMessage(#"{"type": "partial", "utt": 3, "text": "今天", "audio_ms": 12340}"#)
                == .partial(utt: 3, text: "今天"))
        #expect(EkkoStream.parseMessage(#"{"type": "final", "utt": 3, "text": "今天天气很好。", "audio_ms": 12980}"#)
                == .final(utt: 3, text: "今天天气很好。"))
    }

    @Test func errorFrames() {
        // Exactly what Ekko 1.0.0 sends for audio before `start` (probed 2026-12-11).
        #expect(EkkoStream.parseMessage(#"{"type": "error", "code": "bad_request", "message": "第一条消息要是 JSON"}"#)
                == .error(code: "bad_request", message: "第一条消息要是 JSON", retryAfter: nil))
        #expect(EkkoStream.parseMessage(#"{"type":"error","code":"busy","retry_after":10,"message":"full"}"#)
                == .error(code: "busy", message: "full", retryAfter: 10))
        #expect(EkkoStream.parseMessage(#"{"type":"error"}"#) == .error(code: "unknown", message: "", retryAfter: nil))
    }

    @Test func anythingElseIsIgnored() {
        #expect(EkkoStream.parseMessage("not json") == .ignored("not JSON"))
        #expect(EkkoStream.parseMessage(#"{"type":"partial","text":"no utt"}"#) == .ignored("partial without utt"))
        #expect(EkkoStream.parseMessage(#"{"type":"stats"}"#) == .ignored("stats"))
        #expect(EkkoStream.parseMessage(#"{"text":"x"}"#) == .ignored("no type"))
    }
}

@MainActor
struct EkkoTranscriptTests {

    @Test func partialsReplaceAndFinalsCommit() {
        var transcript = EkkoTranscript()
        let changed1 = transcript.apply(.partial(utt: 1, text: "Hel"))
        #expect(changed1)
        let changed2 = transcript.apply(.partial(utt: 1, text: "Hello"))
        #expect(changed2)
        #expect(transcript.accumulator.text == "Hello")
        #expect(transcript.accumulator.interimLength == 5, "the partial is drawn dimmed")
        let changed3 = transcript.apply(.final(utt: 1, text: "Hello there."))
        #expect(changed3)
        #expect(transcript.accumulator.text == "Hello there.")
        #expect(transcript.accumulator.interimLength == 0)
        let changed4 = transcript.apply(.partial(utt: 2, text: "Next"))
        #expect(changed4)
        #expect(transcript.accumulator.text == "Hello there. Next")
    }

    /// Ekko says to run the sentences together as one paragraph: no new lines, no space in Chinese.
    @Test func sentencesJoinIntoOneParagraph() {
        var transcript = EkkoTranscript()
        _ = transcript.apply(.final(utt: 1, text: "今天天气很好。"))
        _ = transcript.apply(.final(utt: 2, text: "我们去公园。"))
        _ = transcript.apply(.final(utt: 3, text: "OK, let's go."))
        #expect(transcript.accumulator.text == "今天天气很好。我们去公园。 OK, let's go.")
        #expect(!transcript.accumulator.text.contains("\n"))
    }

    @Test func messagesForAFinishedSentenceAreIgnored() {
        var transcript = EkkoTranscript()
        _ = transcript.apply(.final(utt: 2, text: "Done."))
        let changed5 = transcript.apply(.partial(utt: 2, text: "late partial"))
        #expect(!changed5)
        let changed6 = transcript.apply(.final(utt: 1, text: "older"))
        #expect(!changed6)
        #expect(transcript.accumulator.text == "Done.")
        #expect(transcript.lastFinalUtt == 2)
    }

    @Test func aNewSentenceKeepsAnOldOneWhoseFinalNeverCame() {
        var transcript = EkkoTranscript()
        _ = transcript.apply(.partial(utt: 1, text: "first"))
        _ = transcript.apply(.partial(utt: 2, text: "second"))
        #expect(transcript.accumulator.text == "first second")
        _ = transcript.apply(.final(utt: 3, text: "third."))
        #expect(transcript.accumulator.text == "first second third.")
    }

    @Test func promoteInterimCommitsTheOpenSentence() {
        var transcript = EkkoTranscript()
        _ = transcript.apply(.partial(utt: 1, text: "open"))
        transcript.promoteInterim()
        #expect(transcript.accumulator.text == "open")
        #expect(transcript.accumulator.interimLength == 0)
        #expect(transcript.interimUtt == nil)
    }

    @Test func errorsAndIgnoredMessagesChangeNothing() {
        var transcript = EkkoTranscript()
        let changed7 = transcript.apply(.error(code: "busy", message: "", retryAfter: nil))
        #expect(!changed7)
        let changed8 = transcript.apply(.ignored("stats"))
        #expect(!changed8)
        #expect(transcript.accumulator.text.isEmpty)
    }
}

@MainActor
struct EkkoStreamErrorTests {

    @Test func messages() {
        #expect(EkkoStreamError.server(code: "busy", message: "x", retryAfter: 10).localizedDescription
                == "Ekko's live transcription is busy (all 4 sessions in use); try again in 10 s.")
        #expect(EkkoStreamError.server(code: "busy", message: "", retryAfter: nil).localizedDescription
                == "Ekko's live transcription is busy (all 4 sessions in use).")
        #expect(EkkoStreamError.server(code: "bad_request", message: "sample_rate 只支持 16000", retryAfter: nil).localizedDescription
                == "Ekko stream error (bad_request): sample_rate 只支持 16000.")
        #expect(EkkoStreamError.server(code: "engine_error", message: "", retryAfter: nil).localizedDescription
                == "Ekko stream error (engine_error).")
        #expect(EkkoStreamError.handshake(statusCode: 404).localizedDescription
                == "Ekko refused the live connection (HTTP 404).")
        #expect(EkkoStreamError.connectionLost("Could not connect to the server.").localizedDescription
                == "Lost the live connection to Ekko: Could not connect to the server.", "no doubled period")
        #expect(EkkoStreamError.closedEarly.localizedDescription == "Ekko closed the live connection early.")
        #expect(EkkoStreamError.timedOut.localizedDescription == "Ekko did not finish the live transcript in time.")
    }
}
