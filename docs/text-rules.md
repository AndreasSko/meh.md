# Text rules

A text rule changes how some text looks in Live Preview. The note itself
stays as you wrote it. Only the way it looks changes. For example:

| You write | Live Preview shows |
| --- | --- |
| `See you tomorrow :)` | See you tomorrow 😊 |
| `Lisbon trip 2026-12-24` | Lisbon trip 2026-12-24 *in 25 days* |
| `Run 5 mi` | Run 5 mi *≈ 8 km* |
| `Flight 2h 55m`<br>`Taxi 25m`<br>`Travel day =` | Flight 2h 55m<br>Taxi 25m<br>Travel day = *3h 20m* |

Text in italics here is added by the rule, and shows in grey.

A rule that only turns some text into a link needs no code. Everything
else is a short script in JavaScript. You can write your own, or start
from one of the [example scripts](#example-scripts). Text rules are still
an experiment, so you find them in Labs, and they are off until you turn
them on.

## Getting started

1. Go to **Settings › Labs › Text Rules** and turn it on. This is a
   setting for each device.
2. Under **Rules**, tap **+** to add a rule:
   - **Browse Examples…** lets you try a script and add your own copy.
   - **New Link Rule…** asks for the text to look for and the link to
     open. The text can be plain text or a regular expression. You don't
     need to write code.
   - **New Script…** opens an empty editor for a script. Paste in an
     example script, or tap **a template** to start from a small one. The
     lines are numbered on the left. If the script has a mistake, the error
     tells you the line. Tap the error to jump there.
3. Choose where the rule runs. Most rules start in **All Notes**. To turn
   it off in one note, open the note and use **… › Editor Display**. If
   you set the rule to **Chosen Notes** instead, it is off everywhere
   until you turn it on in a note the same way.

Your rules belong to the notebook, so they sync to all your devices like
other notebook settings. The Labs switch does not sync: turn it on on
each device where you want rules to run.

Tap a rule in the list to open its settings. There you can turn it on or
off, choose where it runs, change its options, and see which places its
links may open. The **Try It** box shows what the rule does to some sample
text. If two
rules mark the same text, the rule higher in the list wins. Drag the rules
to change their order.

To change a script you got from somewhere else, like a chat with an AI,
copy the new version, tap **Edit Script** and tap **Paste** below the
script. It replaces the whole script, and the status and Try It update
right away. For a few seconds, **Undo** next to the status brings the
old script back. Nothing is saved until you tap **Save**. When a script shows
an error, **Copy Error** copies the error together with the script and
the Try It text, so you can send it back to get a fix.

### Example scripts

Select **Browse Examples** to try the JavaScript included with the app.
Choose an example to open it in the script editor. Try it, edit it if you
like, then tap **Save** to add your copy. Open the saved rule to change its
settings or choose which notes it runs in. No download is needed.

- [Time Calculator](text-rules/time-sums.js) adds up durations like
  `1h 30m` and shows the total after `=`. It starts in **Chosen Notes**.
  See [Time calculator](time-calculator.md) for examples.
- [Bible References](text-rules/bible-references.js) turns English and
  German references like `Romans 8:28` or `Joh 3,16` into links to
  JW Library or jw.org.
- [Issue Links](text-rules/issue-links.js) links numbers like `#42` to an
  issue tracker. Edit the example URL in both places before saving.

If an app update includes a newer example, open your rule and choose
**Review Update**. Nothing changes until you choose to update. If you
edited the script, you can add the new version as a separate disabled rule
or confirm that you want to replace your edits. The check covers the copy
on this device. Sync your changes from other devices before updating.
Concurrent offline edits can still compete with the update during sync.
If a saved draft differs from the bundled script at the same version,
**Review Original Example** lets you recover the bundled copy.

## What a rule can do

A rule never changes the note. Copying, exporting, search, sync and
version history all see the plain Markdown text. Source mode always shows
the note without rules.

A rule can do five things with text:

- **Link** makes text a link. Tapping it opens the link. The paragraph you
  are editing is the exception: there a tap places the cursor, so you can
  still edit the text. On the Mac, Command-click opens the link there too.
- **Style** shows text like Markdown would: `strong` (bold), `emphasis`
  (italic), `strike`, `code` or `highlight`. There is also `muted`, a
  softer grey, for text that matters less, like a generated result.
- **Insert** shows extra text that isn't in the note, like the total of a
  time sum. You can't select it, and the cursor moves past it.
- **Hide** hides text, the way Live Preview hides the `**` around bold
  text. In the paragraph you are editing, the text shows again.
- **Replace** shows other text in place of some text, like 😊 for `:)`.
  In the paragraph you are editing, you see the text as written again.

Rules leave Markdown links and code alone.

## Writing a script

A script calls `rule()` once. This one turns ticket numbers like
`ABC-123` into links:

```js
rule({
  api: 1,
  name: "Ticket Links",
  description: "Links ticket numbers like ABC-123 to the tracker.",
  linksTo: ["https://tracker.example.com/"],
  block(block) {
    const decorations = [];
    for (const match of block.text.matchAll(/\b[A-Z]+-\d+\b/g)) {
      decorations.push({
        kind: "link",
        start: match.index,
        end: match.index + match[0].length,
        url: "https://tracker.example.com/browse/" + match[0],
      });
    }
    return { decorations };
  },
});
```

The editor splits the note into blocks: each paragraph, heading, list item
and quote is one block. It calls `block` once for each of them and shows
what comes back. Code blocks and front matter never reach a rule.

### Settings

The app reads everything in `rule({ … })` except `block` without running
the script. So these settings must be plain values, not code.

- `api`: the version of the rule API. Use `2` for tables or
  `underlineHeadings`, otherwise `1` is enough. If a script asks for a
  newer version than the app knows, the rule doesn't run. Older apps may
  report an unknown setting such as `underlineHeadings`. Update meh.md to
  run the rule.
- `name` (required): the name shown in Settings and in Editor Display.
- `description`: a sentence shown on the rule's page.
- `example`: some sample text the rule does something with. The **Try It**
  box starts with it.
- `linksTo`: the places links may open, like
  `"https://tracker.example.com/"` or `"tel:"`. A link to any other place
  is left out. Upper and lower case don't matter in the scheme and host,
  but the rest of the path must match exactly, and it can't contain `.`
  or `..` parts. `javascript:`, `data:` and `file:` are not allowed.
- `input`: how the text looks to the script. With `"plain"` (the default),
  Markdown markers, code and links are replaced with the character U+FFFC,
  so your patterns don't have to deal with Markdown. With `"markdown"`,
  the script gets the text as written. Positions are the same either way.
- `blocks`: the kinds of blocks the rule wants: `"paragraph"`,
  `"heading"`, `"listItem"` and `"quote"` by default. Include `"table"` to
  read tables too. A rule cannot decorate table cells.
- `underlineHeadings`: set to `false` to keep lines like `=` from turning
  the preceding paragraph into a heading while this rule is active.
- `trigger`: a regular expression, like `"\\d"`. The script only sees
  blocks that contain a match. This saves work in long notes. A rule with
  `start` can't use it.
- `uses`: extra information the script needs in `context`: `"today"`,
  `"locale"` or `"title"`.
- `options`: settings people can change on the rule's page. See
  [Options](#options).
- `start`: the starting state. If a rule has it, each block passes its
  `state` on to the next block. See [State](#state).

### What `block` gets

The editor calls `block(block, state, context)` with:

- `block.text`: the text of the block. Positions count UTF-16 code units
  in this text, the same as JavaScript string indexes.
- `block.kind`: `paragraph`, `heading`, `listItem`, `quote` or `table`.
- `block.level`: how deep a list item is, or a heading's level.
- `block.lines`: each line of the block as `{ start, text }`, where
  `start` is its position in `block.text`.
- `state`: the state the block before returned, for rules with `start`.
- `context.options`: the values of the rule's options. Options nobody
  changed have their default.
- `context.today` (like `"2026-11-26"`), `context.locale` (like
  `"de-DE"`) and `context.note.title`, if the rule asks for them in
  `uses`.

`block` returns `{ decorations, state }`. You can leave out either one.

### Decorations

```js
{ kind: "link", start, end, url, label }
{ kind: "style", start, end, style }
{ kind: "insert", at, text, side, style, label }   // side: "after" or "before"
{ kind: "hide", start, end }
{ kind: "replace", start, end, text, style, label }
```

`label` is a short description of a link or insert, like "ABC-123". The
Mac shows it in the link's menu.

An `insert` shows a short piece of text on one line. `side` only matters
at the edge of a line. With `"after"`, text at the end of a line shows
after the last character. With `"before"`, text at the start of a line
shows before the first character.

A `replace` also takes a short text on one line. Without a `style`, it
looks like the text around it. This rule shows smileys and arrows as
symbols:

```js
rule({
  api: 1,
  name: "Pretty Symbols",
  example: "Call Anna -> book the room :)",
  block(block) {
    const symbols = {
      "->": "→", "<-": "←", ":)": "😊", ":D": "😄", "<3": "❤️",
    };
    const decorations = [];
    for (const match of block.text.matchAll(/->|<-|:\)|:D|<3/g)) {
      decorations.push({
        kind: "replace",
        start: match.index,
        end: match.index + match[0].length,
        text: symbols[match[0]],
      });
    }
    return { decorations };
  },
});
```

A decoration can't start or end in the middle of a character, like an
emoji. If a decoration isn't valid, the app leaves it out and says why on
the rule's page.

### Options

Options let people change how a rule behaves without editing the script:

```js
options: {
  tracker: { title: "Tracker", type: "choice",
             choices: { jira: "Jira", github: "GitHub" }, default: "jira" },
  closed: { title: "Show Closed Tickets", type: "toggle", default: true },
  project: { title: "Project", type: "text", default: "ABC" },
},
```

The rule's page shows a control for each option. The script reads the
chosen value from `context.options`, like `context.options.tracker`. If
you change the script and a saved value no longer fits, for example
because you removed a choice, the option goes back to its default.

### State

Normally each block stands on its own. A rule with `start` reads the note
from top to bottom instead, and each block can pass information to the
next one. `time-sums.js` uses this to keep a running total:

```js
start: { total: 0, sign: 0 },
block(block, state) {
  if (block.kind === "heading") return { state: { total: 0, sign: 0 } };
  // … add up the block's times, insert sums after `=` …
  return { decorations, state: { total, sign } };
},
```

State must be plain data, like numbers, text and lists, and can be at
most 16 KB.

### Limits

A rule only sees the block it is given. It can't use the network, files,
timers or random numbers. `Date` and `Math.random` don't exist; use
`context.today` for the date. Built-in objects like `Array.prototype` are
frozen once the script has loaded.

The editor reuses a block's result until its text changes. So a rule must
always give the same result for the same block. Anything that should carry
over from one block to the next belongs in `state`, never in a variable
outside `block`. The app can't check this for you.

A rule may use 250 ms of processor time per block. If it takes longer,
throws an error or never finishes, it stops and shows nothing. Its page
then says what went wrong, below **Try It**. A rule that stops responding
pauses and retries automatically. After repeated timeouts, open the note’s
menu and choose the paused rule to see details or retry sooner.

## How the editor runs rules

- **Reading a script.** `TextRuleCompiler.js` reads the script with
  [acorn](https://github.com/acornjs/acorn), which is bundled in the app.
  It takes the settings from the `rule({ … })` call without running any
  code. It also adds a time check to the start of every loop and
  function. Once a call has used up its time, each check throws an error,
  so even an endless loop stops. JavaScriptCore has no public way to stop
  a running script, so this way doesn't need one. The checks don't add
  lines, so errors still point to the right line.
- **Running.** Each rule has its own JavaScriptCore context and its own
  queue. `TextRuleRuntime.js` sets up the limits above before the script
  runs. Rules never run on the main thread, so typing never waits for
  them. A time check can't stop a single long built-in call, like a
  regular expression that backtracks for a very long time. After 5 seconds
  the editor retires the runtime and retries after 10 seconds, then
  1, 5, 30 and 60 minutes. If two calls still haven't returned, retries
  wait for one to finish or for the next app launch.
- **Blocks.** `MarkdownTextRuleBlocks` splits the note into blocks, using
  the parse the editor already has. For `"plain"` input, it also masks
  the Markdown markers.
- **Results.** `MarkdownTextRuleSession` stores each block's result by its
  text. For rules with state, it also uses the incoming state. After an
  edit, only the changed blocks run again. A rule with state runs from
  the first changed block and stops once a block's state is the same as
  in the last run. The edited block loses its results right away and gets
  them back once the rule has run, so a link never points at old text.
  The blocks below keep their last results in the meantime, so totals
  don't flicker.
- **Showing.** The results become part of the editor's normal display.
  Links and fonts are layout attributes, colors are rendering attributes,
  hidden text uses Live Preview's hidden markers, and inserts are drawn
  in each layout fragment, like time calculator results. To make room for
  an insert inside a line, the editor adds kerning to the character
  before it, or a wider indent at the start of a line.
- **Storage.** Rules are stored in the notebook catalog as flat registers,
  `textRule.<rule>.<field>` and `textRuleNote.<rule>.<note>`. Changes from
  two devices then merge field by field. A `textRuleNote` value is `true`
  or `false` for a note where someone turned the rule on or off. Other
  notes follow the rule's **Runs In** setting. If this version of the app can't
  read a value, it leaves that rule out, and the rest of the catalog still
  works. Link rules are stored as data and turned into a script when they
  run.

## App Review

Rules are code that runs inside the app, so they have to follow App Review
Guidelines [2.5.2 and 4.7][guidelines]:

- The app never downloads code, from us or from anyone else, and it comes
  without rules. Every rule is written or pasted in by the person using
  it. Like their notes, a person's rules only sync between their own
  devices, and no rule runs until they turn on Labs.
- A script only sees the text of the note it runs in. It can't reach
  native APIs, the network, files, other notes or other apps.
- A rule can't open anything by itself. A link only opens when someone
  taps it, and only to a place listed in the rule's `linksTo`, which the
  rule's page shows.

[guidelines]: https://developer.apple.com/app-store/review/guidelines/
