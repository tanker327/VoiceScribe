# Plan: Ekko replaces Local Whisper

Status: both parts implemented 2026-12-11: PR 1 (upload, #3) and PR 2 (live streaming). Unit and UI tests pass, and `EkkoService` and `EkkoStream` were run against the live server. Decisions: `decisions.md` D-001 (Ekko replaces Local Whisper) and D-002 (every stream failure uploads instead).

Source: the Ekko usage manual, Operator record `9dl6fh5dzm72`, the same as `docs/usage.md` in `loopdoop/ekko` (Ekko 1.0.0, 2026-12-11).

## Ekko facts that shape the client

| Item | Ekko 1.0.0 | In VoiceScribe |
|---|---|---|
| Addresses | `100.91.237.44:8100` (Tailscale), `192.168.10.7:8100` (LAN); no auth | Host and port settings, Tailscale by default |
| Batch | `POST /v1/audio/transcriptions`, multipart `file`, `model=transcribe` | `EkkoService.transcribe` |
| Language | Optional; leave it out for mixed Chinese and English | `EkkoLanguage.auto` sends none |
| Names | `prompt`, `keywords` (repeat the field or comma-separate); personal vocabulary on the server | Keywords setting, one `keywords` field per term; vocabulary never written |
| Client header | `X-Client-Name` requested on every call | `X-Client-Name: VoiceScribe`; `client=VoiceScribe` on the socket |
| Errors | OpenAI body `{"error":{"message",…}}`; 429 busy and 503 loading with `Retry-After`; no queue | Message shown; one retry when `Retry-After` <= 5 s |
| Health | `GET /healthz`, 200 ready, 503 loading | Launch check, badge click |
| Streaming | `ws://…/v1/stream?model=stream&client=…`; `start` JSON, 16 kHz PCM16 frames of 20–100 ms, `stop`; `partial`/`final` per `utt`; close 1000 | PR 2 |
| Streaming extras | Personal vocabulary applied, fillers and repeats removed (`clean`, default on), 1.0 s pause ends a sentence, 4 sessions at most (`busy`) | PR 2 |
| Privacy | Audio and text not kept; `correct=true` sends text to AI Hub, which stores it | `correct` not offered |

Measured from the Mac on 2026-12-11: `/healthz` 200 on both addresses; 1 s of silence returns 200 with empty text; a 5 s English clip streamed over the socket gave a `partial` about every 0.3 s and the `final` 0.17 s after `stop`, then close 1000. With keywords `VoiceScribe` the batch text spells it as one word instead of "Voice Scribe".

## PR 1: batch transcription (done)

- `STTProvider.ekko` (`"ekko"`) replaces `.localWhisper`; `migrateEnumValues` maps `local_whisper` and the older removed providers to it. Ekko's settings use new keys; the Local Whisper keys are no longer read (not deleted).
- `AppState`: `ekkoHost`, `ekkoPort`, `ekkoLanguage`, `ekkoKeywords`, `ekkoBaseURL`, `ekkoKeywordList`, `ekkoHealthError`. `termList` is shared with Deepgram's keyterms.
- `EkkoService` (was `LocalWhisperService`): request, health check, Settings' silent test, and the static seams the unit tests use.
- Settings: "Ekko Server" (host, port, Test Connection) and "Recognition" (language, keywords).
- Tests: Ekko request body, URL joining, response and error parsing, retry rule, settings persistence, migration; the UI test clicks the Ekko badge (a free `/healthz` GET).

Probed on 2026-12-11 for PR 2 (one session at a time, from the Mac):

| Sent | Ekko 1.0.0 answered |
|---|---|
| `start`, 1 s of silence in 100 ms frames, `stop` | no message; close 1000 about 10 ms after `stop` |
| `start`, `stop` with no audio | no message; close 1000 |
| audio before `start` | `{"type":"error","code":"bad_request",…}`, then close 1008 |
| `start` with `sample_rate` 44100 | `bad_request` ("sample_rate 只支持 16000"), then close 1008 |
| one 250 ms frame; ten 100 ms frames at once | accepted |
| a 5 s clip sent as one burst, then `stop` | one `final` 0.25 s after `stop`, then close 1000 |

`EkkoStream` against the server from a test harness (2730-byte chunks in real time, as a 48 kHz tap gives): 17 live updates, the clean close 138 ms after Stop; Test Connection passed; with the socket pointed at a closed port the recording was uploaded and gave the full text. The stream did not honor `VoiceScribe` as a keyword ("Voice Scribe"), while the upload did; that is on Ekko's side.

## PR 2: live streaming (done)

- `EkkoStream` (`Services/EkkoStream.swift`), built like `DeepgramStream` but without its Deepgram habits: the socket opens while the mic starts and chunks wait until it opens; `start` (`sample_rate`, `clean`, `language` unless auto, `keywords` when set) is always the first frame, then the buffered audio, then `stop` if Stop came first. Audio is sliced into frames of at most 100 ms (a 4096-frame tap buffer is 85–93 ms at 44.1–48 kHz, but can be up to 256 ms if the input runs at 16 kHz, as on some Bluetooth headsets; not measured). No KeepAlive. Audio after `stop` is dropped.
- `EkkoTranscript` maps `partial`/`final` per `utt` onto `TranscriptAccumulator` (moved to its own file): a partial replaces the sentence, a final commits it, sentences join into one paragraph, messages for a finished sentence are ignored.
- Streamed text counts only after `stop` and a clean close (1000). Anything else (error frame, refused handshake, drop, early close, no close within 5 s) uploads the WAV through `EkkoService`; the close that follows an error frame is ignored, and the finish wait resumes exactly once. The plan said `bad_request` and `model_not_found` would abort the recording; they upload too (D-002), because the upload needs neither the `start` message nor the `stream` alias. Deepgram's "1.5 s idle, promote the interim" rule was not copied: a half-recognized partial is worse than the upload.
- `LiveTranscriptionStream` protocol: `ContentView` holds Deepgram's or Ekko's stream in one `liveStream`; `liveStreamInterrupted` stops the live text when Ekko's stream fails mid-recording, and Stop then shows "Transcribing…" while the WAV uploads; a failure after Stop does the same through `onUploadStarted`.
- Settings: transcription mode (live, the default, or upload after Stop); in live mode, live transcript (default on) and remove filler words and stutters (Ekko's `clean`, default on). Test Connection streams 1 s of silence in live mode. The launch check and the badge stay on `/healthz`: a stream is never opened automatically (Ekko has 4 live slots).
- Tests: `VoiceScribeTests/EkkoStreamTests.swift` drives `EkkoStream` through a fake socket and an upload spy (the tests run in the sandboxed app, which cannot listen for connections): frame order, framing, joining, every failure path uploading once, timeouts, cancel; plus the URL, `start` JSON, message parsing, `EkkoTranscript` and error texts. `testConnection` (clean close passes; an error frame, a refused handshake or no answer throws) and the upload signal after Stop; `ContentView`'s `liveStreamKind`, `showsLiveText` and `stopStatus` seams. Settings persistence in `EkkoSettingsTests`; a UI test checks the live-mode toggles appear only in live mode. Unit target: 125 distinct tests (162 results with parameterized cases), 0 failures in 3 consecutive runs; UI target 12/12.
