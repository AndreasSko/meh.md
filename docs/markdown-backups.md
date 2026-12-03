# Automatic Markdown backups

The notebook keeps its current readable copy at
`Documents/Notebook Copies/Markdown`. Settings › Sync & Backups says where
to find `Documents/Backups` in Finder or Files. These are local app
documents, not a shared iCloud Drive folder. A backup stored only here may
disappear if the app is removed from an iPhone or iPad, so Sync & Backups
suggests exporting notes to keep a copy somewhere else.

Automatic backups default to daily with the latest 14 kept. Sync & Backups
also offers Off, Weekly, Monthly, a retention count, and Back Up Now. A newly
enabled schedule runs when due. The app checks on launch and activation,
uses a timer while running, and requests opportunistic iOS background time.
iOS decides when or whether to grant that time, so a missed backup catches up
when the app next runs. No network or successful CloudKit exchange is needed.

Each completed backup is a dated, browsable folder. It contains the active
Markdown note bodies and folder hierarchy, including empty folders. Trash is
excluded, and so are [attachments](attachments.md) for now. Before taking
a backup, the app flushes open note sessions and
reads locally persisted snapshots. Back Up Now also asks the visible editor
to flush its buffer. Any failed local save stops the backup. The writer
stages a complete tree, compares every written file with the expected bytes,
and only then publishes the folder. A failed or cancelled attempt leaves
earlier completed backups alone. Retention removes only completed backup
folders marked as belonging to the current notebook.

The current Markdown copy and backups are one-way output. Editing them in
Finder or Files does not change the notebook. The app does not promise
operating-system write protection for exposed files. Backups preserve
Markdown text and folder structure; they do not preserve notebook metadata
or Automerge history. The existing Markdown import can copy files back into
the notebook if needed; there is no separate backup restore workflow.
