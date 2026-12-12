# CloudKit synchronization setup

The CloudKit adapter targets the private database in
`iCloud.de.andreas-sk.meh-md`. The notebook uses the isolated version 2 zone
for its catalog and note snapshots; legacy version 1 joining is no longer
active. Records contain immutable full-history Automerge snapshots in `CKAsset`
payloads. Confirmed permanent deletion removes remote note snapshots after the
catalog markers are acknowledged; general history compaction is separate work.
Each version 1 or 2 snapshot asset must be at most 64 MiB. New oversized
local snapshots remain on the device and are rejected before upload staging
or outbox mutation. Previously queued oversized snapshots remain durable but
cannot be uploaded or acknowledged. Sync reports a specific error so the
notebook can be backed up before its history is repaired. Received assets
above the same limit are rejected before they are read into memory or
committed to the inbox.
If one note is too large, smaller notes in the same upload batch and later
batches can still be acknowledged. The oversized note stays pending; sync
reports its name when the local catalog can supply one and its document ID
otherwise. The catalog can still publish after healthy note batches.

The app target includes CloudKit entitlements for macOS and iOS with this
container selected. Xcode automatic provisioning successfully signed the Mac
Debug build for team `9YFM7J3EH3`; its embedded profile authorizes the
container. Debug and Debug-iCloud select Development; Release selects
Production. The shared `meh.md iCloud Dev` scheme enables iCloud with a
separate development identity. The regular `meh.md` scheme enables iCloud for
the production Release identity. See
[development builds](development-builds.md).

An active Apple Developer Program membership and valid signing assets are
required. A signed physical iPhone round trip has also passed. An iPad run
remains open. Unit tests do not create a container or deploy a production
schema.

## Notebook format control

The upgrade safety release adds optional fields to the existing
`AutomergeNotebookSnapshotV2` type. Deploy these fields before releasing it:

| Field | CloudKit type |
| --- | --- |
| `minimumReaderVersion` | Int64 |
| `minimumWriterVersion` | Int64 |
| `catalogFormatVersion` | Int64 |
| `migrationSnapshotID` | String |
| `publicationID` | String |

Only the canonical bootstrap record uses these fields. Its original snapshot
remains intact. Existing records without the fields describe format 1. Every
notebook upload conditionally writes the control record in an atomic batch
with its snapshots, including engine background uploads. See the
[upgrade safety and rollout contract](notebook-upgrade-safety.md) for local
editing while paused, devices running older releases, and live acceptance.

## Change records

[Change records](sync-change-records.md) add one optional field to
`AutomergeNotebookSnapshotV2`. Production rejects a record with a field it
doesn't know, so deploy it before releasing the version that sends them:

| Field | CloudKit type |
| --- | --- |
| `base` | Bytes |

Development creates the field the first time an iCloud Dev build sends a
change record: type into a long note on one device and let it sync twice.
Then deploy the schema and confirm a change record syncs with a
Production TestFlight build.

## Attachments

[Attachments](attachments.md) live in their own private zone,
`meh-md-attachments-v1`, one `NotebookAttachmentV1` record per file. The
record type is already in the Production schema with these fields; a new
field would need deploying from Development before release:

| Field | CloudKit type |
| --- | --- |
| `notebookID` | String |
| `attachmentID` | String |
| `sha256` | String |
| `byteCount` | Int64 |
| `asset` | Asset |

## App scheduling

Both cloud configurations include APNs entitlements and the iOS remote
notification background mode for [automatic sync](notebook-sync-scheduling.md).
The production App ID must have Push Notifications enabled before its
distribution profile is generated. Physical-device delivery still needs
separate verification.

Create a notebook transport with its own Application Support state directory.
The app enables automatic scheduling by default:

```swift
let notebookTransport = try await CloudKitSyncTransport.makeNotebook(
    containerIdentifier: "iCloud.de.andreas-sk.meh-md",
    stateDirectory: notebookSyncStateDirectory,
    automaticallySync: true
)
```

The iCloud Dev scheme needs no launch variables. Fresh and existing notebooks
open before account discovery and remain editable when iCloud is unavailable.
The cloud warning explains that notes stay on the device. Account availability
notifications and foreground activation retry first joining automatically;
an existing cloud notebook retains its notes alongside the local ones. See
[offline-first startup](offline-first-startup.md). The Local scheme uses its
local notebook by default;
its legacy Debug `MEH_SYNC_CLOUDKIT=1` override remains available for targeted
tests. Use the isolated iCloud Dev scheme for manual cross-device testing.
Use a TestFlight build of the regular scheme to verify the Production
environment before App Store submission.

Factory creation binds persisted transport state to the current iCloud user
record ID. Every bootstrap, fetch, and publish checks that binding again. An
account switch pauses sync with `SyncError.scopeChanged`; persisted data is not
erased or uploaded to the new account.

`CKSyncEngine` automatic scheduling complements explicit app exchanges. Manual
test workflows can disable it with `MEH_SYNC_AUTOMATIC=0`. A publish returns
only after the requested immutable record appears in a sent-record
acknowledgement. Fetch waits for a manual engine fetch, then pages records from
a durable local inbox. Delegate events are serial. Fetched assets are copied
before the delegate returns, and a following state serialization is stored with
the inbox state using an atomic replacement and file-system flush. This
preserves replay data before advancing the engine change token.

Each durable inbox has a generation UUID included in its page cursor. If the
inbox is rebuilt, the coordinator rejects the old cursor and replays instead of
skipping records at an offset that now means something different.

Unit tests cover durable inbox replay, duplicate delivery, cursor validation,
and account binding without contacting iCloud. Earlier signed Mac and iPhone
round trips passed for the version 1 single-note app. A signed Mac notebook
launch also joined the then-canonical note and synced a newly created folder.
Cross-device physical notebook delivery and physical iPad behavior remain
unverified. Other open checks include actual notification delivery, offline
handoff, account changes, and server conflicts.

## Throttling

Automatic or explicit exchanges honor valid saved retry deadlines. The
adapter persists the longest active retry-after delay, including per-record
errors, and waits before making further requests. A small availability-only
file also gates account discovery after app restart; it is never used as proof
of account identity. Pending snapshots remain durable throughout the cooldown.
Retry waits use elapsed uptime. A saved boot-time marker lets repeated app
launches during the same boot count time already waited. A reboot, an
unavailable marker, or a calendar step that changes the marker restarts the
full saved delay conservatively. The marker stays in local sync state and is
not sent to CloudKit. Older cooldown files migrate to this format without
discarding the server delay.
If the duplicate deadline is damaged but its elapsed-time anchor is valid,
the adapter preserves the anchor and reconstructs the deadline. If no usable
retry timing can be decoded or safely migrated, the adapter clears
only the cooldown and its duplicate deadline, records recovery in the sync
event log, and retries immediately. Missing cooldown metadata is recovered
the same way when transport state still contains a retry deadline. Notes,
pending uploads, account binding, and other sync state remain intact. A new
server retry delay is persisted and respected normally. Unreadable files
and failed recovery writes still stop setup. Damaged transport state is set
aside and rebuilt; see [sync when something is
damaged](sync-damage-recovery.md).
If Apple reports throttling or service unavailability without a usable delay,
the adapter waits 30 seconds. A failed cooldown write stops further requests
until the adapter is recreated from durable state.

Tests cover nested retry metadata, fallback delays, deadline persistence,
repeated same-boot launches, reboot and legacy recovery, pending uploads,
and startup gating with a simulated clock. They do not
intentionally trigger Apple's real quota or throttling mechanisms. See
[automatic scheduling](notebook-sync-scheduling.md) and
[batching](notebook-sync-progress.md) for the implemented notebook behavior.
