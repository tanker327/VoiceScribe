# Plan: Ekko replaces Local Whisper

Status: PR 1 (batch transcription) implemented 2026-12-11; unit and UI tests pass, and `EkkoService` was run against the live server. PR 2 (streaming) not started. Decision: `decisions.md` D-001.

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

## PR 2: streaming (next)

- `EkkoStream`, built like `DeepgramStream`: open the socket while the mic starts, buffer chunks until open, send `start` (`sample_rate`, `language`, `keywords`, `clean`), stream the recorder's PCM16 chunks (about 85–93 ms each), send `stop` after Stop, resolve on close 1000 with a 5 s cap, then promote the last partial.
- Messages map onto `TranscriptAccumulator`: `partial` replaces the interim, `final` is appended (sentences joined into one paragraph). Move the accumulator to its own file.
- Errors: `bad_request` and `model_not_found` abort the recording; anything else (`busy`, a dropped socket, `engine_*`) falls back to uploading the WAV through `EkkoService`. The fallback text has no filler removal.
- Settings: mode (streaming, the default, or batch), live transcript (default on), remove fillers (default on). Test Connection streams 1 s of silence in streaming mode.
