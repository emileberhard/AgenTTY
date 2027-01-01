# Backend

`services/backend/` is the Rust relay backend for AgenTTY notifications, automatic host pairing, relay-backed SSH fallback, main-flavor dictation proxying, analytics, and trusted companion-client APNs brokering.

## Local Development

```bash
just run-backend
just test-backend
just build-backend
```

`services/backend/scripts/run-backend` runs the backend with `cargo run` and the
environment its caller provides.

## Deployment Contract

`services/backend/src/config.rs` reads every setting at startup and stops with
the setting's name when one is missing or invalid. The deployment's offline
candidate start therefore rejects a bad value before production changes.

| Setting | Value |
| --- | --- |
| `AGENTTY_BACKEND_APNS_KEY_PATH`, `_APNS_KEY_ID`, `_APNS_TEAM_ID` | Required APNs signing credentials |
| `AGENTTY_BACKEND_LLM_ROUTER_URL`, `_LLM_ROUTER_KEY` | Required llm-router origin and inference key; the router owns the Azure credential and routing |
| `AGENTTY_BACKEND_PUBLIC_BASE_URL` | The address handed to apps and host connectors. Defaults to the official service, so a self-hosted backend must set it |
| `AGENTTY_BACKEND_BIND_ADDRESS` | Default `127.0.0.1:5012` |
| `AGENTTY_BACKEND_DATABASE_PATH` | Default `~/.agentty/backend.sqlite3` |
| `AGENTTY_BACKEND_CONTROL_SOCKET_PATH` | Default `~/.agentty/backend-control/socket` |
| `AGENTTY_BACKEND_REMOTECODER_TOKEN`, `_PINGBOOKS_TOKEN` | Optional companion-client bearer tokens |
| `AGENTTY_BACKEND_APP_APPLE_ID`, `_LIFETIME_PRODUCT_ID` | App Store ID for signed admission and the lifetime product; unset admits nobody |
| `AGENTTY_BACKEND_ANALYTICS_ALERT_DEVICE_ID`, `_ANALYTICS_ALERT_COOLDOWN_SECONDS` | Device that receives analytics alerts, and the pause between repeats (default six hours) |
| `AGENTTY_BACKEND_INTERNAL_ANALYTICS_DEVICE_IDS`, `_INTERNAL_ANALYTICS_USER_KEY_HASHES` | Comma-separated devices and users left out of alerts |

The older `AGENTTY_NOTIFY_RELAY_*` names and `~/.agentty/notify-relay.sqlite3`
still work. [Public relay admission](#public-relay-admission-and-resource-ownership)
covers the limits. The latest host-runtime channel also needs a static artifact
host.

The tag release's `backend` job deploys the tagged version to the Linux host
before any client ships; `services/backend/deploy` holds the image, the forced
SSH gateway, the deploy script, backups and systemd units, and
[AGENTS.md](../AGENTS.md#backend-deployment-and-host-moves) records how to move
hosts.

## Host Runtime

The app fetches a manifest and platform-specific payload from the configured artifact host, verifies SHA-256, caches the bytes locally, and uploads them to the SSH host under `~/.agentty/`.

Release runtimes are built by the tag workflow and attached to its GitHub
release. The Dev/Exp latest channel is published from a Mac:

```bash
just build-notify-helper
just build-host-connector
just build-tmux-runtime
just publish-host-runtime
```

`.local/host-runtime/**` is generated and ignored. Before publishing, `scripts/publish-host-runtime-artifacts` checks that notifier and host-connector artifacts match their source stamps and that tmux/terminfo payloads exist for every supported target. Published manifests also record notifier/connector source fingerprints. The [CI guide](agent-guides/ci-pipeline.md#host-runtime) covers publication and retention.

## Connector Liveness

The backend owns the persistent control-channel liveness contract. It sends a WebSocket Ping every 30 seconds, logs connector registration duration and disconnect reason, and warns when an SSH relay request is rejected as `connector_offline`. The host connector still sends its own 30-second Ping; new builds also reset reconnect backoff to one second after any control connection that remained established for at least 60 seconds. Together these rules prevent a healthy long-lived session from accumulating the 30-second retry cap and keep older deployed connectors alive across proxy idle limits.

## API Surface

`build_router` in `services/backend/src/api.rs` lists every route. Apps, host
helpers and connectors use the public ones; `/healthz` reports the version.

JSON routes reject a request with `{"detail": "...", "code": "..."}`. `detail`
is written for the user; `code` is a stable machine value present only where
clients must tell rejections with one status apart. The app's
`AgenTTYRelayTransport` owns decoding: a 4xx shows its detail without control
characters and capped at 300 characters, and a 5xx or unreadable body shows
one shared "temporarily unavailable" message.
`POST /v1/ssh-relay-sessions` answers 403 with `relay_connector_offline`
(transient), `relay_not_allowed` or `verification_required` (permanent).
The app asks the user to pair the host again after `relay_not_allowed` and to
install the App Store version after `verification_required`.
Apps before these codes treat every relay 403 as an offline connector, so a
403 without a code keeps that meaning. Status codes never change for an
existing rejection, because installed apps map them.

Internal companion-client endpoints accept only RemoteCoder and PingBooks, using env-configured bearer tokens.
`/v1/internal/alert`, `live-activity`, `location` and `voip` each send one push
type to the topics that caller may use. RemoteCoder can also send plain alerts
to `io.github.emileberhard.remotecoder-gpui.ios` and
`io.github.emileberhard.remotecoder-gpui`. Neither topic permits the other
push types.

The live activity endpoint accepts an optional numeric `priority` (5 or 10,
default 10) for the APNs header and an optional `relevance_score` (0–255)
for `aps.relevance-score`. Check `capabilities.live_activity_priority` and
`capabilities.live_activity_relevance_score` on `/healthz` before sending
the corresponding fields to older deployments.

The location endpoint derives the APNs topic as `<bundle-id>.location-query`,
sets push type `location`, requires an explicit expiration, and reserves `aps`
for the broker-generated empty dictionary. Callers provide only their typed
location-command fields in `custom_data`.

The VoIP endpoint permits only the RemoteCoder companion caller and its allowed
bundle ID. Its strict request is `{device_token, bundle_id, push_environment,
call_id, host_id, expires_at}`; IDs are UUIDs and expiry is Unix seconds.
It derives `<bundle-id>.voip`, uses APNs push type `voip`, priority `10` and
expiration `0` (never store a missed ring), and sends only an empty `aps` plus
`agentCall: {callId, hostId, expiresAt}`. Call briefs, thread content, and caller
names never enter this push payload. APNs acceptance is delivery acceptance,
not evidence of a ring, answer, or connected audio.

## Storage

SQLite stores devices, relay sessions, relay hosts, connector credentials, SSH relay sessions, analytics users/events, and validation-failure diagnostics. Analytics validation diagnostics intentionally avoid raw hostnames, usernames, candidate addresses, and raw error text.

Device IDs are lowercase at the relay boundary and in storage. `Database::open`
turns on foreign keys, lowercases older rows and refuses to start if two rows
would become the same device or an orphaned device reference remains.

### Startup retention

Pairing cleanup deletes expired connector bootstrap tokens before deleting
pairing sessions older than the 24-hour retention window. Bootstrap token
expiry is bounded by its pairing session expiry; live tokens are preserved.
Foreign-key enforcement stays enabled, so an unexpected dependent row fails
rather than silently orphaning data. Startup errors identify each retention
operation separately.

Startup retention remains required: an integrity failure or inability to
redact sensitive analytics context must be fixed before serving traffic.
Ignoring these errors would hide broken storage guarantees and allow sensitive
context to outlive its retention policy. The October 2026 outage was an ordering
bug on valid rows, repaired without weakening this contract or migrating the
schema. Reusing the existing expired-token cleanup also covers pairing API
calls that perform retention while the service is running.

## Public Relay Admission and Resource Ownership

The relay owns admission, quotas, durable state and hosted bandwidth. SSH authentication and host-key verification remain end to end between the app and sshd. A relay grant never replaces an SSH key.

New apps send StoreKit's signed `AppTransaction` with device registration and use `POST /v1/dictation/sessions` with `{device_id, device_secret, signed_app_transaction}`. Verification requires ES256, a strict X.509 chain anchored only to Apple's bundled Root CA G3, Apple's leaf/intermediate signing extensions, the main bundle ID, and a matching App Store numeric ID. Production receipts require that ID; Sandbox receipts may omit it. Only Production and Sandbox are admitted. Certificate validity is evaluated at the signed receipt creation time, following Apple's offline-verification design; there is no online OCSP check. The relay stores an environment-fenced hash of the verified `appTransactionId`, never the JWS. This proves an App Store installation, not purchase of the lifetime unlock.

The session request may also carry `signed_lifetime_transaction`, the JWS of StoreKit's verified current entitlement for the lifetime product. The relay verifies it with the same chain and requires the main bundle ID, `AGENTTY_BACKEND_LIFETIME_PRODUCT_ID`, a Non-Consumable type, the Production environment for both the purchase and the AppTransaction (Sandbox and TestFlight purchases are free), no `revocationDate` and, when present, the same `appTransactionId`. A missing, invalid or revoked proof yields the free tier, never a failed session; the response's `dictation_tier` is `free` or `lifetime`. Lifetime usage is keyed by an environment-fenced hash of `originalTransactionId`, so one purchase shared across Apple Accounts never multiplies the allowance. Free usage is keyed by the AppTransaction identity. Operator-trusted devices use their own `trusted:<device_id>` ledger at the lifetime allowance.

`AGENTTY_BACKEND_APP_APPLE_ID` configures the numeric App Store ID. `AGENTTY_BACKEND_TRUSTED_DEVICE_CREDENTIALS` is an ignored operator setting containing comma-separated `device_id:sha256(device_secret)` entries. Matching uses the registered credential hash and constant-time comparison. This supports the operator's Dev/Exp and locally installed main builds without trusting a client-claimed build flavor. Never publish these entries or print them in diagnostics.

Compatibility remains enabled by default: current App Store/TestFlight clients cannot send a JWS, so new registrations, pairing, notifications, dictation and relay access still work within shared legacy limits. `AGENTTY_BACKEND_REQUIRE_VERIFIED_DEVICES=true` closes this lane for registrations and hosted operations, while verified and explicitly trusted devices remain admitted. There is no calendar sunset. Enable enforcement only after a JWS-sending App Store release has been live long enough for existing users and new installations to upgrade; App Store submission remains an operator decision.

App builds through 2.13.8 also send `scope` to `/v1/pairing-sessions/{id}/status`; the backend ignores it there. Remove that field once those builds are no longer supported.

New notification requests use `scope: "notify"` at `/v1/relay-sessions`. These tokens cannot transcribe. Dictation tokens cannot notify and expire after one hour. Missing scope and existing tokens are explicitly legacy credentials, subject to the shared compatibility budget. A host may still hold a legacy token until a new app refreshes `notify.json`; the bounded legacy pool covers that rollout.

`POST /v1/dictation/azure-speech/speechtotext/transcriptions:transcribe` is SpeechKit's relay contract for MAI-Transcribe-2 progressive upload and its batch fallback. It accepts a dictation-scope token, or a legacy token only from an operator-trusted device, and `multipart/form-data` with exactly a `definition` part followed by an `audio` part. The definition is strict JSON of at most 8 KiB: MAI-Transcribe-2 enhanced mode, an optional clean or verbatim style, at most 50 phrase-list terms and one locale, and no prompt. Audio is a canonical 44-byte 16 kHz mono PCM16 WAV header whose sizes are either `0xFFFFFFFF` (streaming) or exact (batch), followed by PCM. The relay rebuilds the multipart body from the parsed definition and an open-length header and streams it to llm-router's `/vendors/azure-speech` passthrough with its own key; the app never holds a provider or router key. It reserves allowance in 30-second increments before forwarding the audio that needs it, settles to the actual seconds rounded up and returns the unused reservation. Upstream statuses pass through, with non-2xx bodies reduced to `{}`. Relay refusals carry `X-Speech-Relay-Rejection`: `unauthorized` 401, `verification_required` 403, `quota_exhausted` 429, `busy` 429 (another active stream on the same allowance, no capacity, or the public request rate limit), `service_limit` 503 (operator ceiling), `invalid_request` 400, `audio_too_long` 413 and `upstream_unavailable` 502. Each allowance has one active stream. At most 32 streams run outside the general request pool and its timeout, each limited to 15 minutes of audio and wall-clock time, 30 idle seconds in either direction, 45 seconds for the upstream response and a 1 MiB response body. The response limit stays below SpeechKit's 60-second finalization wait, so clients receive the relay's verdict instead of timing out on an already charged request.

`POST /v1/dictation/transcriptions` remains only for 1.0.14 and 2.12.0 clients and now transcribes through the same router path in one batch, ignoring their instructions and language hints. Tokens with a dictation identity charge the monthly ledger at their tier; identity-less legacy tokens keep a 1,800-second weekly device allowance inside the shared legacy pool. Remove this lane once verified-device enforcement is on and the last 2.12.0 TestFlight build has expired (2027-01-19). It accepts complete PCM WAV files, with one format chunk followed by one data chunk. Encoding, sample rate, channel count, sample width, byte rate, frame alignment, RIFF size and chunk boundaries must agree. Unknown, duplicate and truncated chunks are rejected. Charging rounds validated sample-frame duration up to seconds. Audio is limited to 25,000,000 bytes; JSON transport adds base64 overhead without accepting an arbitrary 40 MiB body. Metadata and provider responses are bounded, and upstream requests have a 120-second timeout.

| Operator setting | Default |
| --- | --- |
| `AGENTTY_BACKEND_DICTATION_FREE_MONTHLY_SECONDS` | 600 seconds per free allowance |
| `AGENTTY_BACKEND_DICTATION_LIFETIME_MONTHLY_SECONDS` | 7,200 seconds per lifetime purchase |
| `AGENTTY_BACKEND_DICTATION_DAILY_SECONDS` | 21,600 seconds across all requests |
| `AGENTTY_BACKEND_DICTATION_WEEKLY_SECONDS` | 86,400 seconds across all requests |
| `AGENTTY_BACKEND_DICTATION_LEGACY_WEEKLY_SECONDS` | 3,600 seconds shared by all legacy clients |
| `AGENTTY_BACKEND_DICTATION_CONCURRENCY` | 2 compatibility-lane requests, including upload parsing |
| `AGENTTY_BACKEND_RELAY_DAILY_BYTES` | 1 GiB across both traffic directions |
| `AGENTTY_BACKEND_RELAY_DEVICE_DAILY_BYTES` | 128 MiB per verified identity or unverified device |
| `AGENTTY_BACKEND_RELAY_LEGACY_DAILY_BYTES` | 128 MiB shared by unverified, untrusted devices |

Allowances reset on the 1st of each UTC calendar month. SQLite immediate transactions reserve the personal and operator allowances together. Operator reservations remain charged on provider failure, cancellation and ambiguous outcomes, so retries and restarts cannot reset spending ceilings. The personal allowance is refunded only after an upstream transport failure, timeout or 5xx; quota exhaustion, invalid audio found after forwarding, client disconnects and upstream 4xx keep the forwarded seconds charged, so failing requests cannot drain the shared ceilings for free. Existing weekly usage seeds the operator ledger during migration. Weeks reset Monday at 00:00 UTC; daily spend and bandwidth reset at 00:00 UTC. The ledgers persist across process restarts.

Accepted residual risks: custom tooling can replay a refunded purchase's older lifetime JWS, limited to that purchase's one allowance until App Store Server Notifications handle refunds; each new Apple Account receives a free allowance, bounded by the operator ceilings; the identity-less legacy lane remains until enforcement.

The HTTP owner caps public traffic at 600 requests/minute and provisioning at 60/minute, with 32 requests in flight and 120 authenticated requests/minute per device. Only requests bearing a valid companion credential bypass the public request pool. Most JSON bodies are limited to 256 KiB. WebSockets are capped at 128, with 64 KiB SSH messages/frames; control sockets accept only heartbeat/close messages and cap frames at 125 bytes. Heartbeats are limited to 64 per socket per minute, probes to 15 seconds, and empty/unsupported data messages close the socket. Relay sessions are capped at 32 total and four per host, and each queued direction remains limited to 256 KiB. Bandwidth is reserved before forwarding each binary message, with a 256-byte minimum charge per message to bound tiny-frame processing as well as bulk transfer. A ceiling closes the affected tunnel with `relay_bandwidth_limit` and prevents new issuance until reset. New apps advertise `x-agentty-resource-errors: 1`, receive typed `429` errors and stop automatic reconnect on resource-limit failures. Older clients receive an authentication rejection for an exhausted relay pool; their existing single identity-repair attempt then stops reconnect, instead of polling a permanent limit every eight seconds. Direct SSH remains available.

Anonymous QR creation is necessary before an app claims the code. It cannot authorize hosted traffic by itself. Pairing rows expire after ten minutes, remain inspectable for 24 hours and are capped at 4,096. Hosts are capped at 4,096 and grants at 32 per device. Devices are capped at 10,000 and relay credentials at 512 per device. With `AGENTTY_BACKEND_REQUIRE_HOST_ADOPTION_PROOF=true`, existing-host adoption requires either the device's existing grant or proof of the connector ID and secret already installed on that host; guessing `machine_id` and username cannot replace credentials. This switch defaults off during the backend-first cutover because installed pairing helpers cannot send proof. Turn it on immediately after the 2.12.0 tag has published the matching helper. The interim compatibility policy still relies on the random, private machine ID. The pairing helper reads proof only from its local connector config and sends it only to that config's relay origin.

Analytics authenticates before validating or writing durable diagnostics. Failure records retain at most 10,000 rows for 14 days, with bounded diagnostic fields. Normal analytics and existing device/grant data are preserved. The SQLite owner enforces a 512 MiB file cap and reports capacity failures for operator action; a database already exceeding that cap fails startup rather than silently growing. There were no historical traffic-byte counters to size bandwidth from. The initial dictation ceilings were checked against production aggregate weekly usage; no credentials or audio were exported.

The internal RemoteCoder and PingBooks APNs contracts, topics and payloads remain caller-scoped. Their configured tokens must have at least 32 characters and 8 different ones, are compared in constant time, and remain in the operator credential store. Public requests cannot select provider upstream URLs. Internal failures return generic errors without stack traces or credentials.

### Deployment

Hydrate the App Store ID and trusted-device hashes in the operator's ignored
configuration. The backend exposes `GET /status`, `POST /fence` and
`POST /resume` only on a mode-0600 Unix socket under a mode-0700 directory
(`AGENTTY_BACKEND_CONTROL_SOCKET_PATH`). Status includes the owning PID and live
SSH-session count. Fencing and relay attachment share the broker lock, so
pending connections cannot turn an idle fenced broker active. Existing sessions
continue forwarding and pair creation/claims pause.

`services/backend/deploy/deploy` builds the tagged image and starts it offline
on a snapshot of the current state. It rejects a candidate that changes the
SQLite schema, which needs a separate migration, and checks that the previous
image still starts on that state. It then waits up to 120 seconds for ten idle seconds before it fences admission, and
reopens it on an abort. It recreates the container, waits for `/healthz` to
report the version and otherwise restores the previous image; accepted database
writes are never rolled back. SIGTERM has a separate ten-second SSH grace
followed by at most forty seconds of HTTP drain, within the container's
sixty-second stop grace period.

`AGENTTY_BACKEND_REQUIRE_HOST_ADOPTION_PROOF=true` turns on host-adoption proof
once every supported pairing helper sends it; enable it through the operator
configuration and verify health and rejected forged requests read-only.
Acceptance follow-up: [#453](https://github.com/emileberhard/tracker/issues/453).

Verification references: [Apple's signed-data verifier](https://github.com/apple/app-store-server-library-python/blob/main/appstoreserverlibrary/signed_data_verifier.py), [AppTransaction](https://developer.apple.com/documentation/storekit/apptransaction), [Apple Root CA G3](https://www.apple.com/certificateauthority/AppleRootCA-G3.cer).

## Shared contract fixtures

`contract-fixtures/` pins the JSON each side sends, grouped as
`<route>/request` and `<route>/response`, with fake identifiers only. The backend
drives requests through the real router in `services/backend/tests/contracts.rs`
and checks that its responses and error bodies match; the app's
`ContractFixtureTests` compare the real encoders' output and decode responses
with the real decoders; the pairing CLI's `pairing-api.test.ts` does both for
its routes. Strict enums are listed in `pairing-status/response/enum-values.json`.

Change a fixture only together with both sides of the contract. Keep legacy
variants, such as `pairing-status/request/status-before-2.13.9.json` and
`relay-sessions/request/unsigned-dictation.json`, until their compatibility lane
is retired. CI has no path filters, so a fixture-only change runs every job.
