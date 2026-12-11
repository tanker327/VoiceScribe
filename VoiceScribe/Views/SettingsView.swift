import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var appState: AppState
    @State private var modelLoadError: String?
    @State private var availableModels: [String] = []
    @State private var isLoadingModels = false
    @State private var modelLoadCooldown = false
    @State private var modelCache: [AIProvider: [String]] = [:]
    @State private var isTestingEkko = false
    @State private var ekkoTestResult: Result<String, Error>?
    @State private var isTestingDeepgram = false
    @State private var deepgramTestResult: Result<String, Error>?

    var body: some View {
        TabView {
            apiKeysTab
                .tabItem { Label("API Keys", systemImage: "key") }

            sttTab
                .tabItem { Label("Transcription", systemImage: "mic") }

            aiAndGeneralTab
                .tabItem { Label("AI & General", systemImage: "brain") }
        }
        .frame(width: 520, height: 480)
    }

    // MARK: - API Keys Tab

    private var apiKeysTab: some View {
        Form {
            Section("OpenAI") {
                SecureField("API Key", text: $appState.openAIAPIKey, prompt: Text("sk-..."))
                Text("Used for OpenAI refinement.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Section("Claude (Anthropic)") {
                SecureField("API Key", text: $appState.claudeAPIKey, prompt: Text("sk-ant-..."))
                Text("Used for Claude AI refinement.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Section("xAI (Grok)") {
                SecureField("API Key", text: $appState.xaiAPIKey, prompt: Text("xai-..."))
                Text("Used for Grok AI refinement.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Section("Deepgram") {
                SecureField("API Key", text: $appState.deepgramAPIKey, prompt: Text("Deepgram API key"))
                Text("Used for Deepgram Nova-3 streaming transcription.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    // MARK: - Speech-to-Text Tab

    private var sttTab: some View {
        Form {
            Section("Speech-to-Text Provider") {
                Picker("Provider", selection: $appState.sttProvider) {
                    ForEach(STTProvider.allCases) { provider in
                        HStack {
                            Text(provider.displayName)
                            if !appState.isConfigured(provider) {
                                Text("(No API key)")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.red)
                            }
                        }
                        .tag(provider)
                    }
                }
                .pickerStyle(.radioGroup)

                Text(appState.sttProvider.description)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            switch appState.sttProvider {
            case .ekko:
                Section("Ekko Server") {
                    TextField("Host", text: $appState.ekkoHost, prompt: Text("100.91.237.44"))
                    TextField("Port", text: $appState.ekkoPort, prompt: Text("8100"))

                    Text("Tailscale address by default; at home the LAN address 192.168.10.7 works too.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)

                    connectionTestRow(isTesting: isTestingEkko, result: ekkoTestResult, action: testEkko)
                }

                Section("Recognition") {
                    Picker("Transcription", selection: $appState.ekkoMode) {
                        ForEach(EkkoMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    if appState.ekkoMode == .stream {
                        Toggle("Show live transcript while recording", isOn: $appState.ekkoLiveTranscript)
                        Toggle("Remove filler words and stutters", isOn: $appState.ekkoRemoveFillers)
                    }
                    Picker("Language", selection: $appState.ekkoLanguage) {
                        ForEach(EkkoLanguage.allCases) { language in
                            Text(language.displayName).tag(language)
                        }
                    }
                    TextField("Keywords", text: $appState.ekkoKeywords,
                              prompt: Text("Brewer, homelab, Kubernetes"), axis: .vertical)
                        .lineLimit(1...4)

                    Text(appState.ekkoMode == .stream
                         ? "Live mode shows the words as you speak (the ones still being recognized are dimmed) and uses your personal vocabulary on the Ekko server. If the live connection fails, the recording is uploaded after Stop instead. Auto-detect handles Chinese and English in the same sentence. Keywords (comma-separated) help Ekko spell names and jargon."
                         : "The recording is uploaded once you press Stop. Auto-detect handles Chinese and English in the same sentence. Keywords (comma-separated) help Ekko spell names and jargon.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .onChange(of: [appState.ekkoBaseURL, appState.ekkoMode.rawValue, appState.ekkoLanguage.rawValue,
                               appState.ekkoKeywords, String(appState.ekkoRemoveFillers)]) {
                    // The old result no longer applies to the new settings.
                    ekkoTestResult = nil
                    appState.ekkoHealthError = nil
                }

            case .deepgram:
                Section("Deepgram") {
                    Picker("Language", selection: $appState.deepgramLanguageMode) {
                        ForEach(DeepgramLanguageMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    TextField("Keyterms", text: $appState.deepgramKeyterms,
                              prompt: Text("Brewer, homelab, Kubernetes"), axis: .vertical)
                        .lineLimit(1...4)
                    Toggle("Show live transcript while recording", isOn: $appState.deepgramLiveTranscript)

                    Text("Mixed mode understands Chinese and English in the same sentence. Keyterms (comma-separated, about 100 words in total) help with names and jargon. The live transcript dims the words Deepgram is still recognizing.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)

                    connectionTestRow(isTesting: isTestingDeepgram, result: deepgramTestResult, action: testDeepgram)
                }
                .onChange(of: [appState.deepgramAPIKey, appState.deepgramLanguageMode.rawValue, appState.deepgramKeyterms]) {
                    // The old result no longer applies to the new settings.
                    deepgramTestResult = nil
                    appState.deepgramConnectionError = nil
                }
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    // MARK: - AI & General Tab

    private var aiAndGeneralTab: some View {
        Form {
            Section("AI Refinement") {
                Picker("Provider", selection: $appState.aiProvider) {
                    ForEach(AIProvider.allCases) { provider in
                        if appState.isConfigured(provider) {
                            Text(provider.displayName).tag(provider)
                        } else {
                            Text("\(provider.displayName) \(provider.requiresAPIKey ? "(No API key)" : "(No endpoint)")")
                                .tag(provider)
                        }
                    }
                }

                modelPickerSection

                Picker("Mode", selection: $appState.refinementMode) {
                    ForEach(RefinementMode.allCases) { mode in
                        Label(mode.displayName, systemImage: mode.icon).tag(mode)
                    }
                }
            }

            if appState.aiProvider == .openAICompatible {
                Section("OpenAI-compatible Endpoint") {
                    TextField("Base URL", text: $appState.customAIBaseURL, prompt: Text("http://192.168.10.7:8080/v1"))
                    SecureField("API Key", text: $appState.customAIAPIKey, prompt: Text("Optional"))

                    Text("Any server that speaks the OpenAI Chat Completions API: an AI hub, vLLM, llama.cpp, Ollama, LiteLLM, LM Studio… Include the version prefix the server expects (usually /v1); the app appends /chat/completions and /models. Leave the key empty if the server does not check one.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            Section("Editor") {
                HStack {
                    Text("Font size")
                    Slider(value: $appState.fontSize, in: 10...24, step: 1)
                    Text("\(Int(appState.fontSize)) pt")
                        .font(.system(size: 11, design: .monospaced))
                        .frame(width: 40)
                }
            }

            Section("Automation") {
                Toggle("Auto-refine after recording stops", isOn: $appState.autoRefineOnStop)
                Toggle("Auto-copy transcription to clipboard", isOn: $appState.autoCopyOnTranscribe)
                Toggle("Auto-copy refined text to clipboard", isOn: $appState.autoCopyOnRefine)
            }

            Section("Keyboard Shortcuts") {
                shortcutRow("Double-click", "Edit the text (read-only otherwise)")
                shortcutRow("Esc", "Finish editing")
                shortcutRow("Space", "Start / Stop recording")
                shortcutRow("A", "Append recording / Stop")
                shortcutRow("R", "Refine transcription")
                shortcutRow("⌥R", "Start / Stop recording")
                shortcutRow("⌥A", "Toggle append recording")
                shortcutRow("⌥E", "Refine transcription")
                shortcutRow("⌥C", "Copy current text")
                shortcutRow("⌘⌫", "Clear editor")
            }

            Section("About") {
                HStack {
                    Text("VoiceScribe")
                        .font(.system(size: 13, weight: .semibold))
                    Text("v1.0")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Text("Speech-to-text with AI refinement for macOS.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .padding()
        .onChange(of: appState.aiProvider) { _, newVal in
            // The OpenAI-compatible endpoint keeps its own model setting across switches.
            if newVal != .openAICompatible {
                appState.aiModel = newVal.defaultModel
            }
            modelLoadError = nil
            availableModels = modelCache[newVal] ?? []
        }
        .onChange(of: appState.customAIBaseURL) { _, _ in
            // A model list belongs to the server it came from.
            modelCache[.openAICompatible] = nil
            if appState.aiProvider == .openAICompatible {
                availableModels = []
                modelLoadError = nil
            }
        }
    }

    // MARK: - Model Picker

    private var modelPickerSection: some View {
        Group {
            if appState.aiProvider == .openAICompatible {
                // The model id is free text here; the list from /models is a helper, not a constraint.
                HStack {
                    TextField("Model", text: $appState.customAIModel, prompt: Text("e.g. qwen3.8-27b"))
                    if !availableModels.isEmpty {
                        Menu {
                            ForEach(availableModels, id: \.self) { modelId in
                                Button(modelId) { appState.customAIModel = modelId }
                            }
                        } label: {
                            Image(systemName: "chevron.up.chevron.down")
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .help("Pick one of the loaded models")
                    }
                    loadModelsButton
                }
            } else if availableModels.isEmpty {
                HStack {
                    Text("Model: \(appState.aiModel)")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer()
                    loadModelsButton
                }
            } else {
                Picker("Model", selection: $appState.aiModel) {
                    ForEach(availableModels, id: \.self) { modelId in
                        Text(modelId).tag(modelId)
                    }
                }
            }

            if let error = modelLoadError {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
            }
        }
    }

    private var loadModelsButton: some View {
        Button(action: loadModels) {
            if isLoadingModels {
                ProgressView()
                    .scaleEffect(0.6)
                    .frame(width: 16, height: 16)
            } else {
                Label("Load Models", systemImage: "arrow.clockwise")
            }
        }
        .disabled(isLoadingModels || modelLoadCooldown)
        .font(.system(size: 11))
    }

    @State private var modelLoadTask: Task<Void, Never>?
    @State private var cooldownTask: Task<Void, Never>?

    private func loadModels() {
        guard !isLoadingModels, !modelLoadCooldown else { return }

        let provider = appState.aiProvider
        let apiKey = appState.currentAIApiKey
        let baseURL = appState.currentAIBaseURL

        modelLoadError = nil
        isLoadingModels = true

        modelLoadTask?.cancel()
        modelLoadTask = Task {
            do {
                let models = try await AIService.shared.fetchModels(provider: provider, apiKey: apiKey, baseURL: baseURL)
                guard !Task.isCancelled else { return }
                availableModels = models
                modelCache[provider] = models
                isLoadingModels = false
                startCooldown()
                if provider == .openAICompatible {
                    // Never replace a model the user typed; only fill an empty field.
                    if appState.customAIModel.isEmpty, let first = models.first {
                        appState.customAIModel = first
                    }
                } else if !models.contains(appState.aiModel), let first = models.first {
                    appState.aiModel = first
                }
            } catch {
                guard !Task.isCancelled else { return }
                isLoadingModels = false
                startCooldown()
                modelLoadError = error.localizedDescription
            }
        }
    }

    /// Live mode streams 1 s of silence over the WebSocket (checks the stream and every setting);
    /// upload mode posts 1 s of silence.
    private func testEkko() {
        let baseURL = appState.ekkoBaseURL
        let mode = appState.ekkoMode
        let language = appState.ekkoLanguage
        let keywords = appState.ekkoKeywordList
        let removeFillers = appState.ekkoRemoveFillers

        ekkoTestResult = nil
        isTestingEkko = true
        Task {
            do {
                let message: String
                switch mode {
                case .stream:
                    try await EkkoStream.testConnection(baseURL: baseURL, language: language,
                                                        keywords: keywords, removeFillers: removeFillers)
                    message = "Connected. Ekko's live transcription accepted the settings."
                case .upload:
                    let text = try await EkkoService.shared.testConnection(baseURL: baseURL, language: language, keywords: keywords)
                    message = text.isEmpty ? "Connected. Ekko accepted the test audio." : "Connected. Ekko returned: \(text)"
                }
                print("[STT] Test succeeded: \(baseURL) (\(mode.rawValue))")
                ekkoTestResult = .success(message)
                appState.ekkoHealthError = nil
            } catch {
                print("[STT] Test failed: \(baseURL): \(error.localizedDescription)")
                ekkoTestResult = .failure(error)
                appState.ekkoHealthError = error.localizedDescription
            }
            isTestingEkko = false
        }
    }

    private func testDeepgram() {
        let apiKey = appState.deepgramAPIKey
        let languageMode = appState.deepgramLanguageMode
        let keyterms = appState.deepgramKeytermList

        deepgramTestResult = nil
        isTestingDeepgram = true
        Task {
            do {
                try await DeepgramStream.testConnection(apiKey: apiKey, languageMode: languageMode, keyterms: keyterms)
                deepgramTestResult = .success("Connected. Deepgram accepted the key and settings.")
                appState.deepgramConnectionError = nil
            } catch {
                print("[Deepgram] Test failed: \(error.localizedDescription)")
                deepgramTestResult = .failure(error)
                appState.deepgramConnectionError = error.localizedDescription
            }
            isTestingDeepgram = false
        }
    }

    private func startCooldown() {
        modelLoadCooldown = true
        cooldownTask?.cancel()
        cooldownTask = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            modelLoadCooldown = false
        }
    }

    // MARK: - Helpers

    /// A Test Connection button with the last result under it (the success value is the message).
    @ViewBuilder
    private func connectionTestRow(isTesting: Bool, result: Result<String, Error>?,
                                   action: @escaping () -> Void) -> some View {
        HStack {
            Button(action: action) {
                if isTesting {
                    ProgressView()
                        .scaleEffect(0.6)
                        .frame(width: 16, height: 16)
                } else {
                    Label("Test Connection", systemImage: "network")
                }
            }
            .disabled(isTesting)
            Spacer()
        }

        switch result {
        case .success(let message):
            Label(message, systemImage: "checkmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.green)
        case .failure(let error):
            Label(error.localizedDescription, systemImage: "xmark.octagon.fill")
                .font(.system(size: 11))
                .foregroundStyle(.red)
                .textSelection(.enabled)
        case nil:
            EmptyView()
        }
    }

    private func shortcutRow(_ key: String, _ desc: String) -> some View {
        HStack {
            Text(key)
                .font(.system(size: 12, design: .monospaced))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color(nsColor: .controlBackgroundColor))
                .cornerRadius(4)
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(Color.secondary.opacity(0.3), lineWidth: 0.5)
                )
            Text(desc)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
    }
}
