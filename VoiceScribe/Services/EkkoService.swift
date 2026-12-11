import Foundation

/// Uploads recorded audio to Ekko, the local speech-to-text server on power-linux-4090, and returns
/// the text. Ekko follows OpenAI's `POST /v1/audio/transcriptions`; it has no auth. (Deepgram streams
/// instead: `DeepgramStream`.) Usage manual: Operator record `9dl6fh5dzm72`, or `docs/usage.md` in
/// `loopdoop/ekko`.
class EkkoService {
    static let shared = EkkoService()
    private init() {}

    /// Sent as `X-Client-Name` so Ekko's logs and metrics show who is calling.
    nonisolated static let clientName = "VoiceScribe"
    /// Ekko's alias for plain transcription (no speaker labels). It stays stable when the model behind it changes.
    nonisolated static let model = "transcribe"
    /// A 429 or 503 is retried once when Ekko asks to wait no longer than this; dictation should not hang.
    nonisolated static let maxRetryWait = 5

    // MARK: - Public API

    /// Transcribes a recorded file.
    func transcribe(fileURL: URL, baseURL: String, language: EkkoLanguage, keywords: [String],
                    timeout: TimeInterval = 120) async throws -> String {
        print("[STT] Audio file: \(fileURL.path)")
        let audio = try Data(contentsOf: fileURL)
        return try await transcribe(audio: audio, filename: fileURL.lastPathComponent, baseURL: baseURL,
                                    language: language, keywords: keywords, timeout: timeout)
    }

    /// Sends one second of silence so Settings can check the host and port with a real request.
    /// Returns the text (empty for silence); throws the same errors as a real transcription.
    func testConnection(baseURL: String, language: EkkoLanguage, keywords: [String]) async throws -> String {
        print("[STT] Testing Ekko at \(baseURL)")
        return try await transcribe(audio: Self.silentWAV(seconds: 1), filename: "voicescribe-test.wav",
                                    baseURL: baseURL, language: language, keywords: keywords, timeout: 15)
    }

    /// GETs `/healthz`; throws unless it answers 200 within 5 seconds. A 503 means the engine is loading.
    func checkHealth(baseURL: String) async throws {
        let url = try Self.endpointURL(base: baseURL, path: "healthz")
        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        request.setValue(Self.clientName, forHTTPHeaderField: "X-Client-Name")

        print("[STT] Health check: \(url.absoluteString)")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw EkkoError.invalidResponse }
        guard (200...299).contains(http.statusCode) else {
            let error = Self.error(statusCode: http.statusCode, body: data,
                                   retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
            print("[STT] Health check failed: \(error.localizedDescription)")
            throw error
        }
        print("[STT] Health check OK")
    }

    // MARK: - Request

    private func transcribe(audio: Data, filename: String, baseURL: String, language: EkkoLanguage,
                            keywords: [String], timeout: TimeInterval) async throws -> String {
        let url = try Self.endpointURL(base: baseURL, path: "v1/audio/transcriptions")
        guard audio.count > 1000 else { throw EkkoError.audioTooShort }

        let boundary = "Boundary-\(UUID().uuidString)"
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.clientName, forHTTPHeaderField: "X-Client-Name")
        request.httpBody = Self.multipartBody(boundary: boundary, audio: audio, filename: filename,
                                              language: language, keywords: keywords)

        print("[STT] POST \(url.absoluteString) (\(request.httpBody?.count ?? 0) bytes, language \(language.code ?? "auto"), \(keywords.count) keywords)")
        for attempt in 1...2 {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw EkkoError.invalidResponse }
            print("[STT] Response status: \(http.statusCode)")

            if (200...299).contains(http.statusCode) {
                let result = try Self.parseTranscription(data)
                if !result.warnings.isEmpty { print("[STT] Ekko warnings: \(result.warnings)") }
                print("[STT] Transcription successful (\(result.text.count) chars)")
                return result.text
            }

            let retryAfter = http.value(forHTTPHeaderField: "Retry-After")
            let error = Self.error(statusCode: http.statusCode, body: data, retryAfter: retryAfter)
            if attempt == 1, let wait = Self.retryWait(statusCode: http.statusCode, retryAfter: retryAfter) {
                print("[STT] \(error.localizedDescription) Retrying in \(wait) s")
                try await Task.sleep(for: .seconds(wait))   // throws when the task is cancelled
                continue
            }
            print("[STT] ERROR: \(error.localizedDescription)")
            throw error
        }
        throw EkkoError.invalidResponse   // not reached: the second attempt returns or throws
    }

    // MARK: - Static seams (internal, not private, for the unit tests)

    /// Joins the server root (`http://host:port`, trailing slashes dropped) with a path. The root
    /// needs `http(s)` and a host.
    nonisolated static func endpointURL(base: String, path: String) throws -> URL {
        var root = base.trimmingCharacters(in: .whitespacesAndNewlines)
        while root.hasSuffix("/") { root.removeLast() }
        guard let components = URLComponents(string: root),
              ["http", "https"].contains(components.scheme?.lowercased() ?? ""),
              !(components.host ?? "").isEmpty,
              let url = URL(string: root + "/" + path) else {
            throw EkkoError.invalidEndpoint(base)
        }
        return url
    }

    /// The multipart form: `file`, `model`, `response_format`, then `language` (left out for
    /// auto-detect, which Ekko wants for mixed Chinese and English) and one `keywords` field per term.
    nonisolated static func multipartBody(boundary: String, audio: Data, filename: String,
                                          language: EkkoLanguage, keywords: [String]) -> Data {
        var body = Data()
        body.appendMultipart(boundary: boundary, name: "file", filename: filename, mimeType: "audio/wav", data: audio)
        body.appendMultipart(boundary: boundary, name: "model", value: model)
        body.appendMultipart(boundary: boundary, name: "response_format", value: "json")
        if let code = language.code {
            body.appendMultipart(boundary: boundary, name: "language", value: code)
        }
        for keyword in keywords {
            body.appendMultipart(boundary: boundary, name: "keywords", value: keyword)
        }
        body.append(Data("--\(boundary)--\r\n".utf8))
        return body
    }

    /// Reads `{"text": "...", "warnings": [...]}`. Warnings flag doubtful passages (a repeat that was
    /// retried, for example); they are only logged.
    nonisolated static func parseTranscription(_ data: Data) throws -> (text: String, warnings: [String]) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = json["text"] as? String else {
            throw EkkoError.parseError
        }
        let warnings = (json["warnings"] as? [Any] ?? []).map { "\($0)" }
        return (text.trimmingCharacters(in: .whitespacesAndNewlines), warnings)
    }

    /// The error for a non-2xx answer. Ekko's error body is OpenAI's: `{"error": {"message": ...}}`.
    nonisolated static func error(statusCode: Int, body: Data, retryAfter: String?) -> EkkoError {
        let seconds = retryAfter.flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        var message = String(data: body, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
           let error = json["error"] as? [String: Any],
           let text = error["message"] as? String {
            message = text
        }
        switch statusCode {
        case 429: return .busy(retryAfter: seconds)
        case 503: return .unavailable(message: message, retryAfter: seconds)
        default:  return .server(statusCode: statusCode, message: message)
        }
    }

    /// Seconds to wait before the one retry, or nil when the answer is not worth retrying: only a 429
    /// or 503 whose `Retry-After` is at most `maxRetryWait`.
    nonisolated static func retryWait(statusCode: Int, retryAfter: String?) -> Int? {
        guard statusCode == 429 || statusCode == 503,
              let seconds = retryAfter.flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }),
              (0...maxRetryWait).contains(seconds) else { return nil }
        return seconds
    }

    /// A 16kHz mono 16-bit PCM WAV of silence, the same format the recorder writes.
    nonisolated static func silentWAV(seconds: Double) -> Data {
        let sampleRate: UInt32 = 16_000
        let dataSize = UInt32(Double(sampleRate) * seconds) * 2
        var wav = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { wav.append(contentsOf: $0) }
        }
        wav.append(Data("RIFF".utf8)); append(UInt32(36 + dataSize))
        wav.append(Data("WAVEfmt ".utf8)); append(UInt32(16))
        append(UInt16(1)); append(UInt16(1))                  // PCM, mono
        append(sampleRate); append(sampleRate * 2)            // sample rate, byte rate
        append(UInt16(2)); append(UInt16(16))                 // block align, bits per sample
        wav.append(Data("data".utf8)); append(dataSize)
        wav.append(Data(count: Int(dataSize)))
        return wav
    }

    // MARK: - Errors

    enum EkkoError: LocalizedError {
        case invalidEndpoint(String)
        case audioTooShort
        case invalidResponse
        /// 429: every slot is taken. Ekko does not queue; the caller waits and retries.
        case busy(retryAfter: Int?)
        /// 503: the engine is loading or down.
        case unavailable(message: String, retryAfter: Int?)
        case server(statusCode: Int, message: String)
        case parseError

        var errorDescription: String? {
            switch self {
            case .invalidEndpoint(let url):
                return "Invalid Ekko address: \(url)"
            case .audioTooShort:
                return "Audio recording is too short. Please speak for at least 1 second."
            case .invalidResponse:
                return "Invalid response from Ekko."
            case .busy(let seconds):
                return "Ekko is busy. Try again \(seconds.map { "in \($0) s" } ?? "shortly")."
            case .unavailable(let message, let seconds):
                let reason = message.isEmpty ? "" : " (\(message))"
                return "Ekko's engine is not ready\(reason). Try again \(seconds.map { "in \($0) s" } ?? "shortly")."
            case .server(let code, let message):
                return "Ekko error (\(code)): \(message)"
            case .parseError:
                return "Could not parse Ekko's response."
            }
        }
    }
}

// MARK: - Data Multipart Helpers

extension Data {
    nonisolated mutating func appendMultipart(boundary: String, name: String, value: String) {
        append(Data("--\(boundary)\r\n".utf8))
        append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
        append(Data("\(value)\r\n".utf8))
    }

    nonisolated mutating func appendMultipart(boundary: String, name: String, filename: String, mimeType: String, data: Data) {
        append(Data("--\(boundary)\r\n".utf8))
        append(Data("Content-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\n".utf8))
        append(Data("Content-Type: \(mimeType)\r\n\r\n".utf8))
        append(data)
        append(Data("\r\n".utf8))
    }
}
