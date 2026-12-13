# Sync performance investigation

The first benchmark isolates device-side CloudKit bookkeeping. It uses the
real `CloudKitTransportStateStore` with fictional Automerge records and real
durable writes. It does not create a CloudKit container, contact iCloud, launch
an app, or read an existing notebook. It is not an end-to-end sync benchmark.

## Repeatable release benchmark

Run from the checkout to measure, using a new output directory:

```sh
scripts/run_sync_performance.sh /tmp/meh-sync-baseline
```

The runner saves the revision, working-tree status, toolchain, OS, test log,
and machine-readable `results.jsonl`. It refuses to overwrite an existing
run. Compare the same configuration on the same machine with other heavy work
stopped. There are no flaky elapsed-time assertions in the ordinary tests.

The default cases contain 10 notes with 10 retained revisions each, 100 notes
with 10 revisions, and 100 notes with 30 revisions. Each case runs seven
times. Override the matrix explicitly for more notes or deeper history:

```sh
MEH_SYNC_BENCHMARK_NOTES=10 \
MEH_SYNC_BENCHMARK_REVISIONS=100,500 \
scripts/run_sync_performance.sh /tmp/meh-sync-deep-history
```

`MEH_SYNC_BENCHMARK_NOTES` and `MEH_SYNC_BENCHMARK_REVISIONS` accept up to four
distinct comma-separated integers, each between 1 and 1,000. Their Cartesian
product is limited to 12 cases, each with at most 5,000 retained body records.
`MEH_SYNC_BENCHMARK_REPETITIONS` accepts 1 through 8 (default 7). The fixture
generator is checked in; generated databases live only in temporary test
directories and are removed afterward. Names, identities, text, and edit dates
are fictional and fixed. Automerge actor IDs are generated, so fixtures are
semantically repeatable rather than byte-identical across runs. Results report
actual byte counts to expose material differences.

Each revision adds one character to a short note and retains its full snapshot.
Each repetition starts with the same generated state for that case. Fixture
generation and initial store opening are excluded from the measured operations.
These are warm filesystem measurements, not cold disk or physical-device data.

The JSON output includes every sample, median, nearest-rank p95, snapshot
bytes, manifest bytes, retained payload bytes, total disk bytes, and retained
record counts. With seven
samples, p95 is the maximum sample; it is descriptive rather than a
population estimate.

Measured phases:

- Full state validation, including snapshot decoding and hashes.
- Full state JSON encoding.
- The first changed engine-state update, including legacy payload migration.
- A later metadata-only engine-state update with a durable manifest write.
- Repeating that exact engine-state update without changing any data.
- Appending one additional character-edit snapshot with a durable write.
- Reopening the state store and checking its persisted contents. The same
  build wrote the store, so this measures the trusted path described below.

Reopening verifies that the engine state and added snapshot survived. A small
payload change still requires durable storage; no benchmark weakens the
flush-before-acknowledgement contract.

## First optimization: reuse exact validated records

On an already-open store, unchanged inbox slots and outbox entries can reuse
their previous successful validation. Equality checks the entire record,
including snapshot bytes, heads, kind, and identity. Record IDs alone are
insufficient: they do not bind claimed heads. New or changed records still
decode and validate, and all deletion and protocol invariants still run.

Only the last successfully persisted state supplies this trust. Opening a
store still validates every record, and a failed write cannot advance the
trusted state. This avoids adding a separate cache or changing the file format,
cursor positions, snapshot retention, or durability ordering.

On macOS 27 arm64, Xcode 27.0, Swift 6.4, release configuration, seven warm
samples with 100 notes and 30 revisions each gave these medians:

| Operation | Baseline | Reuse validation |
| --- | ---: | ---: |
| Changed engine state | 393.02 ms | 23.25 ms |
| Append one character snapshot | 390.62 ms | 23.77 ms |

These are full durable updates, not just the validation subphase. Startup still
fully validates history. Cloud transfer and end-to-end sync were not measured.

The deeper case (10 notes, 500 revisions each) reduced changed engine-state
updates from 2,538.92 ms to 44.49 ms, and one-character snapshot appends from
2,540.24 ms to 46.13 ms. Full startup validation is intentionally unchanged.

## Second optimization: skip unchanged state writes

After running the update closure, an exactly equal state needs no additional
validation, encoding, or disk write: that state is already durable. Writer
retirement and latched write failures are checked first. Incoming duplicate
records are still validated by the closure, so duplicate handling cannot hide
malformed input. The closure's return value is preserved.

This helps repeated engine-state callbacks and duplicate inbox bookkeeping.
Its frequency in a real sync pass has not been measured. It does not skip any
write that would change persisted state.

For 100 notes with 30 revisions each, the median identical-update time fell
from 22.59 ms after validation reuse to 0.0042 ms with write skipping. Its
baseline was 392.16 ms. This measures an exactly identical engine-state
payload; it does not establish how often CloudKit produces duplicate updates.
The no-op measurement is near timer and actor-call overhead, so its useful
guarantee is zero additional writes rather than a precise speedup multiplier.

## Recorded release results: 2026-09-27

All runs were sequential, before the broader tests and builds. Full samples,
byte counts, environment, and source revisions are saved in the
[machine-readable evidence](benchmarks/sync-state-2026-09-27.json). The harness
commit is `5328785`, validation reuse is `d80405b`, and no-op writes are
`e21097c`. The latter was measured on the default matrix; the larger cases
below compare the baseline with validation reuse alone.

Changed engine-state updates, including durable writes (seven-sample medians):

| Notes | Revisions per note | Baseline ms | Reuse ms | Speedup |
| ---: | ---: | ---: | ---: | ---: |
| 10 | 10 | 12.93 | 1.10 | 11.8x |
| 100 | 10 | 121.52 | 7.05 | 17.2x |
| 100 | 30 | 393.02 | 23.25 | 16.9x |
| 10 | 500 | 2,538.92 | 44.49 | 57.1x |
| 1,000 | 5 | 672.83 | 31.81 | 21.2x |

The largest fixtures contain 5,000 body snapshots plus one catalog snapshot.
The deep-history file is about 8.3 MB, and the 1,000-note file about 3.9 MB.
This demonstrates an avoidable per-operation local cost, not an equivalent
reduction in total cross-device sync latency. JSON encoding and full-file
writes remain; startup validation and network behavior are unchanged.

Verification on the final implementation:

- Full deterministic and loopback runner: 686 Swift tests passed, two expected
  skips (opt-in benchmark and native insertion indicator), no failures.
- All 16 Python local-service tests passed.
- Unsigned Release builds passed for macOS and generic iOS Simulator.
- Independent code review found no correctness blocker in validation reuse,
  duplicate handling, retirement, or failed-write behavior.

The benchmark can be rerun from the harness commit for a baseline, then from
either optimization commit with the same parameters. Do not compare results
while running builds or other CPU-intensive work. No CloudKit requests or
physical-device acceptance checks were performed in this investigation.

## Separate immutable payloads from checkpoints

Local disk format 1 stores each exact SyncRecord in a SHA-256 named payload
file and keeps references in the checkpoint manifest. Cloud records and
exported SyncRecords retain their existing format. Opening legacy state is
read-only; its first changed commit writes and flushes payload files before
atomically replacing the manifest. Later metadata commits reuse exact record
references. Inbox slots, generations, issued cursors, outbox records, and
deleted replay payloads are preserved.

Reopening verifies payload digests, record identity, notebook scope, and all
existing state invariants. Unknown local disk versions fail closed. Missing
or corrupt payloads are [set aside and rebuilt](sync-damage-recovery.md).
A failed manifest replacement leaves the earlier state
usable and can leave harmless unused payload files, which the next cleanup
deletes. The initial migration and full startup validation remain measurable
costs.

## Drop local copies of deleted records

Snapshot cleanup now also drops this device's copies of records iCloud has
deleted ([local copies](snapshot-cleanup.md#local-copies)). Measured with
`MEH_INBOX_COMPACTION_BENCHMARK=1 swift test -c release --filter
testCompactionShrinksSavedStateAndItsFullCheck` on 2026-12-12 (M3 Max,
fake CloudKit): a note with 20,000 keystrokes of history, typed into and
synced 100 times with change records on, then cleaned up once.

| | Before | After |
| --- | ---: | ---: |
| Saved records | 103 | 31 |
| Payload bytes | 120 KB | 38 KB |
| Full check when opening | 8.3 ms | 2.6 ms |

The 31 records left are the latest full copies and the change records sent
since, which iCloud keeps too. Without change records every sync adds a
full copy, and cleanup drops all but the newest.

Deletion checks now derive permanent-deletion markers only when unresolved
note bodies need them. Exact catalog evidence is cached for the lifetime of
the store; unchanged callback and post-fetch checks reuse the same result.
Full-history retirement evidence has a bounded process-local cache, while
remote survivor reads still prove that a covering record currently exists.
Account and canonical-format reads are reused only within an explicit
exchange. Publication still uses its live canonical compare-and-swap fence,
and account events, failures, or exchange completion invalidate that scope.

The event log keeps its latest 500 entries immediately available in memory,
coalesces writes, and flushes serially on a utility queue. Sync completion and
iOS background boundaries request a durable flush. A crash can lose events
since the last flush; diagnostic persistence never acknowledges note data.

The [2026-10-12 measurements][maintenance-evidence] use macOS 27.0.1 arm64,
Xcode 27, Swift 6.4, Debug builds, and three serial offline samples. With 120
fictional notes and 20 retained revisions per note:

| Operation | Main baseline | Payload separation |
| --- | ---: | ---: |
| Warm metadata update | 21.21 ms | 10.37 ms |
| Append one snapshot | 21.49 ms | 11.67 ms |
| First changed update | 21.00 ms | 779.19 ms |
| Full durable reopen | 534.28 ms | 701.51 ms |
| Total retained disk bytes | 2,058,008 | 2,429,993 |

The first changed update includes one-time migration. Reopening reads and
verifies individual payload files, so startup is slower in this fixture. The
manifest falls to 377,958 bytes, but retained files increase total storage by
18.1%; smaller manifests must not be reported as saved local storage.

For 267 fictional items across 30 catalog snapshots, a catalog-only deletion
check falls from 1,961 ms to 0.059 ms because no note bodies need tombstones.
An unresolved note still needs its first catalog scan: 2,062 ms versus 1,916
ms. Identical subsequent evidence avoids repeating the baseline's roughly
2,045 ms scan; near-zero cached samples chiefly demonstrate skipped work.
These are Mac microbenchmarks, not a physical iPhone profile or a guaranteed
cross-device sync speedup. The fixtures use generated Automerge actor IDs and
are semantically equivalent, not byte-identical.

[maintenance-evidence]: benchmarks/sync-maintenance-2026-10-12.json

## Trust records saved by the same build

A Time Profiler recording of a Release build on an iPhone 12 Pro Max showed
about 27 s of sync CPU at launch. About 21.5 s of it was spent opening the
transport state: each saved record was decoded as a full Automerge document
again, although it had passed the same check before it was saved. Catalog
snapshots took about 50 ms each, and about 200 were stored.

Each saved record lives in a payload file named by the SHA-256 of its exact
bytes, and opening the store already checks every file against that digest.
The store only writes records that passed full validation. The manifest now
also records which build wrote it, using the Mach-O UUID of the app binary.
When the same build opens a manifest it wrote, the digest check proves each
record is unchanged since it was validated, so decoding it again is skipped.

Everything else still runs on every launch: payload digests, record IDs
matching their payload references, protocol version, deletion and cleanup
rules, and canonical record checks. Records are also still validated when
they are applied to the notebook and before they are uploaded.

A different build, any app update, a manifest without a build stamp, or the
older inline format still validates every record in full. For a payload
manifest this now usually happens in the background; the exceptions, which
are still checked in full on open, are in the next section.
After that full pass, a payload manifest is rewritten with the new stamp;
if that write fails, the next launch validates in full again. Inline state
keeps its existing migration: it is stamped with its first changed commit.

With 100 notes and 30 revisions each (3,001 records), a release build on
macOS 27 reopened the store in 219 ms instead of 593 ms (median of five).
The remaining time reads and hashes the payload files.

On the same iPhone 12 Pro Max with a real notebook, a Release build was
profiled for two launches after installing it. The first launch validated in
full and stamped the manifest; the second took the trusted path:

| CPU during startup sync | First launch | Second launch |
| --- | ---: | ---: |
| Opening the transport state | 17.4 s | 0.37 s |
| All of `NotebookWorkspace.start` | 21.6 s | 4.6 s |

Most of what remains is the exchange itself (3.3 s), including the history
check of saved checkpoints (2.0 s).

## Check saved records after an update without holding up sync

The full check above still ran at the first launch after every update, and
sync waited for it: about 17 s on that iPhone. Opening a manifest from
another build now does the same quick checks as the trusted path, plus a
check that each record's ID matches its contents (a hash, without reading
the document), so sync starts right away. That is safe because the digests
prove each record is unchanged since an earlier build checked it, and every
record is checked again by this build when it is applied to the notebook or
sent. The ID check matters because record IDs choose which cloud copies a
deletion removes, before any record is applied.

What remains is the question whether this build still accepts every saved
record. After the first sync pass, the workspace runs that check at
background priority, on its own copy of the records, so sync passes don't
wait for it or cancel it. Until it passes, saved manifests carry no build
stamp, so a relaunch checks again. When it passes, the manifest gets this
build's stamp. Records saved in the meantime were checked before they were
saved.

Some work reads saved records without applying them, and decides from them
what is deleted: resolving remote note deletions, purging permanently
deleted notes, planning snapshot cleanup, and retiring snapshots. Some of these reads skip full validation
on purpose, as the store only holds records that passed it. So the store
runs the check itself before any of them, if it hasn't passed yet; usually
it already has, and the workspace starts snapshot cleanup only after the
check passed. Callers that arrive while a check runs wait for that same
check, so it never runs twice at once. Pending uploads, which the sync engine may send right away,
are few and get the full check when the state is opened. So nothing this
build deletes, applies or sends relies on a record it hasn't checked.

When a record fails, the result is the same as when opening found it
before: the transport halts as interrupted, the next refresh replaces it,
and the new one sets the saved state aside and fetches it again from
iCloud. The manifest saves that the check failed, so that open checks
every record in full first; if saving fails, the app still remembers it
until it quits. Interrupted halts now get the usual retry backoff, so a
replacement that fails to open, for example offline, is tried again. The
older inline format, which has no digests, and state that still needs the
legacy deletion recovery, which reads histories before sync starts, also
still get the full check when opening.

The full check, in either place, now reads records on every core at once.
Each record is decoded on its own, and the first failure stops the rest.
For 3,000 note records on a 14-core Mac (debug build), the check took
0.38 s instead of 2.6 s.

## Compare checkpoint history as raw hashes

Each exchange first confirms that the note files still contain every version
sync last applied or confirmed; otherwise it replays from the start. On the
iPhone launch above this check took 2.0 s, and about 1.1 s of it turned every
change hash in every note's history into hex text, one byte at a time.

The check now keeps each history as raw change hashes and parses only the
saved checkpoint heads, usually one or a few per note, into the same form.
The comparison and its result are unchanged. A head that is not lowercase
hex of the right length still counts as missing and triggers a replay,
exactly as it did when it could never match the hex text.

On the same iPhone, the history check fell from 2.0 s to 0.95 s of CPU on a
launch that trusted its saved state, and the whole startup sync from 4.6 s to
3.7 s. What remains is decoding each note and listing its history.

## Receiving a small change after launch

A note edited on one device could take a while to show up when the app
opened on another. This benchmark measures that case without iCloud: two
devices sync over the in-process fake CloudKit server, the sender edits
one note and adds one, and the receiver restarts like a fresh app
process and syncs. Times are counted from the start of the receiving
pass, with opening the saved state reported separately.

```sh
MEH_RECEIVE_BENCHMARK=1 \
MEH_RECEIVE_BENCHMARK_CASES=1000x3,1000x3c,1000x3@150 \
swift test -c release --disable-sandbox --filter CloudKitReceivePerformanceTests
```

A case is `notes x versions`. A trailing `c` runs snapshot cleanup on
the sender after its change, so the receiver also confirms retired
snapshots. `@150` adds a 150 ms delay to every fake server request.
`MEH_RECEIVE_BENCHMARK_TRACE=1` prints the sync log of the last pass.

Profiling the pass showed that most of the time went to reading the
same data again, not to new work:

- Each catalog read parsed one order key per item with `String(format:)`,
  about 40% of reading a large catalog. It now parses the bytes.
- One launch validated the same catalog bytes three times. The catalog
  now reuses the items of exactly equal bytes it validated before.
- The history check decoded every note's full history. A note whose
  recorded heads equal the heads just read from its file is now skipped.
- Notebook scans read note files one after another. They now read up to
  16 at once.
- Confirming retired snapshots read every stored catalog version in full
  to find deletion markers and history. Stored records already passed
  full validation, so only the needed fields are read.
- Record IDs were hex-encoded with `String(format:)` per byte.

Medians of five runs, release build, macOS 27.2 on an M3 Max, before
(`31bf2274`) and after this change:

| Case | Change applied | Whole pass | Opening state |
| --- | ---: | ---: | ---: |
| 100 notes | 134 → 45 ms | 163 → 60 ms | 32 → 16 ms |
| 1,000 notes | 1,574 → 362 ms | 1,869 → 501 ms | 413 → 152 ms |
| 2,000 notes | 3,864 → 721 ms | 4,710 → 1,029 ms | 1,026 → 309 ms |
| 1,000 notes, cleanup | 2,761 → 451 ms | 3,069 → 589 ms | 410 → 154 ms |
| 1,000 notes, 150 ms per request | 2,892 → 1,679 ms | 3,195 → 1,814 ms | 748 → 502 ms |

These are Mac measurements with a fake server, not iPhone or iCloud
timings. With a network delay, the nine sequential requests before the
first change applies now take most of the time. They check the account
and the notebook's format twice on purpose: once to join, and again
right before receiving. Overlapping the direct server read with the
local checks could shorten this, but it would need to hold the fetched
changes until both checks pass in the same pass.

## Keep sync passes off the main thread

A sync pass runs on the main thread, so whatever it does there can hold
up typing. That kept automatic sync 10 seconds behind the last edit.
This benchmark measures what a pass costs the main thread while a long
note is open: two devices share the fake CloudKit server, both have the
same note open, and each round types into it, runs the sender's pass,
the receiver's pass, and then a pass with nothing to do.

```sh
MEH_WARM_SYNC_BENCHMARK=1 \
MEH_WARM_SYNC_BENCHMARK_CASES=1000x20000 \
swift test -c release --disable-sandbox \
  --filter CloudKitWarmSyncPerformanceTests
```

A case is `notes x keystrokes`: the open note's history holds one change
per keystroke. Besides wall time it reports the main thread's CPU time
and its longest stall, the longest it went without running a 1 ms timer.
`MEH_WARM_SYNC_BENCHMARK_TRACE=1` prints the sync log of the last round.

A profile showed where the main thread's time went:

- Every scan built a new storage object, with its file URLs, for every
  note. A replica now keeps the URLs, and shares a note's storage while
  something holds it, such as an open note.
- Note IDs were sorted by their strings and the notes folder listed on
  the main thread. Both now happen on another thread, sorted by bytes,
  which gives the same order.
- The sync state was encoded and written on the main thread, several
  times per pass, mostly unchanged. It is now written on another thread,
  still awaited in order, and only when it changed. The link journal is
  also only written when it changed.
- Each received record read the catalog's items twice. The catalog now
  keeps item kinds and deletions until it changes.
- A received version of an open note was decoded and merged on the main
  thread. It is now merged into a copy of the last saved version on
  another thread; the live document then applies only the missing
  changes. It holds every change of the saved version, so none can be
  left out. When the document was replaced meanwhile, or the histories
  only connect through unsaved changes, the merge still runs on the main
  thread as before.

Each pass also did work twice:

- It read every note file three to four times. It now reads them once at
  the start, and again only after received records change a file. This
  device's own uploads coming back change nothing. The final read still
  runs, so edits saved during a pass leave it pending for the next one.
- The history check decoded every note this device changed since the
  last pass. A note save already checks that the new version's history
  holds the replaced one, so the storage now remembers the heads it
  replaced and the check trusts them. This only holds for the exact
  bytes the storage last wrote; any other file is decoded as before.
- Merging and saving listed both full histories to find a shared change.
  They now look up the other side's heads first, which answers it
  whenever one side only adds to the other.

Medians of seven rounds, release build, macOS 27.2.1 on an M3 Max, main
(`4f8cf8ec`) before and this change after. The open note has 20,000
keystrokes, except 5,000 with 100 notes. Times in milliseconds:

| Pass | Notes | Main CPU | Longest stall | Wall |
| --- | ---: | ---: | ---: | ---: |
| Nothing to do | 100 | 34 → 7 | 3.0 → 1.1 | 44 → 15 |
| Nothing to do | 1,000 | 249 → 34 | 17 → 4 | 313 → 78 |
| Nothing to do | 2,000 | 555 → 81 | 40 → 8 | 739 → 215 |
| Sending an edit | 1,000 | 218 → 45 | 16 → 10 | 575 → 240 |
| Sending an edit | 2,000 | 413 → 84 | 33 → 11 | 867 → 379 |
| Receiving an edit | 100 | 78 → 11 | 46 → 2.7 | 134 → 63 |
| Receiving an edit | 1,000 | 360 → 64 | 145 → 8 | 555 → 303 |
| Receiving an edit | 2,000 | 643 → 109 | 188 → 9 | 993 → 460 |

The [full samples](benchmarks/sync-passes-2026-12-11.json) are saved.
The receive benchmark above, a fresh launch receiving one edit, went
from 656 to 534 ms for 1,000 notes, and from 1,859 to 1,749 ms with
150 ms per request, where the requests themselves dominate.

These are Mac measurements with a fake server. An iPhone is several
times slower, so the stalls that matter there are larger in the same
proportion. With a pass's main-thread cost this small, automatic sync
now starts 5 seconds after the last edit instead of 10; see
[scheduling](notebook-sync-scheduling.md).

### Syncing more often

The history view isn't affected: each keystroke is its own change,
whether a pass runs or not. What grows with more passes is upload and
storage churn. Every upload is a full copy of the note with its
history. A note written with pauses of 5 to 10 seconds is now uploaded
at each pause, where before it waited for a longer pause or the
60-second limit. Snapshot cleanup still removes copies
another one covers once a note has ten, so what stays in iCloud is
bounded as before; cleanup just runs more often.
[Change records](sync-change-records.md) send only the new changes of
long notes instead.

## Scope and next layers

The follow-up [local exchange benchmark](notebook-exchange-performance.md)
measures whole coordinator passes, repeated note reads, and Markdown
publication with synthetic notebooks up to 1,000 notes.

The local HTTP transport bypasses this CloudKit-specific state store. Therefore
fast HTTP sync alone cannot clear this code path. After this isolated work,
measure repeated notebook scans, local HTTP exchanges, editor application, and
Markdown-copy publication separately. The existing
[notebook validation runner](notebook-sync-validation.md) supplies correctness
coverage, but its synthetic scale timings use the in-memory transport.

CloudKit service latency, push delivery, rate limits, background scheduling,
and physical-device responsiveness require a later iCloud Dev run. Keep
automatic scheduling delay separate from active exchange time and correlate
upload acknowledgement with the receiving device's visible edit.
