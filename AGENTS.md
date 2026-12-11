# VoiceScribe

VoiceScribe is a **macOS SwiftUI app** for speech-to-text transcription with AI-powered text refinement. It records audio and transcribes it with an STT backend (Ekko, the home lab's own speech-to-text server, or Deepgram; both stream while recording so the text appears as you talk), then optionally refines the transcript using an LLM (Claude, OpenAI, xAI, or any OpenAI-compatible endpoint such as a self-hosted model server).

This file is the guide for agents and people working in this repo (`CLAUDE.md` just includes it).

## Project Overview

- **Platform**: macOS 14.0+ (Sonoma). One main `Window` scene plus a `Settings` scene.
- **Toolchain**: Swift / SwiftUI. The project enables `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` and `SWIFT_APPROACHABLE_CONCURRENCY`, so build with **Xcode 26 or newer**.
- **Bundle ID**: `com.voicescribe.app.VoiceScribe`. Keychain service name: `com.voicescribe`.
- **Version**: set only in the build settings, `MARKETING_VERSION` (1.1) and `CURRENT_PROJECT_VERSION` (build 2), in all six configurations; `Info.plist` reads them through `$(MARKETING_VERSION)` and `$(CURRENT_PROJECT_VERSION)`.
- **No SPM dependencies** — all networking is raw `URLSession` / `URLRequest`. No linter or formatter is configured.

## Build & Run

Open `VoiceScribe.xcodeproj` in Xcode and press ⌘R. The `VoiceScribe` scheme is not shared (it lives in `xcuserdata/`), so on a fresh clone or worktree open the project in Xcode once before using `xcodebuild` if `xcodebuild -list` shows no scheme. No env files or installs are needed. UI tests need macOS Automation Mode (`automationmodetool` reports that this Mac asks for authentication to enable it); a full `test` run once failed with "Timed out while enabling automation mode", and running the UI tests again on their own passed.

```bash
# Build from terminal
xcodebuild -project VoiceScribe.xcodeproj -scheme VoiceScribe -configuration Debug build

# Run tests
xcodebuild -project VoiceScribe.xcodeproj -scheme VoiceScribe test

# Run one unit test suite / one UI test class
xcodebuild -project VoiceScribe.xcodeproj -scheme VoiceScribe -destination 'platform=macOS' -only-testing:VoiceScribeTests/AIServiceParsingTests test
xcodebuild -project VoiceScribe.xcodeproj -scheme VoiceScribe -destination 'platform=macOS' -only-testing:VoiceScribeUITests/VoiceScribeUITests test
```

Unit tests use Swift Testing (`import Testing` / `@Test`) and run inside the app process. They cover the AI response parsers, the temperature rule, the endpoint URL joining and auth headers, the configuration checks that fail before any request, `AppState`'s per-provider resolution (those tests restore the settings they touch, because they share the app's UserDefaults, and never set an API key: the Keychain is the user's real one, so key logic is tested through static seams like `AppState.isConfigured(_:deepgramKey:)`), Ekko's URL joining, request body, response and error parsing and retry rule, the audio downsampler and PCM16 conversion, and Deepgram's URL building, message parsing, transcript accumulation and error mapping through `nonisolated static` seams on the services (no network or microphone needed). `EkkoStream` is tested end to end through a fake `EkkoSocket` and an upload spy (`VoiceScribeTests/EkkoStreamTests.swift`): frame order (`start` first, buffered audio, `stop`), 100 ms framing, sentence joining, every failure path falling back to the upload exactly once, the finish timeout, and cancel. A local WebSocket server is not an option: the tests run inside the sandboxed app, which may not accept connections. Tests that wait for a `finish` started in a task poll `EkkoStream.isClosing` rather than sleeping, because Swift Testing runs the main-actor tests interleaved. `ContentView`'s STT badge message is a static seam too (`ContentView.sttProblem`), as are its live-stream decisions (`liveStreamKind`, `showsLiveText`, `stopStatus`). `EkkoStream.testConnection` takes an optional socket for the same fake. `TranscriptEditor` is tested in-process too: hosted in an `NSHostingView` inside an unshown window, so the double-click, typing, focus-loss and update paths run without the UI test runner. UI tests use XCTest and drive the real main window through XCUITest; they deliberately never record or call a provider API, because that would need microphone permission and would spend the user's API keys. Keep new UI tests to that rule: never press Test Connection for Ekko's live mode either (it takes one of Ekko's 4 stream slots). (The one test that clicks the Ekko badge only repeats the free `/healthz` GET the app sends at launch; the Deepgram badge is never clicked. Provider and Ekko mode are chosen with launch arguments, `-sttProvider ekko -ekkoMode upload`, which are never written back.) The stock `VoiceScribeUITestsLaunchTests` is flaky on this machine and unrelated to the app.

## Architecture

Single-state + services. No MVVM or coordinator layers. `AppState` is the only shared model, and `ContentView` implements every user action.

### Data flow

```
User taps Record → AudioRecorderService (AVAudioEngine → 16kHz mono 16-bit PCM WAV in temp dir)
    → a LiveTranscriptionStream gets the PCM16 chunks while recording; finish() after Stop:
        EkkoStream (Ekko's /v1/stream, the default) or DeepgramStream
        (either uploads the WAV instead if its stream failed)
      or, with Ekko in upload mode, EkkoService.transcribe() after Stop (multipart POST to /v1/audio/transcriptions)
    → AppState.transcribedText  (+ a new TranscriptionEntry is added to history immediately)
    → AIService.refine() (Claude, OpenAI, xAI, or an OpenAI-compatible endpoint)
    → AppState.refinedText → shown in editor / copied to clipboard  (history entry updated in place)
```

### Key files

- **`App/VoiceScribeApp.swift`** — Entry point. Main window defaults to 440×620 (min 400×520); Settings window is fixed at 520×480. Injects `AppState` as `@EnvironmentObject`.
- **`Models/AppState.swift`** — Single `@MainActor ObservableObject` holding all settings and runtime state. Also defines `AppAppearance`, `STTProvider`, `EkkoMode`, `EkkoLanguage`, `DeepgramLanguageMode`, `AIProvider`, `RefinementMode` (each mode carries its own `systemPrompt`) and the `TranscriptionEntry` history model.
- **`Services/AudioRecorderService.swift`** — `AVAudioEngine` recorder, an `ObservableObject` owned as a `@StateObject` by `ContentView`. Installs an input tap, downsamples with `AVAudioConverter`, writes to a temp WAV on a serial `DispatchQueue`. Publishes `inputDeviceName` from a CoreAudio default-input-device listener. The smoothed RMS level lives in the nested `LevelMeter` observable so per-buffer updates re-render only `AudioLevelBar`, not the whole `ContentView`. The tap hands each buffer to the static `downsample`, which feeds the converter exactly once per buffer, and `rms`. `startRecording(onPCM16Chunk:)` also delivers each buffer as PCM16 (`pcm16Data`) on the main queue for a streaming provider; the WAV is written either way.
- **`Services/DeepgramStream.swift`** — One object per Deepgram recording, owned by `ContentView` as `@State`. Opens `wss://api.deepgram.com/v1/listen` (`Authorization: Token`), buffers chunks until the socket opens, sends `KeepAlive` on open and every 8 s, and accumulates results in `TranscriptAccumulator` (finals appended, interim replaced, no space between CJK characters). `finish(fallbackFile:)` yields one main-queue turn so queued chunks go out, sends `CloseStream`, and resolves on `Metadata`, the socket closing, 1.5 s without a message or a 5 s cap, then promotes the interim. If the stream failed for any reason but a 4xx rejection, it uploads the WAV to the pre-recorded `POST /v1/listen` instead. A 4xx handshake (`dg-error` header holds the reason) calls `onRejected`, which aborts the recording. `testConnection` streams 1 s of silence for Settings.
- **`Services/LiveTranscriptionStream.swift`** — The protocol `ContentView` uses for any streaming provider for one recording (`onUpdate`, `connect`, `send`, `finish(fallbackFile:)`, `cancel`). `DeepgramStream` and `EkkoStream` conform; `ContentView` holds the current one in `liveStream`.
- **`Services/TranscriptAccumulator.swift`** — A live transcript: finals appended, interim replaced, joined with a space except between CJK characters; `interimLength` is the dimmed tail. Shared by both streams.
- **`Services/EkkoStream.swift`** — One object per Ekko live recording. Opens `ws://<host>:<port>/v1/stream?model=stream&client=VoiceScribe`, buffers chunks until the socket opens, then sends the JSON `start` (`sample_rate` 16000, `clean`, `language` unless auto-detect, `keywords` when set) as the first frame, then the audio sliced into frames of at most 100 ms (3,200 bytes; a 4096-frame tap buffer can be up to 256 ms if the input runs at 16 kHz, as on some Bluetooth headsets), and `{"type":"stop"}` after Stop. `EkkoTranscript` maps Ekko's per-sentence `partial` (replaces the sentence) and `final` (commits it) onto `TranscriptAccumulator`, ignoring messages for a sentence that is already final. Streamed text is used only when `stop` is followed by a clean close (1000); any other ending (an error frame such as `busy`, a refused handshake, a drop, an early close, or no close within 5 s of Stop) calls `onInterrupted` while recording (or `onUploadStarted` if it fails after Stop, so the status turns from "Finalizing…" to "Transcribing…" with the overlay) and uploads the WAV through `EkkoService` after Stop (`docs/decisions.md` D-002). The recording is never aborted because of the stream. No KeepAlive: the microphone sends audio continuously. The WebSocket sits behind the small `EkkoSocket` protocol (`URLSessionEkkoSocket` in the app, a fake in the tests). `testConnection` streams 1 s of silence for Settings; Ekko answers a good `start` with no message and a clean close.
- **`Services/KeychainHelper.swift`** — Static Keychain CRUD (Security framework). Saving an empty value deletes the item.
- **`Services/EkkoService.swift`** — Singleton for Ekko. Multipart/form-data POST to `<root>/v1/audio/transcriptions` with `file`, `model=transcribe` (Ekko's stable alias), `response_format=json`, `language` (left out for auto-detect) and one `keywords` field per term; header `X-Client-Name: VoiceScribe`, no auth. Parses `{ "text": ..., "warnings": [...] }` (warnings are logged). Non-2xx answers carry OpenAI's error body (`error.message`); a 429 (busy) or 503 (engine loading) whose `Retry-After` is at most 5 s is retried once, otherwise the error says when to try again. Also the `/healthz` check, Settings' silent-WAV connection test in upload mode, and `EkkoStream`'s fallback. The request pieces are `nonisolated static` seams (`endpointURL`, `multipartBody`, `parseTranscription`, `error`, `retryWait`) for the unit tests.
- **`Services/AIService.swift`** — Singleton. Claude uses the Messages API (`x-api-key`, `anthropic-version: 2023-06-01`, top-level `system`); the static `parseClaudeResponse` takes the first `text` content block and turns `refusal` and `max_tokens` stop reasons into errors; `parseChatCompletionResponse` does the same for a `length` finish reason. OpenAI, xAI and the OpenAI-compatible endpoint share one Chat Completions path (Bearer token, omitted when the compatible endpoint has no key; `temperature: 0.3` except for reasoning models, which reject it). Every request URL comes from the static `endpointURL(base:path:providerName:)`, which joins a base URL that already includes `/v1` (the provider's built-in one, or the user's Base URL for the compatible endpoint; trailing slashes dropped, `http(s)` with a host required) with `messages`, `chat/completions` or `models`. `fetchModels()` filters OpenAI results to `gpt-`/`o1`/`o3`/`o4` prefixes. A missing key (built-in providers only), Base URL or model is reported as a configuration error before any request.
- **`Views/ContentView.swift`** — Main UI: `HSplitView` with the main panel (optional custom-prompt bar, editor, status bar, action bar) and an optional 240pt history sidebar. Owns the record/append/abort/transcribe/refine/copy/clear actions, the editor's edit-mode flag (`isEditingText`, see below) and the `NSEvent` monitors. The `canStartRecording` and `canRefine` predicates gate the buttons and the bare keys alike. The STT badge in the status bar is a plain button: a click re-checks the selected provider (ignored while recording, transcribing or refining).
- **`Views/TranscriptEditor.swift`** — The editor, an `NSViewRepresentable` around a `TranscriptTextView` (`NSTextView` subclass) rather than SwiftUI's `TextEditor`, so the text can be read-only yet still selectable, scrollable and copyable. Plain text only, own `UndoManager` (dropped on programmatic text replacement), 12pt inset and 4pt line spacing. `dimmedSuffixLength` (UTF-16) draws a live interim tail in `secondaryLabelColor`, and text that changes while disabled (recording) scrolls to the end. The subclass reports a double-click while read-only (edit mode begins, caret placed at the click) and loss of first responder (edit mode ends).
- **`Views/SettingsView.swift`** — Three tabs: API Keys, Transcription, AI & General. Caches fetched model lists per provider in `@State`; changing the provider resets `aiModel` to that provider's default. The OpenAI-compatible provider adds an "OpenAI-compatible Endpoint" section to AI & General (Base URL, optional key, free-text model with Load Models as a helper menu); its model is `customAIModel`, not `aiModel`, and its cached model list is dropped when the Base URL changes. The Transcription tab switches on the STT provider: Ekko's host, port, mode (live or upload; live adds the live-transcript and remove-fillers toggles), language and keywords, or Deepgram's language mode, keyterms and live-transcript toggle, each with a Test Connection row (shared helper `connectionTestRow`).

### Concurrency model

- The whole module defaults to `@MainActor` isolation via the build setting. Services are plain classes and are therefore MainActor-isolated; `await URLSession.shared.data(for:)` suspends without blocking the UI.
- Anything that runs off the main actor must be `nonisolated`. `KeychainHelper.save` is, because `AppState` calls it from a debounced `DispatchWorkItem` on a global queue. The audio tap callback hops to `audioFileQueue` for file writes and to `DispatchQueue.main` to update published properties and hand PCM16 chunks to a streaming provider.
- `NSObject` subclasses do not get the default isolation, so `DeepgramStream` and `URLSessionEkkoSocket` are explicitly `@MainActor`; its `URLSession` delivers delegate calls on `OperationQueue.main`, and the `nonisolated` delegate method uses `MainActor.assumeIsolated`.
- `ContentView` keeps its async work in `@State` tasks (`transcriptionTask`, `refinementTask`, `toastTask`). Cancel the previous task before starting a new one, check `Task.isCancelled` after each `await`, and cancel all of them in `onDisappear`. Each task resets its in-flight flag in a `defer`, so cancellation (window closed, Clear pressed) never leaves the UI stuck.

### Persistence

- Settings are `@Published` properties on `AppState` with `didSet` observers that write to `UserDefaults` (not `@AppStorage`). `init()` restores them with `_prop = Published(wrappedValue:)` so `didSet` does not fire. Follow this pattern for any new setting.
- API keys are `@Published` too but persist to Keychain with a 0.5 s debounce. A one-time migration moves keys from UserDefaults to Keychain, guarded by the `keychainMigrationDone` flag. The OpenAI-compatible endpoint's `customAIAPIKey` is one of them and may legitimately stay empty; its `customAIBaseURL` and `customAIModel` are ordinary UserDefaults settings. `deepgramAPIKey` is a Keychain key too; `deepgramLanguageMode`, `deepgramKeyterms` and `deepgramLiveTranscript` are UserDefaults settings, as are Ekko's `ekkoHost`, `ekkoPort`, `ekkoMode` (`stream` or `upload`), `ekkoLanguage`, `ekkoKeywords`, `ekkoLiveTranscript` and `ekkoRemoveFillers`.
- Enum raw values (`"ekko"`, `"claude"`, `"cleanup"`, …) are stable persisted identifiers. `AppState.migrateEnumValues` maps the older display-string values, and the removed STT providers (`local_whisper`, `openai_whisper`, `gpt4o_transcribe`) to `ekko`; if you rename or remove a raw value, add a mapping there. Ekko's settings use new keys; the removed Local Whisper keys (`localWhisperHost`, `localWhisperPort`, `localWhisperPath`, `localWhisperModel`, `sttLanguage`) are left in UserDefaults but never read, so Whisperapy's port, path, model and language cannot reach Ekko. Unit tests share the installed app's UserDefaults: never delete or overwrite a user's setting from a test or a migration without restoring it.
- History is in-memory only (`@Published var history`), capped at 50, newest first, not persisted across launches. `ContentView` tracks the current entry via `currentHistoryEntryID` (set on transcription and when a sidebar entry is loaded) and updates it in place when refinement finishes or an append recording lands. The sidebar is disabled while a result is in flight.

### UI state machine (ContentView)

- The action bar has three phases: initial (Record only), recording (Abort + Stop, editor read-only), and has-content (Clear, Copy, Refine split button, Append, Record).
- **Edit mode**: the editor is read-only until double-clicked. Edit mode (`isEditingText`, shown as an accent border and "Editing · Esc to finish" in the status bar) ends on Escape, on a click outside the editor, and whenever Record, Append, Refine or Clear run (`endEditing()`), so the bare keys work right after. Read-only text can still be selected and copied with ⌘C. Recording keeps the editor read-only and ignores double-clicks.
- **Append mode** keeps `transcribedText` and appends `"\n" + newText`; a normal Record clears it first. **Abort** cancels in-flight tasks and restores `textBeforeRecording`. **Clear** cancels any in-flight transcription or refinement.
- The Refine split button's menu triggers refinement with the chosen mode; the plain button, ⌥E, the `R` key and auto-refine use the mode from Settings (`appState.refinementMode`). Custom mode shows a prompt bar above the editor, and an empty custom prompt falls back to "Clean up this transcription."
- Auto-copy on transcribe is skipped when auto-refine is on, because the refined text is copied instead.
- **Live transcript** (Deepgram with `deepgramLiveTranscript` on, or Ekko in live mode with `ekkoLiveTranscript` on; `showsLiveText`): results fill `transcribedText` while recording (after `textBeforeRecording` in append mode), the interim tail dimmed via `liveDimmedLength`. The final text is built from `textBeforeRecording`, not the live `transcribedText`. While a live transcript finalizes the status says "Finalizing…" and the loading overlay is hidden (`isShowingLiveText`). If Ekko's stream fails mid-recording, `liveStreamInterrupted` stops the live text, the status says the recording will be transcribed after Stop, and Stop shows "Transcribing…" with the overlay while the WAV uploads.

### Event monitors

Bare-key shortcuts (key codes Space=49, A=0, R=15) and Escape (53) are handled by one `NSEvent` local `keyDown` monitor installed in `onAppear` and removed in `onDisappear` and on `willTerminateNotification`. It acts only on the main window (resolved through `WindowAccessor`) and passes the event through when any modifier is held, when the first responder is an *editable* `NSTextView` (the editor in edit mode, or the custom prompt field), or when the action's predicate is false. The read-only editor also becomes first responder on a single click, which is why the check is `isEditable` and not the class. Escape while the editor is in edit mode calls `endEditing()` and is swallowed, except while an input method has marked text (then it cancels the composition). A separate `leftMouseDown` monitor resigns the editor's first-responder status when the click lands outside the text view, which ends edit mode so bare keys work again.

## STT Providers

Two backends via `STTProvider` (the OpenAI Whisper and GPT-4o Transcribe providers were removed on 2026-10-24, and Local Whisper (Whisperapy) was replaced by Ekko on 2026-12-11, see `docs/decisions.md` D-001):
1. **Ekko** (`ekko`) — **default provider**. Ekko is the home lab's speech-to-text service on power-linux-4090 (Qwen3-ASR behind an OpenAI-compatible API; repo `loopdoop/ekko`; usage manual: Operator record `9dl6fh5dzm72` or that repo's `docs/usage.md`). Host and port are settings (defaults `100.91.237.44`, the Tailscale address, and `8100`; at home `192.168.10.7` works too); the paths and the `transcribe` model alias are fixed. `EkkoLanguage`: auto-detect (default; no `language` sent, which Ekko wants for mixed Chinese and English), Chinese (`zh`) or English (`en`). Two modes (`EkkoMode`): **live** (default; `EkkoStream` over `/v1/stream`, text while you talk; Ekko applies the owner's personal vocabulary and, with `clean` on, removes fillers and stutters; a pause of 1.0 s ends a sentence; at most 4 live sessions server-wide) and **upload** (`EkkoService`, one POST after Stop; also live mode's fallback, which does not remove fillers). Keywords (comma- or newline-separated, split by `AppState.termList` like Deepgram's keyterms) are sent with each request or in the `start` message (observed 2026-12-11: the upload honored `VoiceScribe` as a keyword, the stream still wrote "Voice Scribe"). No auth. Ekko keeps neither audio nor text. Do not use `correct=true` (Ekko's LLM correction): AI Hub would store the text, and the app has its own refinement. Never `PUT /v1/vocabulary`: that is the owner's personal vocabulary, shared by every caller.
2. **Deepgram Nova-3** (`deepgram`) — streams while recording (`ContentView` creates a `DeepgramStream` when it is selected). `DeepgramLanguageMode`: mixed Chinese + English (default, `language=multi&language_hint=zh&language_hint=en`; Nova-3 multi covers Mandarin since 2026-10-23), English (`en`) or Chinese (`zh`). Always `smart_format=true`; the stream adds `encoding=linear16&sample_rate=16000&channels=1&interim_results=true&endpointing=300`. Keyterms (comma- or newline-separated, 500 tokens total) are repeated `keyterm` items, with `+` encoded as `%2B`. The STT badge turns red when its key is missing.

At launch, when Ekko is selected, `ContentView` GETs `http://<host>:<port>/healthz` (5s timeout; 503 while the engine loads). A failure sets `AppState.ekkoHealthError`, which turns the STT badge red with the error as its tooltip. Settings' **Test Connection** (1 s of silence: streamed over `/v1/stream` in live mode, where Ekko answers with no message and a clean close, or uploaded in upload mode, where it answers with empty text) sets or clears the same error, and editing any Ekko setting clears it. The launch check and the badge never open a stream (there are only 4 slots). **Clicking the STT badge** re-checks the selected provider (`runConnectionCheck`): the same `/healthz` GET for Ekko, or `DeepgramStream.testConnection` for Deepgram, which sets or clears `AppState.deepgramConnectionError`, as Deepgram's Test Connection does; editing the Deepgram key, language or keyterms clears it. Deepgram is never checked automatically, because each check streams 1s of audio and uses a little quota. A missing Deepgram key outranks a failed check on the badge. The status text reports the outcome ("… connected ✓" / "… check failed").

## AI Providers

Four backends via `AIProvider`. `AIProvider.baseURL` includes the `/v1` prefix; `AppState.currentAIBaseURL` and `currentAIModel` resolve the base URL and model for whichever provider is selected.
1. **Claude** — Anthropic Messages API, default model `claude-sonnet-4-20250514`
2. **OpenAI** — Chat Completions API, default model `gpt-4o`
3. **xAI (Grok)** — OpenAI-compatible Chat Completions at `api.x.ai`, default model `grok-3-mini`
4. **OpenAI-compatible** (`openai_compatible`) — any Chat Completions server (an AI hub, vLLM, llama.cpp, Ollama, LiteLLM). Base URL (`customAIBaseURL`, must include the version prefix, e.g. `http://192.168.10.7:8080/v1`), optional key (`customAIAPIKey`) and free-text model (`customAIModel`) are settings; there is no default model. `requiresAPIKey` is false only for this provider.

`RefinementMode` has nine modes. `.translate` is bidirectional EN ↔ Simplified Chinese (it detects the input language), not English-only as the README implies.

## Keyboard Shortcuts

| Shortcut | Action |
|----------|--------|
| Double-click editor | Enter edit mode (the editor is read-only otherwise) |
| Esc | Leave edit mode |
| Space | Start / Stop recording (bare key, when not in edit mode) |
| A | Append recording / Stop (bare key, when not in edit mode and content exists) |
| R | Refine transcription (bare key, when not in edit mode) |
| ⌥R | Start / Stop recording |
| ⌥A | Toggle append recording |
| ⌥E | Refine transcription |
| ⌥C | Copy current text |
| ⌘⌫ | Clear editor |

## Conventions

- **No Codable for API responses** — `EkkoService` and `AIService` parse JSON manually via `JSONSerialization`. Keep this consistent unless refactoring.
- **Singletons for services** — `EkkoService.shared` and `AIService.shared`. `AudioRecorderService` is a `@StateObject` in `ContentView`. The exceptions are the streams, `DeepgramStream` and `EkkoStream`: one instance per recording (its state belongs to that recording), held in `ContentView`'s `liveStream` `@State`.
- **Errors** are nested `LocalizedError` enums per service (`EkkoError`, `AIError`, `RecorderError`, `DeepgramError`; `EkkoStreamError` is top-level); `ContentView` surfaces `localizedDescription` in an alert.
- **Logging** — `print()` with prefixes: `[STT]`, `[Ekko]` (the live stream), `[Deepgram]`, `[AIService]`, `[Recorder]`, `[Keychain]`, `[History]`, `[Migration]`.
- **Entitlements**: App Sandbox, Audio Input, Outgoing Network (client), User-selected file read-write. `Info.plist` carries `NSMicrophoneUsageDescription`.

## What it exposes and how it ships

- Exposes nothing to other repos: it is a desktop app. It calls Ekko (`loopdoop/ekko`, `X-Client-Name: VoiceScribe`), Deepgram, and the AI providers.
- Not deployed: built and run locally from Xcode. There is no CI.

## Docs

- `docs/decisions.md` — numbered decisions (`D-001`, …) with date and reason.
- `docs/ekko-provider-plan.md` — the plan and Ekko protocol facts for replacing Local Whisper with Ekko (upload, then live streaming; both implemented).
- `docs/deepgram-provider-plan.md` — the Deepgram streaming provider's plan and API facts (implemented 2026-10-24).
- `docs/claude-voice-dictation-deepgram-guide.md` — the source guide the Deepgram plan was built from.

Update this file and `docs/` in the same commit or PR as the code they describe.
