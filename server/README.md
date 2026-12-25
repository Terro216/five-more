# Optional history service

This service stores history and sleep reviews. Native alarms never depend on it.
The mobile app synchronizes while open, retries failures, and pauses requests
during ringing. Synchronization is optional and stays off until account setup.
The browser build is only a UI/challenge preview and does not sign in.

## Identity and privacy

An account uses discoverable passkeys, with user verification required, and a
separate random recovery key. There is no email or password. Recovery rotates
the recovery key and revokes **all sessions and previous passkeys**. Add a new
passkey after recovery. If both passkeys and the recovery key are lost, access
cannot be restored. Session tokens expire after 90 days and can be revoked.
Keys and tokens are not logged. Only token/recovery hashes are stored by the API.
The phone stores its token in Android secure storage or iOS Keychain.

The server **can read statistics, diary entries and audio**. TLS protects transport.
A separate server key encrypts record payloads and audio files at rest.
Account IDs, event timestamps, revision metadata and
public passkey material remain readable in SQLite. Host access together with
the server key gives access to the payloads. No tracking SDK is configured.

Audio is denied by default. Set `FIVE_MORE_AUDIO_ACCOUNT_ID` to the exact account
ID after that account has been created. No client flag, first-registration rule,
or recovery request grants this permission. The permitted account must also
enable the audio switch in the app. The client checks consent, session, alarm
state and the record again after reading each file. With audio sync enabled,
`GET /v1/account?audio=true` returns the approved account's uploaded file IDs.
This lets the phone distinguish a remote recording from an unreadable local
file. A missing recording leaves the previous successful sync time unchanged.
Disabling uploads leaves existing server copies in place. Removing a previously
uploaded voice note queues its server deletion even with the upload switch off.

History sync includes sleep and wake times, their sources, group membership
and ratings. Any account can opt into syncing current and earlier diary notes,
skips, original estimates and clock offsets separately.

Local history remains associated with one account after logout, preventing an
accidental upload into a different account. Local alarms, alarm titles, QR
secrets, ringtone files and device-check answers are not sent to this service.
An expired session leaves the binding in place. After signing out, the owner
can explicitly unlink the archive, for example if another device deleted the
account. The phone retains existing entries locally and excludes them from
future sync. Unlinking does not remove server data. Confirmed account deletion
also detaches the existing local archive.

## Recovery protocol and compatibility

Passkey login and registration remain compatible across the protocol change.
Recovery requires an updated server and app. The former one-step
`POST /v1/auth/recover` returns HTTP 409 without changing any credentials.
A newer client talking to an older server reports the required update and
never falls back to one-step recovery.

1. `POST /v1/auth/recover/prepare` checks the existing key and any account
   binding. It returns an inactive replacement key and session token. The
   server stores their hashes in a five-minute challenge. Existing access
   remains valid if the response is lost or secure storage fails.
2. The phone saves both values together with the verified origin and account
   in secure storage before calling `POST /v1/auth/recover/confirm`. Successful
   confirmation rotates the key and revokes old sessions, passkeys and
   outstanding attempts in a single transaction.
3. If confirmation is interrupted, the same phone can resume from its secure
   record. A repeated confirmation returns the existing active session without
   another rotation. An expired or revoked session stays revoked. The original
   key alone cannot retrieve a replacement. Only the user's explicit
   acknowledgement or confirmed account deletion clears the confirmed key
   from secure storage. Save the replacement before signing out.

The client serializes identity changes, including attempts started from a
reopened settings screen. When secure storage cannot be read, retry loading
the local session before replacing it. The app allows consent withdrawal
during a manual transfer. A failed SQLite withdrawal pauses sync and leaves
a local veto to be applied on the next successful load. This cannot recall
bytes that have already reached the server.

## Configuration

Run `server.app:create_app` as a Uvicorn factory, or build this directory's
Dockerfile. Python dependencies are pinned in `requirements.txt`.

| Variable | Meaning |
| --- | --- |
| `FIVE_MORE_RP_ID` | Permanent public HTTPS hostname used for passkeys, without a path |
| `FIVE_MORE_DATA_DIR` | Persistent private data directory; container default `/data` |
| `FIVE_MORE_DATA_KEY_FILE` | Read-only file containing a Fernet key, outside source and image |
| `FIVE_MORE_ANDROID_CERTIFICATES` | Comma-separated SHA-256 signing certificate fingerprints |
| `FIVE_MORE_APPLE_APP_IDS` | Comma-separated `TeamID.BundleID` identifiers |
| `FIVE_MORE_AUDIO_ACCOUNT_ID` | The one account permitted to sync audio; empty means none |
| `UVICORN_PROXY_HEADERS` | Set to `false` when the edge cannot preserve the original source or the proxy cannot be authenticated |
| `FORWARDED_ALLOW_IPS` | Set explicitly to an empty string in that mode. Otherwise allow only stable, exclusive proxy peers |

### Request limits

The service uses the ASGI client address supplied by Uvicorn. It never parses
client-supplied forwarding headers itself. Verify the entire path before enabling
proxy headers. The trusted peer must overwrite untrusted forwarding headers,
and must actually see the source. Never trust a wildcard, a shared subnet or an
address that another service can inherit. Test again after recreating either
container. Forwarding cannot recover an address lost at an earlier hop.

Each budget has a 60-second window. A rate rejection returns HTTP 429 with
`detail: try_later` and `Retry-After` in whole seconds until reset, rounded up.

| Operation | First limit | Additional limit |
| --- | --- | --- |
| Registration, login, recovery (each separately, including verification) | 30 per source | 120 per operation across sources |
| Other anonymous requests and invalid sessions | 600 per source | 1,200 across sources |
| Authenticated API, including history sync | 600 per session | 1,200 per account |
| Authenticated audio | 60 per session | 120 per account |

Clients behind the same NAT or an address-hiding proxy can share a pre-login
budget. IPv4-mapped IPv6 addresses use their IPv4 address. Native IPv6 addresses
share a /64. Only a verified session supplies a device-level identifier. New
sessions share the account ceiling. Changing the device name, token text or
client headers cannot create a verified identity. Audio access also requires
the existing allowlist and client consent.

Counters live in one worker's memory and reset on restart. Running multiple
workers or replicas requires a shared limiter. No request counter is written
to SQLite. Existing legacy counters remain untouched. GET requests for
`/healthz` and the two association files use no budget and open no database.

Terminate TLS at the deployment's proxy; do not expose port 8080 directly to the
internet. Preserve Authorization headers, set a request body limit of 20 MB and
request timeouts, and disable body/header logging. Serve the two `.well-known`
association files without redirects. Keep SQLite and audio backups separate,
with the encryption key kept independently. Audio archives stay on the same
server; exclude both live audio and its backup objects from offsite jobs.
A deployment is not ready
until an isolated restore has been verified. Site-specific addresses, keys and
recovery instructions must remain outside this public repository.

The image runs as UID 10001. Mount its data directory writable by that UID and
the key read-only. Use a read-only root filesystem, a temporary `/tmp`, dropped
capabilities, `no-new-privileges`, and explicit memory/process limits. Keep one
worker for this SQLite service. There is no production Compose file or automatic
deployment in this repository.

`backup.py` creates consistent SQLite snapshots with a matching encrypted-audio
manifest. It holds a SQLite writer lock while copying the inventory, then
releases live writers before verifying the snapshot and decrypting audio.
It publishes the manifest last and keeps 14 successful snapshots by default. Immutable audio
objects are deduplicated across snapshots. Old objects are removed only after
the last retained reference expires. An incomplete snapshot or overlapping
backup does not prune previous snapshots. The database snapshots contain no audio bytes.
Verification checks SQLite integrity, foreign keys, encrypted record payloads,
and decrypted audio checksums. Restore refuses an existing destination and
requires the separately held server key. The restored database drops all
sessions and pending authentication challenges and receives a fresh
`restoreGeneration`. The accounts, passkeys, recovery hashes, tombstones and
files reflect the snapshot date. Changes made after that date, including
revocations and deletions, require a separate review before reopening access.

On the next sign-in, updated clients compare the marker in `GET /v1/account`
against their saved generation. A change discards stale cursors and caches,
then replays eligible local records under the existing consent settings.
Identical records are acknowledged, missing records can be restored and
different versions are presented for individual review. A restored server
rejects uploads without the matching marker, including from earlier clients.
Only records retained by the snapshot or a participating device can be
recovered. Scheduling, independent key storage and recovery procedures belong
in private deployment configuration.

Build the mobile app with `--dart-define=FIVE_MORE_SYNC_URL=https://<hostname>`.
Android also requires the matching signing certificate in Digital Asset Links.
For iOS, set the Xcode build setting `FIVE_MORE_PASSKEY_DOMAIN` to that hostname
and enable Associated Domains in the signing profile; the source default is
`example.invalid`. Configure the Apple app ID on the server before installation.
Passkeys require Android 9+ or iOS; local alarms still support Android 8+.
Do not distribute a sync-enabled build before both association checks pass.

## Data contract and future analysis

All authenticated queries are scoped to the account in the session. The API
does not accept a client-selected owner. Limits are 20 MB of encrypted metadata
per account, 5 GB of audio for the permitted account and 20 MB per audio file.
Limits return errors without discarding the local copy.

- Each `event` has an immutable native `eventId`, alarm `id`, `occurrenceId`, UTC epoch
  milliseconds `at`, event `type`, `snoozesUsed`, `snoozedMinutes`, optional
  `nextAt`. Preview occurrences are rejected.
- In `sleep`, `occurrenceId` identifies the night, with its member `occurrences`,
  estimated `bedAt`, `wokeAt`, 1–5 sleep/wake ratings and provenance
  (`bedSource`, `wakeSource`). Manual times are not measured sleep. Separate
  nights are explicit. No automatic third-party sharing is enabled.
- Each `journal` record belongs to one occurrence. It holds the optional
  text note, skipped rating, original sleep estimate and recorded clock offsets.
  Devices with diary sync enabled read these records from
  `GET /v1/changes?journal_only=true&cursor=…` using an independent cursor.
  Older clients can still edit ratings without overwriting diary notes.
- Each `note` contains a UUID `.m4a` filename, creation time and duration in seconds. Audio
  bytes live in private encrypted files and are downloaded only on playback.

`POST /v1/sync` accepts at most 100 records with base revisions. Event replays
are idempotent. Owners choose a version for each conflicting entry. The app
checks the displayed local version again before applying the selection.
Deletes are tombstones. `GET /v1/changes?cursor=…` pages committed changes.
The initial `/v1/bootstrap` returns the latest 500 events and all sleep/note
metadata at a consistent cursor. `/v1/history` pages older events by `(at,id)`.
`/v1/summary` aggregates the **entire selected period**, independently of
history page limits. Version 2 returns `summaryVersion: 2`, the raw archive
row count (`eventCount`), the first linked alarm event (`firstEvent`), the
number of occurrences with no ending in the period (`unfinished`) and the
number of unmatched event rows (`unlinked`). Periods include their start and
exclude their end. Older events may establish the initial ring or a previous
snooze counter, even several days earlier. They do not increase period totals.
Snoozes use the date of the action. Outcomes and elapsed time use the end
date. A recorded dismissal does not establish when someone woke up.
Clients use local calculations if an older server lacks this version.
`sleepDays` includes one point per episode in wake-time order,
with `samples=1` even on dates containing multiple episodes. `wakeDays` gives
daily means for valid ordinary dismissal samples. `medianWakeMinutes` uses all
valid pairs in the period. `snoozedMinutes` uses differences between cumulative
values per occurrence, including the previous value at a period boundary. It
can be null for partial or older history. `snoozeDays` counts snoozes. The
specific exit method stays on the phone. The client can cache these aggregates
for offline viewing. The server may reuse up to 16 encrypted summaries in memory
for five minutes, each at most 512,000 bytes. Each request checks the session
and the account's latest revision in the same read snapshot as the data.
Any new record, edit or deletion changes the revision. The period, timezone
and offset are also part of the cache key.
`DELETE /v1/account` requires a sign-in within the last five minutes and deletes
the account's live records/audio. Backup retention is deployment policy.

## Verification

```sh
python -m pip install -r server/requirements.txt
python -m unittest discover -s server/tests -v
```

Tests use temporary databases and real synthetic WebAuthn signatures: replay,
origin, user-verification, recovery, cross-account access, encryption, audio
permissions, quotas, atomic batches, revision conflicts and pagination.
These tests do not prove passkey enrollment on a physical phone or TLS/backup
configuration in a live deployment. `/healthz` is a liveness check only.
