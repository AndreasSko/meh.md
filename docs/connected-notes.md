# Connected notes

Connect notes with Wikilinks or Markdown links, follow those links, return to
the previous reading position, and find notes that link to the current note.
The feature uses literal Markdown and adds no permanent sidebar or graph.

## Try it locally

Use the `meh.md iCloud Dev` scheme on macOS or an iPhone/iPad simulator.
Import the `Connected Notes` folder under `docs/fixtures/connected-notes` as a
folder, rather than importing each file separately. Open `Welcome` and follow
the links to `Project` and `Meeting`.

On Mac, click a rendered link in Live Preview to open it. In the active
paragraph or Source mode, ordinary clicks edit the literal text; Command-click
follows the link. Shift-click retains native text selection.
Clickable links use the native pointing-hand cursor. Following a link resolves
from catalog paths and reads only the destination note, without scanning the
notebook's other note bodies.
On touch devices, tap a rendered link with the keyboard dismissed; while
editing, use the contextual `Open Linked Note` action. Link destinations open
without keyboard focus.
On iPad, a compatible mouse or trackpad highlights the visible label of a
clickable link. Editing and Source mode retain the native text pointer.

Obsidian also opens links with an ordinary click, but its Command-click opens a
new tab. The app has no note tabs; Command-click remains an explicit way to
follow a link in the same window. See [Obsidian link controls][obsidian-tabs].

[obsidian-tabs]: https://obsidian.md/help/tabs

On iPhone and iPad, following a link adds a native navigation step in the
note column. The standard Back button returns to the preceding note, and so
does the edge swipe while the note column reaches the screen edge; iPadOS
does not offer it next to a visible sidebar. Command-[ also goes Back. On a
single column, Back from the first note returns to Files. Every
width uses the same split view, so folding iPhone Duo or resizing a window
keeps the open note and its visits. The Mac shows a Back button only while a
link journey has an earlier visit. It also offers Go Forward in Note Actions
with Command-]; Command-[ goes Back. Opening a note directly through Files,
Recents, Search, or New Note starts a fresh journey.
Each visit stores its own reading position; history belongs to the window.
On iPhone and iPad, the positioned transition preview remains visible until
the live editor has restored its reading anchor, preventing a flash at the top.
A retained preview applies its captured position during its first native
layout, so it is ready when a link transition exposes the preceding visit.
Following links and navigating history expands the destination's folders and
reveals its row in Files, without switching away from the editor. On Mac the
native row selection tracks the destination unless a batch selection is active.

Moving or renaming a note updates the links to it in other notes, and the
relative links inside the moved notes, so the Markdown works in other apps
too. Moving or renaming a file updates the links and embeds that reach it
the same way. Link labels stay as written. A wiki link by name, like
`[[Project]]`, already finds a note wherever it is, so only a rename
changes it. A message
says how many links changed; for a move it offers Undo, which puts the
notes and their links back.

`Note Actions > Linked from…` shows incoming links grouped by source note.
Tap an excerpt to open its actual occurrence. Unavailable note bodies are
reported rather than counted as empty notes.

Type `[[` for title/path/alias suggestions, then `#` for headings. Markdown
links get the same suggestions: right after `[label](`, the list shows the
notes the label matches, then the recent notes. Once you type after `(`, it
searches for what you typed. Picking a note writes its relative path and
the closing `)`. A destination that starts like a web address (`http`,
`www.`, or anything with `:`) closes the list. With no matching note the
list stays hidden and offers no New Note, since the destination is then
usually a web address. When a just-closed `[label]` names a note exactly, a
small highlighter chip after it offers the link in one tap.

Before anything is typed, the list shows recent notes in Recents order,
then the rest A–Z. While typing, a better match always comes first: the
title starts with the text, then a word in the title does, then the text
appears in the title or an alias, then only in the folder path. Recency only
orders notes within the same group, so the list doesn't reshuffle while
typing.

Arrow keys, Return, and Escape work with a hardware keyboard. All four
arrows move through suggestions and keep the selected result visible without
moving the caret. Modified arrows retain native text selection. The existing
Insert Link command opens a note/URL picker and inserts a relative Markdown
link. All insertions use native editor Undo. Title/path suggestions are
available from the catalog immediately; aliases, headings, and backlinks
appear as note bodies finish loading.
Opening a missing note offers explicit creation; destination folders must
already exist. An ambiguous filename opens a chooser with folder paths.

For isolated automated UI checks, Debug iCloud Dev also accepts
`MEH_NOTEBOOK_PREVIEW=1` with a unique alphanumeric/hyphen/underscore
`MEH_NOTEBOOK_PREVIEW_RUN` value. This stores a separate local fixture notebook
and bypasses CloudKit. Normal iCloud Dev launches keep their usual cloud mode.

## Implementation

- `NotebookLinkParser` interprets explicit Wikilinks and inline Markdown links,
  labels, path destinations, headings, and existing block identifiers. Plain
  `https://`, `http://`, and `www.` addresses and `<...>` autolinks are links
  too, of their own `url` kind: they always open outside the app and never
  resolve to a note, so indexing and export skip them. Headings include
  underline headings, using the same rule as the editor. UTF-16
  ranges are shared by presentation, activation, indexing, and export. Code,
  comments, and frontmatter are excluded. Incomplete Markdown links remain
  styled during typing, but are excluded from semantic resolution.
- `NotebookLinkResolver` combines source location with catalog paths and
  stable note IDs. It reports resolved, ambiguous, missing, external, and
  unsupported destinations. Links also reach the notebook's files: a
  Markdown path with another extension reaches only files, a path without
  one prefers a note, and embeds reach only files. See
  [attachments](attachments.md#files-in-notes). Unknown types and embeds
  cannot create a Markdown note accidentally. Backlink indexing and export
  reuse normalized path/suffix lookups rather than scanning all notes for
  every occurrence.
  Wikilinks resolve colon-containing note names before considering supported
  external URLs; explicit Markdown URLs retain their external meaning.
- `NotebookLinkIndex` derives incoming links from locally readable text.
  `NotebookLinkState` caches an on-demand corpus against search revisions and
  computes backlinks, headings, and aliases away from the main actor. Catalog
  descriptors include unavailable bodies, so pending downloads still resolve
  as existing notes. Reading unopened bodies creates no editor session.
- Imported folder roots carry synchronized `importRootID` metadata. Root
  identity survives wrapper renames; local moves update descendant scopes.
  Separately imported folders do not silently share bare Wikilink names.
  Standalone file imports use the ordinary notebook scope.
- Rename, move, batch move, and browser Undo record former paths and import
  scopes against stable note identities, in the same durable catalog write
  as the structural change. The shared resolver uses those synchronized
  locations, so old and offline links keep opening the right note.
- Link upkeep then rewrites the destinations that only reach a moved note
  through a former location, using the same translation as Export
  (`NotebookLinkRewriter`). It runs in the background, through the session
  of an open note and in the file of any other note. Rewrites leave the
  note's modification date alone.
- Export translates resolved relationships into the exported hierarchy while
  preserving labels, fragments, and valid destinations. Exporting one imported
  root produces a standalone vault; combined exports handle scoped duplicate
  names and filename collisions. Automatic backups keep exact source text.

## Reliability decisions

Rewriting links touches note bodies, which merge as text. A two-replica test
showed the risk: when two devices rename the same note while offline, each
replaces the same destination, and the merge keeps both new texts side by
side, like `[[FirstSecond]]`. So link upkeep follows these rules:

- Only the device that moved or renamed a note rewrites links to it and the
  links inside it. It records this in a local journal, along with the notes
  it still has to check, including notes whose text hasn't downloaded yet.
  A move is recorded before its catalog save and counts once the catalog
  shows it; a failed save doesn't change who is in charge. The journal
  keeps what this device changed, the name or the folder, and the device
  stays in charge while that part is still in the note's place. So another
  device renaming or moving the note again takes over, and when a rename
  here and a move elsewhere merge into a place neither device chose, both
  stay in charge.
- A rewrite must reach the same note with and without former locations,
  so it never opens the chooser. Ambiguous links stay unchanged, and so do
  links whose new destination would change how the note's links read, alone
  or together with the others, such as a name containing `<!--` or two
  names with a backtick. The old destination still opens the note in the
  app.
- Each rewrite is also recorded in the note. Automerge cursors name a character
  the same way on every device, so the record names the characters it wrote
  (the first one, and a hash of all of them) and the link it wrote into (the
  link's first character). Rewriting a link again deletes the records of that
  link this device knows, so two records of the same link mean rewrites from
  different devices. When their texts are intact and next to each other, with
  at most a space between, they are a merge, whether or not the result still
  reads as a link. Every device keeps the highest-ranked one (latest, then by
  record ID) and deletes the others. A device that hasn't seen every rewrite
  yet may keep a lower one for now, but none deletes the highest, so all end up
  with it. Deleting the same text twice is harmless, so devices agree without
  coordinating or a catalog. Text that upkeep didn't write, rewrites the user
  joined into one link, and rewrites the user edited are never repaired. If the
  kept name lost the rename, the device in charge rewrites it once its catalog
  shows that name.

Each record has its own key in the note, so two devices adding records
never conflict. Upkeep removes a record when it deletes the record's
characters itself; deleted characters stay deleted on every device, so
the record can't take part in a merge again. Older app versions ignore
the records. Automerge marks looked like a way to tag each rewrite, but
marks on deleted text spread onto their neighbors after a merge. Cursors
can't be stored as such, but the cursor of each character can be
compared with the recorded one.

Former locations stay as a safety net: links not rewritten yet, on another
device or in a restored version, still open the right note in the app.

If current and historical paths could mean different notes, show the existing
chooser. This includes reusing a renamed note's former path and moving a source
between folders or imported roots with different same-name destinations.
Literal Markdown has no creation-time identity, so a link written elsewhere
to a reused path may also require choosing. Ambiguous links remain unchanged
during export.

## Remaining boundaries

This feature does not provide complete Obsidian vault compatibility. The
following capabilities and evidence remain separate:

- Imported roots from earlier app versions have no origin metadata. Reimport
  the fixture folder to establish its scope; no heuristic migration is
  attempted.
- The index reads the corpus on demand rather than maintaining an incremental
  persistent index. A synthetic 2,000-note/20,000-link index took about 0.73
  seconds locally; cold body reads still need large-notebook measurement.
  Rename/move saves without reading note bodies. Link upkeep then reads
  every note in the background, so in a large notebook the message about
  updated links can take a moment.
- Reference-style Markdown links, asset import, embeds, Canvas, unlinked
  mentions, graph views, and block-authoring tools are outside this feature.
  Unsupported syntax remains literal text. Alias parsing covers ordinary
  frontmatter scalar/flow/block lists, not arbitrary YAML.
- Duplicate names trigger a chooser instead of reproducing undocumented
  Obsidian tie-breaking. No live Obsidian comparison has been performed.
- Suggestions use one glass card that floats over the note right under the
  caret's line, so the text around it stays visible. Near the keyboard it
  opens above the line instead. It keeps its side and left edge while the
  completion lasts, so it doesn't jump while typing; only a new line moves
  it. iPhone uses the full width; iPad and Mac use a narrower card lined up
  with the text being typed. On the Mac, Escape closes it instead of a
  close button.
- Link upkeep edits note text like a person would, so it can collide with a
  person's edit of the same link on another device while both are offline,
  like two people changing the same word. If someone changes `[[Old]]` to
  `[[Chosen]]` while another device renames Old, the merge can read
  `[[NewChosen]]` and has to be fixed by hand. Upkeep only repairs the
  collisions between its own rewrites.
- App-managed Markdown copies and automatic backups keep the exact note text.
  They show updated links once link upkeep has run; links another device
  still has to update keep their old paths until then.
- Tests exchange records between local replicas. They do not establish live
  cross-device CloudKit timing or physical-device interaction behavior.

## Validation

Core tests cover parsing exclusions and escaping, Unicode, mixed destinations,
ambiguous names, scoped imports, headings/blocks, aliases, backlink grouping,
unavailable bodies, atomic rename/move/Undo, interrupted writes, concurrent
offline renames, old-path links, source edits, and export/import round trips.
Link upkeep tests cover rewriting on move, rename and Undo, open notes,
notes that download later, relaunch, two devices renaming the same note
while offline until both hold the same text, a third device that gets both
bodies before either catalog, three devices repairing in pairs, user-written
links that look like a merge, joined or edited rewrites, a space typed
beside a rewrite, unsafe names alone and together, a link rewritten twice, a
failed rename, a later rename elsewhere, a rename and a move on two devices,
overlapping renames, and counts per rename.
Native editor tests cover insertion snapshot guards, literal source/Undo, live
preview spans, and incremental syntax behavior. App model tests cover visit
history and completion detection.

`NotebookLinksUITests` uses an isolated fictional notebook to exercise passive
link following, native Back/swipe, target-scoped backlinks, occurrence
navigation, `[[` completion, and a fresh Back route after inline rename.
Build and runtime results are recorded in PR #173. Simulator results do
not establish physical-device or live CloudKit behavior.

Automated PR execution of these UI checks, a runnable iOS native editor test
host, and frame analysis for brief transition flicker are tracked in
[issue #183](https://github.com/AndreasSko/meh.md/issues/183).
