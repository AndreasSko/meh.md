# Encrypted notes

Some notes are private: gift ideas, a journal, health notes. Today they are
only as private as the unlocked phone and the sync storage. iCloud protects
them, but anyone using the unlocked device can read them, and so can the
operator of an S3 bucket. Encrypted notes add a password of the note's own,
so the text and its history stay unreadable without it, on the device and in
every sync backend.

It is a Labs feature. Turning it on once, on any device, shows it on all of
them. Turning it off only hides the menu items; encrypted notes keep working.

## What people see

- **Encrypt Note…** in a note's menu and **Encrypt Folder…** in a folder's
  menu. Each asks for a password: one already used for other notes, or a new
  one. Every note can have its own password; sharing one is optional.
- An encrypted note is *locked* until it is opened with its password, or with
  Face ID (Touch ID on the Mac) when the password is saved on this device.
  While locked, only its name shows. **Lock Now** in the note's toolbar, or
  Lock Encrypted Notes in the Mac's File menu, locks every note again;
  **Lock Again** does it after leaving the app.
- A password can be saved on a device, or not stored there at all, in which
  case it is typed every time. Saved passwords never leave the device.
- Encrypting and **Remove Encryption** from a note's or folder's menu can
  be undone from the bar that follows them. Undoing a folder gives each
  note back the password it had before.
- **Settings › Encrypted Notes** lists each password by what it opens. There
  it can be saved on or removed from the device, changed, or its encryption
  removed. It also sets when Face ID is asked for and when notes lock again.
- Optionally, Face ID when opening meh.md unlocks the app and every note
  whose password is saved.
- A forgotten password cannot be recovered. The app says so where the
  password is set.

The flow is drawn in the [mockup][mockup].

[mockup]: https://claude.ai/artifact/4AKqV8U9xX4K98vmoruweX

## What is protected

Protected: a note's text, its full history, and its creation and change
dates. They are only stored and synced encrypted.

Not protected: everything in the catalog, such as names, folders, order,
Trash, Recents and pins, and [attachments](attachments.md) such as PDFs,
also in an encrypted folder. The number of edits, the size of a note, and when
it changes are visible to whoever stores the sync data. So is each
snapshot's list of current change hashes (its heads), which sync uses to
track progress.

A password is only as strong as it is long. The sync data lets its holder
try passwords offline, so the password field warns about weak passwords.

## Keys

Each password has a random ID and a record in the catalog with a salt, the
PBKDF2-HMAC-SHA256 round count, the hint, and a check value. The password
and the salt derive a 256-bit key with PBKDF2 (CommonCrypto). The check value
is an empty AES-GCM box that only opens with the right key.

An encrypted note has a random 256-bit content key per *generation*. The
catalog holds a key record for it, sealed with the password's key (AES-GCM)
and bound to the note, the generation and the password. Encrypting a note,
changing its password and removing its encryption each start a new
generation with a new key, so an old password opens nothing written
afterwards. Removing encryption stores the new key in the open: the note is
still sealed, but anyone with the notebook reads it, as before.

An encrypted folder records the password its notes use. A note created in
it is sealed with that password from its first save, and a plain note moved
in is encrypted right after the move; both need the password unlocked, and
the app asks for it. Each key record notes the folder its password came
from, so undoing or removing a folder's encryption only decrypts those
notes; a note with a password of its own keeps it. An encrypted folder
inside keeps its own password, also when the outer folder's encryption is
removed.

All of these are optional catalog registers, like templates and snippets.
Passwords and key records are never edited. A note's current generation can
hold two values when two devices changed it at once; both stay readable.
Nothing is bound to the notebook's identity, so joining or combining
notebooks keeps encrypted notes readable. CryptoKit and CommonCrypto are part
of the operating system, so export compliance stays as it is.

## Encrypted note bodies

The Automerge document of an encrypted note is sealed as a whole with its
content key. The sealed file starts with a short header that names the note,
its generation and the document's heads. The header is authenticated with
the content, so a body cannot be moved to another note. Each seal uses a
fresh random nonce.

On disk the note keeps `note.sealed` and `note.previous.sealed` instead of
the `.automerge` files. Sealed copies received while the note is locked, or
with a key this device doesn't know yet, wait sealed in `pending` and are
merged the next time it is unlocked.

In sync it is a new record kind, `encryptedNote`. Each generation syncs as a
document of its own, with an ID derived from the note and the generation, so
a new key always uploads and acknowledgments never mix generations. The
record holds the sealed bytes and the heads from the header, so progress
works without the key. A record kind older apps don't know only arrives
after the notebook format is raised, see below.

## Encrypting and decrypting in place

A note keeps its ID when it is encrypted, decrypted, or gets a new password.
Its Automerge history continues unchanged; only how it is stored and synced
changes. The catalog says which generation the note is at, and each device
brings its local files there as soon as it can open them:

- It merges the plain document, an open editor's text, and every sealed
  copy it can open, seals the result with the current key, and then deletes
  what it merged, including plain recovery copies. Plain text is never
  written for a note that is encrypted.
- A device that can't open the note keeps what it has and never uploads a
  plain copy of it. A stale plain copy stays on the device that already had
  it, until the note is unlocked there.
- A received plain copy of an encrypted note is merged while it is unlocked.
  If it is locked, it is received again once it unlocks.
- An editor open on a note that another device just encrypted saves what
  it holds and locks until the new password is entered here.

Once a device has uploaded a sealed copy of the current generation, and
holds nothing it hasn't merged, it retires the plain body and the older
generations in the catalog. Like a [permanent
deletion](notebook-permanent-deletion.md), their copies leave sync storage
after that catalog is stored, and stale copies can't come back. Other
devices take these removals as intended. A device whose edit to a retired
copy arrived too late, because it didn't know about the change yet, keeps
that edit in its own files and merges it once the note is unlocked there. A
plain copy that was already uploading when the note was encrypted is
removed with the plain body.

Snapshot cleanup can't read a sealed copy's history, so it only removes
exact duplicates of the same generation. Older copies of the current
generation stay until the next password change or a permanent deletion.

## Notebook format 3

Old apps must not see encrypted bodies they would skip, and then go on to
edit a plain-text copy of the same note. The first encryption record
therefore raises the [notebook format](notebook-upgrade-safety.md) to 3.
Format 2 is taken by [attachments](attachments.md). Apps that only read an
older format show **Update required** and keep working offline. Notebooks
that never use encryption keep their format, and turning on the Labs
setting alone changes nothing.

Every backend publishes the raised format before, or together with, the
first encrypted body. The format 3 catalog itself is also uploaded before
any sealed note, by every device, even when the catalog came from another
one, and a sealed note waits when that upload fails. An older app reading
any device's uploads meets the catalog that asks it to update, with one
S3 exception below:

- CloudKit raises the canonical record's gate in the same atomic batch as
  the first sealed copy, and a notebook encrypted before its first sync
  starts at format 3.
- S3 raises its format object before writing any record that needs it,
  and checks it again after each publish. An older app writes its own,
  lower format without any condition, so a write that lands in the same
  moment can still lower it until this device's next publish. Older apps
  skip a log entry they can't decode as a whole, so sealed notes get log
  entries of their own: a catalog never shares one with them, and its
  format 3 still makes an older app show Update required.
  The exception: while the format object is lowered, snapshot cleanup can
  remove the catalog a device's log points to before an older app reads
  that log. That app then skips both and isn't told to update until a
  later format 3 publish puts the format object back. Nothing is lost in
  the meantime. It can only edit plain copies it already had, which
  arrive as late plain copies and merge into the sealed note, and the
  sealed entries it skipped are read again after the update.
- The local HTTP service holds sealed notes back from apps that don't say
  they read format 3, and sends them the newest catalog instead, which
  asks them to update.

## Devices and Face ID

Unlocked keys live in memory only and are dropped on Lock Now, after Lock
Again, and when the app quits. Locking saves what was just typed first; a
note that can't be saved stays open and says so, rather than losing it. Leaving the app only counts once every
window is in the background, so a Face ID prompt or Control Center doesn't
lock anything.

A saved password is its derived key in a Keychain item for this device
only, readable after Face ID, Touch ID or the device passcode. One check
reads every saved password at once, for example when opening the app.
Removing a password from the device deletes its item. Nothing is synced to
iCloud Keychain.

## Where note text goes

Encrypted notes are left out of everything that reads note text on its own:
Recents and folder previews, which say "Locked", widgets, Markdown copies
and export. Search, backlinks, templates and snippets read them only while
they are unlocked; locked notes match by name. Share and Copy work on an
unlocked note, since they are deliberate.

When a note moves or is renamed, the links to it in an encrypted note are
updated only through that note's editor, once it is open and unlocked.
Until then the note stays on the list of notes to check, also across
relaunches.

Dated backups keep an encrypted note as one `.mehencrypted` file with its
sealed body, its key records and its password record, so it can be opened
later with the password. A note encrypted on another device that this
device holds no protected copy of yet, because it hasn't been unlocked
here, is left out of the backup rather than written as text, and the rest
of the notebook is backed up. Encrypting a note again after removing its
encryption leaves no copy with the readable key behind, on the device or in
a backup. Backups written before a note was encrypted keep
their plain copy until they are rotated out.

## Not in this version

- Adding notes to an encrypted folder without unlocking it, including from
  Shortcuts and Readwise.
- Importing Markdown files into an encrypted folder. The import is
  refused; import elsewhere and move the notes in.
- Opening a `.mehencrypted` backup file from the app.
- Encrypting the whole notebook, including names.
