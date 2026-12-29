# Connect a Mac assistant to meh.md

1. Open **meh.md → Settings → General** and turn on **Local MCP Server**.
2. Click **Copy Configuration**. In a trusted assistant that supports
   Streamable HTTP, paste it into the MCP servers configuration. If the
   client has separate fields, use **Copy URL** and **Copy Token**.
   For an Authorization header, enter `Bearer ` followed by the token.
3. Keep meh.md running. Ask the assistant to find a note and show its
   link and backlinks.

The server accepts connections only from this Mac. A cloud service cannot
reach it directly. The token grants access to all active notes in this
notebook, including open edits. The assistant may send content to its AI
provider. Treat the configuration like a password.

Access starts read-only. Turn on **Allow Creating and Appending** to let
the assistant save new notes in your default folder and append text to
existing notes. Refresh the client's tool list after changing this setting.
There are no tools to delete, move or overwrite notes.

The Mac remembers your choice and stores the token in Keychain. Turn off
the server to revoke it. Turning it on again creates a fresh token.

## Tools

- `list_notes` returns up to 100 notes with IDs, paths and links. Filter
  by folder or continue after the last ID. Use an empty folder for root.
- `search_notes` returns the first 30 title and body matches with excerpts.
- `read_note` returns Markdown by note ID.
- `backlinks` lists notes linking to the selected note.
- `create_note` saves Markdown in the configured new note folder.
- `append_to_note` adds text verbatim, including any leading line breaks.

Search and backlinks depend on locally available content. Trashed notes
are excluded. Check the note after a timeout before retrying a write.

## Shortcuts

On Mac, iPhone and iPad, use Search Notes, Get Note Text, Create Note
and Append to Note in Shortcuts without enabling MCP. For example, pass
Search Notes results to Choose from List, then Get Note Text.
