# Attachments

People keep a PDF, a photo or a spreadsheet next to the notes about it.
Attachments let a notebook hold such files beside its Markdown notes, in
any folder, and sync them to every device.

## Using them

Import, also in the menu of the plus button, takes notes and files
together: Markdown becomes notes, every other regular file becomes an
attachment. Import Folder keeps the folder's files too. Hidden items,
links and packages are skipped, as before. A finished import shows no
alert; Files scrolls to what it added. Only skipped items are reported.

Files show in Files and on folder pages with an icon for their kind and
their full name, which shortens before its extension, as in Finder. A
folder page also shows each file's kind and size; in Cards, files get
their own row of tiles after the notes. Counts read "1 note · 3 files".

Opening a file shows it in Quick Look, which brings zoom and Share. Quick Look
doesn't save markup yet, as a file never changes once imported. On iPhone and
iPad a still picture opens in the app's own viewer instead, with zoom and
Share, which closes when swiped down as in Photos. Quick Look keeps the touches
on its preview to itself, so it can't be swiped away. The open note stays
underneath. A file's menu also offers Share… on iPhone and iPad. A file that is
only in the sync storage shows the download mark iOS Files uses and downloads
when it is opened; downloaded files stay on the device. Renaming a file selects
its name without the extension.

### When files download

Settings › Sync & Backups › Files › Download Files picks when this device
downloads files that other devices added:

- **With the Note** (the default): when a note that includes the file
  opens, so its images and cards show right away. Only embeds such as
  `![](tram.jpg)` count, also inside a sentence or in Source mode; a
  plain link downloads when it is tapped.
- **Always**: every file, as soon as it syncs, so all of them work
  offline. A row below the picker shows how many files are on the device
  and how much is left.
- **When Opened**: only when the file itself is opened.

In Low Data Mode, files wait until they are opened, and a card says
"Paused in Low Data Mode". A file that was downloading by itself stops.
Opening a file of 10 MB or more from a note then asks first, in a small
popover beside its card or link, or in an alert when there is nothing on
screen to point at. There is no
setting of the app's own for cellular data: Low Data Mode, and the
system's per-app Cellular Data switch, already cover it. The choice is
kept per device.

Files can be renamed, moved, sorted, trashed, restored and deleted
permanently, like notes. They don't appear in Recents, search, templates,
snippets or widgets. Settings › Storage lists their size under Attachments.

Export All Notes includes attachments in their notebook folders by default.
It downloads missing files before saving. If a file is unavailable or
damaged, the export stops. Turn off Include Attachments to export just
the notes. Markdown copies and [backups](markdown-backups.md) hold notes
only.

## Files in notes

A note can show files from its notebook. An embed such as `![](tram.jpg)`
alone on its line shows the image below the line in Live Preview, Reading
Mode and Speaker Mode, at its own size and never wider than the text. Other
files show as a card with their icon, name, kind and size; a file not
downloaded yet adds "Downloading…", "Paused in Low Data Mode" or
"Downloads when you open it". A tap opens Quick Look.
The menu also has Show Markdown, which puts the caret on the line so its
Markdown shows above the image. Embeds inside a sentence, list or quote
stay text, and Source mode shows only text.

A path that reaches no file shows an orange "File not found" card,
or "In Trash" when a file of that name is in the Trash. Trashing a file
doesn't warn about the notes that show it. A width written for Obsidian,
as in `![[tram.jpg|300]]` or `![Tram|300](tram.jpg)`, is followed; the
app never writes one.

Files get into a note in these ways:

- **Include File…**, the paperclip in the formatting bar and an item in
  the Format menu, lists the notebook's files and writes `![](…)`. Insert
  Link stays for notes and web addresses.
- **Suggestions**: `[[` and `](` list files with the notes; `![[` and
  `![](` list only files. A plain link such as `[budget](Budget.csv)`
  opens the file in Quick Look.
- **Drop or paste** a file or image from another app. It is copied into
  the note's folder and referenced on a line of its own. A name the folder
  already uses gets a number, as in `IMG_1 (2).jpg`. Real text still
  pastes as text; text that only names the file, as Finder and Safari add
  it, doesn't count. Paste and Match Style on the Mac always pastes text.
  Files dragged from the notebook's own list are referenced, not copied.
- **Share** a file to meh.md, or use Open With on the Mac. The sheet that
  asks where to save it starts at the top level.

Paths are relative to the note, with spaces written as `%20`, and
`tram.jpg` rather than `./tram.jpg` for a file next to the note. A path
without `./` also reaches a file from the notebook's top, as Obsidian
writes it. Moving or renaming a file, or the note, updates these paths
like the links between notes; see
[connected notes](connected-notes.md).

## Older versions

Older versions of meh.md can't read a notebook with files. The first file
raises the notebook's catalog to format 2, which versions with the
[upgrade safety](notebook-upgrade-safety.md) gate (0.31 and later) answer
by pausing sync with **Update required**. Their notes stay editable and
sync again after an update. A notebook without files stays at format 1,
so nothing changes for anyone until they add one.

On iCloud the format gate on the canonical record goes up with the first
catalog that holds a file. On S3 the folder's `format.json` goes up before
that catalog becomes visible, so an older device stops before it reads it.

## How it works

The catalog holds each file as an item of kind `attachment` with its name,
folder, order and Trash state, plus the SHA-256 digest and size of its
bytes. The bytes stay out of Automerge. Each file has its own ID, so two
imports of the same bytes are two items, and deleting one never touches
the other.

### Storing

`NotebookAttachmentStore` keeps the bytes at `attachments/<UUID>` beside
the note folders. A file is copied into `attachments/.staging`, hashed
while it is copied, synced to disk and then renamed into place without
replacing anything. A stored file is therefore always complete and was
checked once; it never changes, so opening it needs only a size check.
Quick Look and uploads use APFS clones, which cost no space.

Import copies files in while their source is readable, before the import
journal is written. An import that is canceled or refused before its
journal is written removes its copies; an interrupted one keeps them to
resume. At launch, half
copies and clones are removed; complete files stay even when no item uses
them, because a notebook that replaced this one, or an import set aside,
may still need them. Permanent deletion removes a file's bytes with the
note bodies.

### Syncing

`NotebookAttachmentSync` runs after each successful notebook exchange,
without holding it up. It uploads files this device holds and hasn't sent
yet, checking their bytes first, so a damaged copy never leaves the
device. A file the storage refuses is skipped; the others still go. It
gets a warning mark in Files, its menu says why, and the sync details
name it. The sync details also show the file being uploaded and how many
wait, as notes can be synced before a large file is.

Downloads that nobody asked for yet, for an open note or for Always, wait
in a queue and run one at a time; files of the open notes go first. Each
window reports the files its open note embeds when the note opens and
when the catalog changes. Always looks at every file again only when the
catalog changed. A failure that may pass, such as being offline, empties
the queue, and the next exchange, the network coming back or Low Data
Mode ending fills it again. Nothing downloads by itself until the app
knows whether Low Data Mode is on. A file that is opened downloads at
once, beside the queue. A reset or a storage switch stops the queue
before anything else, so no download reaches the old storage.

The bytes of a permanently deleted file are removed from the storage only
once the storage holds the catalog with that deletion, so no device is
left with an item whose bytes are gone. Progress is kept per storage and
notebook in `attachment-sync-<hash>.json`.

Each backend stores one object per file ID:

- **iCloud**: a `NotebookAttachmentV1` record with the bytes as a
  `CKAsset`, in the private zone `meh-md-attachments-v1`, so the notebook's
  sync engine never downloads files with the notes. Every request first
  runs the notebook transport's account check. See
  [CloudKit setup](cloudkit-sync-setup.md).
- **S3**: an object at `meh-notebook/attachments/<notebook>/<file>`. The
  SDK's requests hold their whole body in memory, so files go through
  URLSession straight between disk and the bucket. The SDK picks the
  address and signs each request in its headers, with the file's SHA-256
  as the payload hash: the service rejects bytes that changed on the way,
  and no presigned address or extra permission is needed. This also
  avoids aws-chunked uploads, which some services, such as B2, don't
  support.
- **The [local sync service](local-sync-service.md)**:
  `/v2/attachments`, for tests.

### Showing files in notes

The Markdown stays in the text. Live Preview collapses an embed's line
while the caret is elsewhere and gives the line extra space below; a
native view, placed like the table overlays, shows the image or card in
that space. Images are drawn from a thumbnail ImageIO makes away from the
main thread, and their pixel sizes are read once per digest. The scene
decides what each embed shows, from a lookup it builds once per catalog
change, since typing asks on every keystroke.

Drops and pastes go through the text view's paste delegate on iOS, which
handles both, and through the pasteboard on the Mac. Each file is copied
to a folder of its own first, so two files of the same name can arrive
together, then renamed and imported into the note's folder. Shared files
are read before a notebook is chosen, so they wait in a staging store and
move into the notebook's store on Save Here.

## Limits

- Imported files never change. Editing a file means importing it again.
- The app sets no size limit. iCloud counts files against the user's
  iCloud storage, and S3 takes up to 5 GB per file, as each goes up in
  one request.
- Transfers run while the app runs; iOS may stop them in the background.
  Uploads use cellular data and Low Data Mode too; see #421.
- A device that permanently deletes a file can race another device that
  is still uploading it; the late upload then stays in the storage unused.
- Combining two notebooks, or switching storage, keeps the files this
  device holds. Files only another device or the old storage held arrive
  once that device uploads them to the new storage.
