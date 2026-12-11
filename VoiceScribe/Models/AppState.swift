import SwiftUI
import Combine

// MARK: - App Appearance

enum AppAppearance: String, CaseIterable, Identifiable {
    case system = "system"
    case light  = "light"
    case dark   = "dark"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .system: return "System"
        case .light:  return "Light"
        case .dark:   return "Dark"
        }
    }

    var icon: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light:  return "sun.max.fill"
        case .dark:   return "moon.fill"
        }
    }

    var next: AppAppearance {
        switch self {
        case .system: return .light
        case .light:  return .dark
        case .dark:   return .system
        }
    }
}

// MARK: - App State

@MainActor
class AppState: ObservableObject {
    // --- API Keys (stored in Keychain, debounced) ---
    @Published var openAIAPIKey: String = "" {
        didSet { scheduleKeychainSave(key: "openAIAPIKey", value: openAIAPIKey) }
    }
    @Published var claudeAPIKey: String = "" {
        didSet { scheduleKeychainSave(key: "claudeAPIKey", value: claudeAPIKey) }
    }
    @Published var xaiAPIKey: String = "" {
        didSet { scheduleKeychainSave(key: "xaiAPIKey", value: xaiAPIKey) }
    }
    /// Optional: self-hosted OpenAI-compatible servers often check no key at all.
    @Published var customAIAPIKey: String = "" {
        didSet { scheduleKeychainSave(key: "customAIAPIKey", value: customAIAPIKey) }
    }
    @Published var deepgramAPIKey: String = "" {
        didSet { scheduleKeychainSave(key: "deepgramAPIKey", value: deepgramAPIKey) }
    }

    private var keychainSaveTimers: [String: DispatchWorkItem] = [:]

    private func scheduleKeychainSave(key: String, value: String) {
        keychainSaveTimers[key]?.cancel()
        let work = DispatchWorkItem { KeychainHelper.save(key: key, value: value) }
        keychainSaveTimers[key] = work
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    // --- STT Settings ---
    @Published var sttProvider: STTProvider = .ekko {
        didSet { UserDefaults.standard.set(sttProvider.rawValue, forKey: "sttProvider") }
    }

    // --- Ekko (used when sttProvider == .ekko) ---
    // Its own keys: the removed Local Whisper settings (localWhisperHost/Port/Path/Model, sttLanguage)
    // are left in UserDefaults but never read, so Whisperapy's port 8000 or language `en` cannot reach Ekko.
    /// Ekko on power-linux-4090, over Tailscale by default (the LAN address 192.168.10.7 works at home).
    @Published var ekkoHost: String = "100.91.237.44" {
        didSet { UserDefaults.standard.set(ekkoHost, forKey: "ekkoHost") }
    }
    @Published var ekkoPort: String = "8100" {
        didSet { UserDefaults.standard.set(ekkoPort, forKey: "ekkoPort") }
    }
    /// Auto-detect by default: Ekko asks callers not to set a language for mixed Chinese and English.
    @Published var ekkoLanguage: EkkoLanguage = .auto {
        didSet { UserDefaults.standard.set(ekkoLanguage.rawValue, forKey: "ekkoLanguage") }
    }
    /// Names and jargon for this user's recordings, separated by commas or new lines. Sent with each
    /// request; Ekko's shared personal vocabulary on the server is never changed from here.
    @Published var ekkoKeywords: String = "" {
        didSet { UserDefaults.standard.set(ekkoKeywords, forKey: "ekkoKeywords") }
    }
    /// Live streaming (text while you talk, the default) or one upload after Stop.
    @Published var ekkoMode: EkkoMode = .stream {
        didSet { UserDefaults.standard.set(ekkoMode.rawValue, forKey: "ekkoMode") }
    }
    /// Streaming only. On: the transcript fills in while you speak. Off: it appears only after Stop.
    @Published var ekkoLiveTranscript: Bool = true {
        didSet { UserDefaults.standard.set(ekkoLiveTranscript, forKey: "ekkoLiveTranscript") }
    }
    /// Streaming only: Ekko's `clean` option, which drops fillers (嗯, 呃, um, uh) and stutters ("今今天").
    @Published var ekkoRemoveFillers: Bool = true {
        didSet { UserDefaults.standard.set(ekkoRemoveFillers, forKey: "ekkoRemoveFillers") }
    }

    /// Ekko's server root, `http://<host>:<port>`; `EkkoService` appends the API paths.
    var ekkoBaseURL: String {
        let host = ekkoHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = ekkoPort.trimmingCharacters(in: .whitespacesAndNewlines)
        return "http://\(host):\(port)"
    }

    /// The keywords field as Ekko receives it, split like Deepgram's keyterms.
    var ekkoKeywordList: [String] { Self.termList(ekkoKeywords) }

    // --- Deepgram (used when sttProvider == .deepgram) ---
    /// Deepgram's own language setting: `multi` and the language hints mean nothing to the other providers.
    @Published var deepgramLanguageMode: DeepgramLanguageMode = .mixedChineseEnglish {
        didSet { UserDefaults.standard.set(deepgramLanguageMode.rawValue, forKey: "deepgramLanguageMode") }
    }
    /// Names and jargon to boost, separated by commas or new lines.
    @Published var deepgramKeyterms: String = "" {
        didSet { UserDefaults.standard.set(deepgramKeyterms, forKey: "deepgramKeyterms") }
    }
    /// On: the transcript fills in while you speak. Off: it appears only after Stop.
    @Published var deepgramLiveTranscript: Bool = true {
        didSet { UserDefaults.standard.set(deepgramLiveTranscript, forKey: "deepgramLiveTranscript") }
    }

    /// The keyterms field as Deepgram receives it.
    var deepgramKeytermList: [String] { Self.termList(deepgramKeyterms) }

    /// A terms field split on commas (ASCII or full-width) and new lines, trimmed, empties dropped.
    /// Spaces stay: "customer service" is one phrase.
    nonisolated static func termList(_ field: String) -> [String] {
        field
            .components(separatedBy: CharacterSet.newlines.union(CharacterSet(charactersIn: ",，")))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    // --- AI Refinement Settings ---
    @Published var aiProvider: AIProvider = .claude {
        didSet { UserDefaults.standard.set(aiProvider.rawValue, forKey: "aiProvider") }
    }
    @Published var aiModel: String = "claude-sonnet-4-20250514" {
        didSet { UserDefaults.standard.set(aiModel, forKey: "aiModel") }
    }

    // --- OpenAI-compatible endpoint (used when aiProvider == .openAICompatible) ---
    /// Endpoint root including the version prefix the server expects, e.g. http://192.168.10.7:8080/v1.
    @Published var customAIBaseURL: String = "" {
        didSet { UserDefaults.standard.set(customAIBaseURL, forKey: "customAIBaseURL") }
    }
    @Published var customAIModel: String = "" {
        didSet { UserDefaults.standard.set(customAIModel, forKey: "customAIModel") }
    }
    @Published var refinementMode: RefinementMode = .cleanup {
        didSet { UserDefaults.standard.set(refinementMode.rawValue, forKey: "refinementMode") }
    }

    // --- Editor Settings ---
    @Published var fontSize: Double = 16 {
        didSet { UserDefaults.standard.set(fontSize, forKey: "fontSize") }
    }
    @Published var autoRefineOnStop: Bool = false {
        didSet { UserDefaults.standard.set(autoRefineOnStop, forKey: "autoRefineOnStop") }
    }
    @Published var autoCopyOnTranscribe: Bool = true {
        didSet { UserDefaults.standard.set(autoCopyOnTranscribe, forKey: "autoCopyOnTranscribe") }
    }
    @Published var autoCopyOnRefine: Bool = true {
        didSet { UserDefaults.standard.set(autoCopyOnRefine, forKey: "autoCopyOnRefine") }
    }

    // --- Appearance ---
    @Published var appAppearance: AppAppearance = .system {
        didSet { UserDefaults.standard.set(appAppearance.rawValue, forKey: "appAppearance") }
    }

    // --- Runtime State ---
    @Published var isRecording = false
    @Published var isRefining = false
    @Published var isTranscribing = false
    @Published var statusMessage = "Ready"
    /// Set when Ekko's launch health check, a click on the STT badge or Settings' Test Connection
    /// fails; nil otherwise.
    @Published var ekkoHealthError: String?
    /// Set when a click on the STT badge or Settings' Test Connection fails for Deepgram. Deepgram is
    /// not checked at launch: each check sends 1 s of audio, which uses a little of the quota.
    @Published var deepgramConnectionError: String?
    @Published var transcribedText = ""
    @Published var refinedText = ""
    @Published var showingRefined = false
    @Published var history: [TranscriptionEntry] = []

    init() {
        let defaults = UserDefaults.standard

        // One-time migration from UserDefaults to Keychain
        if !defaults.bool(forKey: "keychainMigrationDone") {
            for key in ["openAIAPIKey", "claudeAPIKey", "xaiAPIKey"] {
                if let value = defaults.string(forKey: key), !value.isEmpty {
                    KeychainHelper.save(key: key, value: value)
                    defaults.removeObject(forKey: key)
                    print("[Keychain] Migrated \(key) from UserDefaults to Keychain")
                }
            }
            defaults.set(true, forKey: "keychainMigrationDone")
        }

        // Migrate old display-string enum values to stable identifiers
        Self.migrateEnumValues(defaults)

        // Load API keys from Keychain (using _prop to skip didSet)
        _openAIAPIKey = Published(wrappedValue: KeychainHelper.load(key: "openAIAPIKey"))
        _claudeAPIKey = Published(wrappedValue: KeychainHelper.load(key: "claudeAPIKey"))
        _xaiAPIKey = Published(wrappedValue: KeychainHelper.load(key: "xaiAPIKey"))
        _customAIAPIKey = Published(wrappedValue: KeychainHelper.load(key: "customAIAPIKey"))
        _deepgramAPIKey = Published(wrappedValue: KeychainHelper.load(key: "deepgramAPIKey"))

        // Load settings from UserDefaults (using _prop to skip didSet)
        if let raw = defaults.string(forKey: "sttProvider"),
           let val = STTProvider(rawValue: raw) {
            _sttProvider = Published(wrappedValue: val)
        }
        if let v = defaults.string(forKey: "ekkoHost") { _ekkoHost = Published(wrappedValue: v) }
        if let v = defaults.string(forKey: "ekkoPort") { _ekkoPort = Published(wrappedValue: v) }
        if let raw = defaults.string(forKey: "ekkoLanguage"),
           let val = EkkoLanguage(rawValue: raw) {
            _ekkoLanguage = Published(wrappedValue: val)
        }
        if let v = defaults.string(forKey: "ekkoKeywords") { _ekkoKeywords = Published(wrappedValue: v) }
        if let raw = defaults.string(forKey: "ekkoMode"),
           let val = EkkoMode(rawValue: raw) {
            _ekkoMode = Published(wrappedValue: val)
        }
        if defaults.object(forKey: "ekkoLiveTranscript") != nil {
            _ekkoLiveTranscript = Published(wrappedValue: defaults.bool(forKey: "ekkoLiveTranscript"))
        }
        if defaults.object(forKey: "ekkoRemoveFillers") != nil {
            _ekkoRemoveFillers = Published(wrappedValue: defaults.bool(forKey: "ekkoRemoveFillers"))
        }
        if let raw = defaults.string(forKey: "deepgramLanguageMode"),
           let val = DeepgramLanguageMode(rawValue: raw) {
            _deepgramLanguageMode = Published(wrappedValue: val)
        }
        if let v = defaults.string(forKey: "deepgramKeyterms") { _deepgramKeyterms = Published(wrappedValue: v) }
        if defaults.object(forKey: "deepgramLiveTranscript") != nil {
            _deepgramLiveTranscript = Published(wrappedValue: defaults.bool(forKey: "deepgramLiveTranscript"))
        }

        if let raw = defaults.string(forKey: "aiProvider"),
           let val = AIProvider(rawValue: raw) {
            _aiProvider = Published(wrappedValue: val)
        }
        if let v = defaults.string(forKey: "aiModel") { _aiModel = Published(wrappedValue: v) }
        if let v = defaults.string(forKey: "customAIBaseURL") { _customAIBaseURL = Published(wrappedValue: v) }
        if let v = defaults.string(forKey: "customAIModel") { _customAIModel = Published(wrappedValue: v) }
        if let raw = defaults.string(forKey: "refinementMode"),
           let val = RefinementMode(rawValue: raw) {
            _refinementMode = Published(wrappedValue: val)
        }

        if defaults.object(forKey: "fontSize") != nil {
            _fontSize = Published(wrappedValue: defaults.double(forKey: "fontSize"))
        }
        if defaults.object(forKey: "autoRefineOnStop") != nil {
            _autoRefineOnStop = Published(wrappedValue: defaults.bool(forKey: "autoRefineOnStop"))
        }
        if defaults.object(forKey: "autoCopyOnTranscribe") != nil {
            _autoCopyOnTranscribe = Published(wrappedValue: defaults.bool(forKey: "autoCopyOnTranscribe"))
        }
        if defaults.object(forKey: "autoCopyOnRefine") != nil {
            _autoCopyOnRefine = Published(wrappedValue: defaults.bool(forKey: "autoCopyOnRefine"))
        }

        if let raw = defaults.string(forKey: "appAppearance"),
           let val = AppAppearance(rawValue: raw) {
            _appAppearance = Published(wrappedValue: val)
        }
    }

    /// Migrate old display-string enum raw values to stable identifiers, and removed providers to their replacement
    private static func migrateEnumValues(_ defaults: UserDefaults) {
        let sttMap = [
            // Ekko replaced Local Whisper (Whisperapy) on 2026-12-11.
            "local_whisper": STTProvider.ekko.rawValue,
            "Local Whisper": STTProvider.ekko.rawValue,
            // The OpenAI providers were removed; whoever had one selected gets the default.
            "OpenAI Whisper": STTProvider.ekko.rawValue,
            "GPT-4o Transcribe": STTProvider.ekko.rawValue,
            "openai_whisper": STTProvider.ekko.rawValue,
            "gpt4o_transcribe": STTProvider.ekko.rawValue
        ]
        if let old = defaults.string(forKey: "sttProvider"), let new = sttMap[old] {
            defaults.set(new, forKey: "sttProvider")
            print("[Migration] sttProvider: \(old) -> \(new)")
        }

        let aiMap = [
            "Claude (Anthropic)": AIProvider.claude.rawValue,
            "OpenAI": AIProvider.openai.rawValue,
            "xAI (Grok)": AIProvider.xai.rawValue
        ]
        if let old = defaults.string(forKey: "aiProvider"), let new = aiMap[old] {
            defaults.set(new, forKey: "aiProvider")
            print("[Migration] aiProvider: \(old) -> \(new)")
        }

        let modeMap = [
            "Clean Up": RefinementMode.cleanup.rawValue,
            "Formal / Professional": RefinementMode.formal.rawValue,
            "Casual": RefinementMode.casual.rawValue,
            "Bullet Points": RefinementMode.bullets.rawValue,
            "Email Draft": RefinementMode.email.rawValue,
            "Summarize": RefinementMode.summary.rawValue,
            "Technical Writing": RefinementMode.technical.rawValue,
            "Translate EN \u{2194} CN": RefinementMode.translate.rawValue,
            "Custom Prompt": RefinementMode.custom.rawValue
        ]
        if let old = defaults.string(forKey: "refinementMode"), let new = modeMap[old] {
            defaults.set(new, forKey: "refinementMode")
            print("[Migration] refinementMode: \(old) -> \(new)")
        }
    }

    // MARK: - Computed Properties

    var currentAIApiKey: String {
        switch aiProvider {
        case .claude: return claudeAPIKey
        case .openai: return openAIAPIKey
        case .xai:    return xaiAPIKey
        case .openAICompatible: return customAIAPIKey
        }
    }

    /// The model sent to the current provider. The OpenAI-compatible endpoint has its own
    /// free-text model setting; the built-in providers share `aiModel`.
    var currentAIModel: String {
        aiProvider == .openAICompatible ? customAIModel : aiModel
    }

    /// The endpoint root for the current provider: built in, or the user's Base URL.
    var currentAIBaseURL: String {
        aiProvider == .openAICompatible ? customAIBaseURL : aiProvider.baseURL
    }

    /// Whether the provider can be used: a key for the built-in services, a Base URL for the
    /// OpenAI-compatible endpoint (its key is optional).
    func isConfigured(_ provider: AIProvider) -> Bool {
        switch provider {
        case .claude: return !claudeAPIKey.isEmpty
        case .openai: return !openAIAPIKey.isEmpty
        case .xai:    return !xaiAPIKey.isEmpty
        case .openAICompatible: return !customAIBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// Whether the STT provider has the key it needs. Ekko has no auth.
    func isConfigured(_ provider: STTProvider) -> Bool {
        Self.isConfigured(provider, deepgramKey: deepgramAPIKey)
    }

    /// Takes the key as an argument so the unit tests never have to set one: the Keychain they would
    /// write to is the user's real one.
    nonisolated static func isConfigured(_ provider: STTProvider, deepgramKey: String) -> Bool {
        switch provider {
        case .ekko: return true
        case .deepgram: return !deepgramKey.isEmpty
        }
    }

    // MARK: - History Management

    func addHistoryEntry(_ entry: TranscriptionEntry) {
        history.insert(entry, at: 0)
        if history.count > 50 {
            history = Array(history.prefix(50))
        }
        print("[History] Added entry (total: \(history.count))")
    }
}

// MARK: - STT Provider

/// Ekko streams the audio while recording (`EkkoStream`, the default) or uploads the WAV after Stop
/// (`EkkoService`, also the stream's fallback); Deepgram streams (`DeepgramStream`).
enum STTProvider: String, CaseIterable, Identifiable, Codable {
    case ekko             = "ekko"
    case deepgram         = "deepgram"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .ekko:            return "Ekko"
        case .deepgram:        return "Deepgram Nova-3"
        }
    }

    var description: String {
        switch self {
        case .ekko:            return "Ekko, the private speech-to-text server on the home lab — live text while you talk, no key, audio not kept"
        case .deepgram:        return "Deepgram streaming — the text is ready the moment you stop"
        }
    }
}

// MARK: - Ekko Mode

/// How VoiceScribe uses Ekko. Persisted raw values.
enum EkkoMode: String, CaseIterable, Identifiable {
    /// WebSocket `/v1/stream` while recording; the WAV is uploaded instead if the stream fails.
    case stream = "stream"
    /// One `POST /v1/audio/transcriptions` after Stop.
    case upload = "upload"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .stream: return "Live (text while you talk)"
        case .upload: return "Upload after Stop"
        }
    }
}

// MARK: - Ekko Language

/// The language Ekko is told to expect. Auto-detect sends none, which is what Ekko wants for mixed
/// Chinese and English.
enum EkkoLanguage: String, CaseIterable, Identifiable {
    case auto    = "auto"
    case chinese = "zh"
    case english = "en"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto:    return "Auto-detect (Chinese + English)"
        case .chinese: return "Chinese"
        case .english: return "English"
        }
    }

    /// The `language` form field, or nil to leave it out. Nonisolated for `EkkoService.multipartBody`.
    nonisolated var code: String? {
        self == .auto ? nil : rawValue
    }
}

// MARK: - Deepgram Language Mode

/// What Deepgram listens for. Mixed mode is Nova-3's code-switching model, hinted toward the two
/// languages so it does not mistake a short phrase for a third one.
enum DeepgramLanguageMode: String, CaseIterable, Identifiable {
    case mixedChineseEnglish = "multi_zh_en"
    case english             = "en"
    case chinese             = "zh"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .mixedChineseEnglish: return "Chinese + English (mixed)"
        case .english:             return "English"
        case .chinese:             return "Chinese (Mandarin)"
        }
    }

    /// The `language` query item, plus `language_hint`s for the code-switching model (hints are
    /// ignored with any other language). Nonisolated for `DeepgramStream.listenURL`.
    nonisolated var queryItems: [URLQueryItem] {
        switch self {
        case .mixedChineseEnglish:
            return [URLQueryItem(name: "language", value: "multi"),
                    URLQueryItem(name: "language_hint", value: "zh"),
                    URLQueryItem(name: "language_hint", value: "en")]
        case .english:
            return [URLQueryItem(name: "language", value: "en")]
        case .chinese:
            return [URLQueryItem(name: "language", value: "zh")]
        }
    }
}

// MARK: - AI Provider

enum AIProvider: String, CaseIterable, Identifiable, Codable {
    case claude = "claude"
    case openai = "openai"
    case xai    = "xai"
    /// Any server speaking the OpenAI Chat Completions API (vLLM, llama.cpp, Ollama, LiteLLM, an
    /// AI hub…). Its Base URL, key and model are settings on `AppState`, not properties here.
    case openAICompatible = "openai_compatible"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .claude: return "Claude (Anthropic)"
        case .openai: return "OpenAI"
        case .xai:    return "xAI (Grok)"
        case .openAICompatible: return "OpenAI-compatible"
        }
    }

    /// Empty for the OpenAI-compatible endpoint: its model is `AppState.customAIModel`.
    var defaultModel: String {
        switch self {
        case .claude: return "claude-sonnet-4-20250514"
        case .openai: return "gpt-4o"
        case .xai:    return "grok-3-mini"
        case .openAICompatible: return ""
        }
    }

    /// Endpoint root including the API version prefix; `AIService` appends `messages`,
    /// `chat/completions` or `models`. Empty for the OpenAI-compatible endpoint: its root is
    /// `AppState.customAIBaseURL`.
    var baseURL: String {
        switch self {
        case .claude: return "https://api.anthropic.com/v1"
        case .openai: return "https://api.openai.com/v1"
        case .xai:    return "https://api.x.ai/v1"
        case .openAICompatible: return ""
        }
    }

    /// The built-in services reject unauthenticated calls; a self-hosted endpoint may not check a key.
    var requiresAPIKey: Bool {
        self != .openAICompatible
    }
}

// MARK: - Refinement Mode

enum RefinementMode: String, CaseIterable, Identifiable, Codable {
    case cleanup    = "cleanup"
    case formal     = "formal"
    case casual     = "casual"
    case bullets    = "bullets"
    case email      = "email"
    case summary    = "summary"
    case technical  = "technical"
    case translate  = "translate"
    case custom     = "custom"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .cleanup:   return "Clean Up"
        case .formal:    return "Formal / Professional"
        case .casual:    return "Casual"
        case .bullets:   return "Bullet Points"
        case .email:     return "Email Draft"
        case .summary:   return "Summarize"
        case .technical: return "Technical Writing"
        case .translate: return "Translate EN \u{2194} CN"
        case .custom:    return "Custom Prompt"
        }
    }

    var icon: String {
        switch self {
        case .cleanup:   return "sparkles"
        case .formal:    return "briefcase"
        case .casual:    return "face.smiling"
        case .bullets:   return "list.bullet"
        case .email:     return "envelope"
        case .summary:   return "doc.text.magnifyingglass"
        case .technical: return "wrench.and.screwdriver"
        case .translate: return "globe"
        case .custom:    return "terminal"
        }
    }

    var systemPrompt: String {
        switch self {
        case .cleanup:
            return """
            Clean up this speech-to-text transcription: fix grammar, punctuation, \
            remove filler words (um, uh, like, you know), and make it read naturally. \
            Preserve the original meaning and tone. Return ONLY the cleaned text.
            """
        case .formal:
            return """
            Rewrite this speech-to-text transcription in a formal, professional tone. \
            Fix grammar, improve vocabulary, and structure it properly. \
            Return ONLY the rewritten text.
            """
        case .casual:
            return """
            Clean up this speech-to-text transcription while keeping a casual, friendly tone. \
            Fix obvious errors but maintain the conversational feel. \
            Return ONLY the cleaned text.
            """
        case .bullets:
            return """
            Convert this speech-to-text transcription into well-organized bullet points. \
            Group related ideas together. Fix any grammar issues. \
            Return ONLY the bullet points.
            """
        case .email:
            return """
            Convert this speech-to-text transcription into a well-formatted email. \
            Include an appropriate greeting and sign-off. Fix grammar and structure. \
            Return ONLY the email text.
            """
        case .summary:
            return """
            Summarize the key points from this speech-to-text transcription concisely. \
            Return ONLY the summary.
            """
        case .technical:
            return """
            Rewrite this speech-to-text transcription in clear technical writing style. \
            Use precise language, proper terminology, and logical structure. \
            Return ONLY the rewritten text.
            """
        case .translate:
            return """
            Detect the language of this transcription. \
            If it is in Chinese, translate it to natural, fluent English. \
            If it is in English, translate it to natural, fluent Simplified Chinese. \
            Return ONLY the translated text.
            """
        case .custom:
            return ""
        }
    }
}

// MARK: - History Entry

struct TranscriptionEntry: Identifiable {
    let id: UUID
    let date: Date
    var rawText: String
    var refinedText: String?
    var mode: RefinementMode

    init(rawText: String, refinedText: String? = nil, mode: RefinementMode = .cleanup) {
        self.id = UUID()
        self.date = Date()
        self.rawText = rawText
        self.refinedText = refinedText
        self.mode = mode
    }
}
