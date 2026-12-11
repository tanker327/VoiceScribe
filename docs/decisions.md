# Decisions

Numbered, newest last. A deviation from the design is recorded here before it is made.

## D-001 — Ekko replaces Local Whisper (2026-12-11)

**Decision.** The Local Whisper provider, which only spoke Whisperapy's non-standard API (file field `video`, language in the query string, port 8000), is removed. Ekko, the home lab's speech-to-text service on power-linux-4090 (OpenAI-compatible `POST /v1/audio/transcriptions`, 1.0.0), takes its place as the default provider. Deepgram stays.

**Why.** Ekko is the lab's dedicated STT service and will replace Whisperapy (Ekko's phase four). It is more accurate on names (keywords now; the owner's personal vocabulary once streaming lands, since Ekko applies it only to the stream), handles mixed Chinese and English without a language setting, and offers a streaming dictation socket that fits this app. Keeping both providers would mean maintaining a client for a server that is being retired.

**Details decided with the owner.**
- Persisted `local_whisper` (and the older removed providers) migrate to `ekko`. Ekko has new UserDefaults keys and the old Local Whisper keys are no longer read, so Whisperapy's port, path, model or `en` language cannot leak into Ekko requests. The old keys are not deleted: deleting cannot be undone, and not reading them is enough.
- Default address is the Tailscale IP `100.91.237.44:8100`, which works at home and away; the LAN address `192.168.10.7:8100` works at home. Both were checked from the Mac on 2026-12-11.
- Language defaults to auto-detect (no `language` field), as Ekko asks for mixed Chinese and English.
- Ekko's LLM correction (`correct=true`) is not offered: it adds 1–17 s, it would make AI Hub store the text, and the app already has its own refinement.
- The app never changes Ekko's shared personal vocabulary (`PUT /v1/vocabulary`); per-user terms go in the Keywords setting, sent with each request.
- Streaming (`/v1/stream`) becomes the default way to use Ekko in a follow-up PR, with this batch upload as its fallback. See `ekko-provider-plan.md`.
