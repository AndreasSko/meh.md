# Sending only a note's changes

A sync used to upload the whole note every time: the Automerge document
with its full history, even after a few typed words. Since #453 a pass runs
5 seconds after typing stops, so a long note is uploaded often. A note
with 100,000 keystrokes of history is about 230 KB, and five seconds of
typing added to it is about 4 KB.

Change records send just those changes. Another device applies them to the
version it already has. Sending them raises the notebook's format, so
older apps ask for an update; see [rollout](#format-and-rollout).

## Sizes

The warm sync benchmark from [sync performance](sync-performance.md)
types a few words into one long note on one device and syncs both. With
`MEH_WARM_SYNC_BENCHMARK_CHANGES=1` the sender sends change records, and
`send_note_bytes` counts the note bytes it uploads. Medians of 7 rounds,
release build, M3 Max; samples are in
`docs/benchmarks/sync-change-records-2026-12-12.json`:

| Note history | Uploaded per sync | Receiving the edit |
| --- | ---: | ---: |
| 2,000 keystrokes | 5.2 KB → 1.0 KB | 30 ms → 26 ms |
| 20,000 keystrokes | 46 KB → 1.2 KB | 167 ms → 131 ms |
| 100,000 keystrokes | 227 KB → 1.2 KB | 836 ms → 650 ms |

A full copy costs about 2.3 bytes per keystroke, because Automerge
compresses a saved document column by column. A change costs about 150
bytes per keystroke: each one carries its own actor, sequence number,
time, and parent hash. So changes only pay off for longer notes. The
2,000-keystroke note still sends a full copy every third pass, which makes
its average 2.2 KB. Receiving is faster because the device applies the
few changes instead of reading and merging a whole copy.

## When a pass sends changes

A note is sent as a change record when all of these hold:

- this release sends them (`NotebookSyncFormat.sendsChangeRecords`),
- the storage already requires format 3 of every reader (see below),
- the storage holds an earlier version of the note: the heads this device
  last uploaded or received for it (`acknowledgedHeads`), and the note's
  history contains them,
- the changes since then, plus the change records already sent since the
  last full copy, are less than half the size of a full copy.

Otherwise the pass sends a full copy, as before. The size rule makes short
notes always go whole, and makes long notes go whole now and then. That
matters for cleanup: only a full copy can replace change records.

A change record is an ordinary note record with one more field, `base`:
the heads its changes build on. Its bytes are `encodeChangesSince(base)`
and its heads are the note's heads after them. The record ID binds the
base and heads as well as the bytes.

## Receiving

A device first checks a received change record on a copy of its stored
note: the note's history must contain the record's base, the changes must
reach the record's heads, and they must not bring anything else, which
would show up as an extra head. The result must still be a valid note,
with the same ID and schema. A record that fails is damaged and skipped,
like a damaged full copy.

Only then does the note itself take the changes: an open editor merges
them with any unsaved typing, and a note that isn't open is rewritten on
disk. Both take the changes as the copy applied them, not the record's
own bytes. Automerge queues changes whose dependencies are missing, keeps
them when saving, and applies them once the dependencies arrive, so the
record's bytes could slip in a change it doesn't declare. Notes that need
repair take the full result, as before.

The changes a record builds on can arrive later than the record, for
example on a new device that fetches records in storage order. Such a
record waits in the note's folder, under `changes/`, written to disk
before the page that brought it is marked as received. Every note record
applied later retries the waiting ones for that note. Deleting the note
removes them with its folder. A waiting record that is damaged on disk
starts a replay on the next sync, which receives it again, and one kept
from a notebook that a Replace join discarded is dropped. A change record
for a note whose file can't be read doesn't wait: the note is skipped
like for a full copy, and sync receives it again once the note is
readable.

## Cleanup

[Snapshot cleanup](snapshot-cleanup.md) deletes a record only when another
record for the same document contains its whole history. A change record's
history is the set of changes between its base and its heads. Any full
copy whose history contains both its base and its heads therefore contains
every change in it, so cleanup checks exactly that. A change record never
counts as covering another record: it lacks the changes it builds on. The
same rule applies when this device sees another device's cleanup delete a
record, and on S3.

Cleanup keeps a note's change records until a later full copy covers them.
The size rule above sends that full copy before the change records add up
to half of one. On S3, cleanup also checks a record the way receiving does
before it lets the record replace another, so a damaged copy can't cost a
note its last full copy.

An S3 bucket can lose objects outside the app, for example through an
expiry rule, which removes the oldest objects first: the full copy before
the change records that build on it. S3 stores change records under keys
ending in `.changes.json`, so the daily check of what the bucket holds
counts only notes that still have a full copy. A note without one is sent
in full again.

## Format and rollout

Format 3 means "note records may hold only changes". A device that doesn't
know format 3 can't read such a record. Without the format check it would
skip the record as damaged and silently miss that edit, so the format must
be raised before the first change record is visible:

- A device that wants to send change records first raises its catalog to
  format 3. Publishing that catalog raises the storage's requirement: on
  iCloud in the same atomic save as the catalog, on S3 in `format.json`
  before the log entry that lists it. See
  [notebook upgrades](notebook-upgrade-safety.md).
- Change records go out only from the next pass, once the storage already
  requires format 3. Both transports refuse a change record before that.
- Older apps then show **Update required** and keep their notes editable,
  as for attachments.
- An older app that was already writing when the format went up can still
  write `format.json` on S3 with its lower version. A device that finds the
  storage below its own catalog's format sends the catalog again, which
  raises it back. Until then it sends full copies.

Unlike attachments, change records raise the format of every notebook on
its first sync with this release. Older apps on the same notebook show
**Update required** from then on, rather than only once someone adds an
attachment. `NotebookSyncFormat.sendsChangeRecords` turns sending off
again if that needs to wait a release.

The local HTTP test service stores only full copies.
