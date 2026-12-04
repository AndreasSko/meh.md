# Documentation

Start with the [project README](../README.md) for the app's purpose. These
pages separate product direction, current behavior, development instructions,
and the evidence collected along the way.

## Direction and design

- [Product brief](product.md): personal goals and scope.
- [Roadmap](plan.md): milestone status and follow-up issues.
- [Architecture](architecture.md): the current notebook design.
- [Design language](design-language.md): ink, faces, and where humor fits.
- [Native editor decision](decisions/001-native-text-editor.md).
- [Document boundary](decisions/002-document-persistence-boundary.md).
- [Automerge save-state decision](decisions/003-automerge-save-state.md).

## Build and validate

- [Development builds](development-builds.md): Local, development-cloud, and
  production-cloud schemes.
- [CloudKit setup](cloudkit-sync-setup.md): signing and container setup.
- [Releasing](releasing.md): versions, release notes, and how a build moves
  from internal TestFlight to the beta and the App Store.
- [Internal TestFlight delivery](testflight-ci.md): CI triggers, credentials,
  signing assets, and first-run verification.
- [Local sync service](local-sync-service.md): account-free replication tests.
- [Notebook sync validation](notebook-sync-validation.md): local checks, CI,
  and recorded scale measurements.
- [Sync when something is damaged](sync-damage-recovery.md): what is
  skipped, repaired, or rebuilt, and what still pauses sync.
- [Sync performance](sync-performance.md): synthetic history benchmarks and
  measured device-side improvements.
- [Automatic sync](notebook-sync-scheduling.md): scheduling behavior and a
  physical-device checklist.
- [Screenshots](screenshots.md): README and App Store captures, sample
  content, and launch settings for a tidy, synced notebook.
- [App Store page](app-store.md): store text in the repo and publishing it
  with one script.

## Notebook behavior and contracts

- [Notebook core](notebook-core-contract.md): identity, folders, and Trash.
- [Offline-first startup](offline-first-startup.md): write before iCloud is
  available and connect later without losing local notes.
- [Local search](notebook-search.md): matching, Quick Open, and native Find.
- [Version history](note-history.md): the timeline, every saved state, and
  what each edit changed.
- [Note templates](notebook-templates.md): reusable notes, recursive template
  folders, and destination and filename defaults.
- [Markdown snippets](notebook-snippets.md): reusable text, folder categories,
  and insertion-time variables.
- [Time calculator](time-calculator.md): live time sums in a note, an
  experiment behind a Labs setting.
- [Text rules](text-rules.md): scripts that show patterns like Bible
  references as links or add details, without changing the note; a Labs
  experiment.
- [Encrypted notes](note-encryption.md): a password for a note or a folder,
  Face ID, and what stays sealed on devices and in sync, behind Labs.
- [Widgets](widgets.md): Recents or one note on the Home Screen and the Mac
  desktop, and how the app shares notes with them.
- [Create Note in Shortcuts](shortcuts.md): add a note from any app, and
  the links that open it.
- [Navigation and preview](notebook-navigation-preview.md): app interaction
  and the isolated Debug workspace.
- [Folder pages](notebook-folder-pages.md): a folder's notes as a list or
  cards, and the path above a note.
- [Markdown import](notebook-import-contract.md): source-preserving import.
- [Attachments](attachments.md): PDFs, images and other files beside notes,
  and how their bytes sync.
- [Markdown copies](markdown-copy-contract.md): portable, one-way output.
- [Markdown backups](markdown-backups.md): local schedule and retention.
- [Local durability](durability-contract.md): per-note save and recovery rules.
- [Notebook sync](notebook-sync-contract.md): bootstrap and durable
  replication.
- [Sync backends](sync-backends.md): what a storage backend provides and
  how it plugs in.
- [S3 sync](s3-sync.md): syncing through Amazon S3 or MinIO, setup, and
  limitations of the beta.
- [Notebook upgrades](notebook-upgrade-safety.md): update requirements,
  atomic CloudKit publication, and release order.
- [Sync progress](notebook-sync-progress.md): batching, status, and
  diagnostics.
- [Permanent deletion](notebook-permanent-deletion.md): confirmed cleanup.
- [Notebook organization](notebook-browser-operations.md): manual order,
  batch actions, browser undo, and portable dates.

## Execution and verification records

These are dated plans and observations. Earlier checkpoints describe the app
as it existed then, including the retired single-note workflow. Use the
roadmap and linked issues for follow-up status, and the contracts above for
current notebook behavior. Passing historical checks does not establish
acceptance of later implementations.

- [Editor investigation](editor-investigation.md): alternatives and spike
  tests.
- [Large-note typing regression](editor-typing-regression.md): regression
  evidence, root cause, and the CI guard contract.

## Proposals

- [Development iCloud recovery](notebook-cloud-recovery.md): proposed remote
  reset behavior. This is a proposal, not an available recovery command.
