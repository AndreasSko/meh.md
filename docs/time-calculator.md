# Time calculator

Notes often hold small time sums: a travel day, a list of tasks, the hours
worked this week. The time calculator adds them up inside the note, the way
the owner's earlier Doodleator app did, without changing the Markdown. It is
an experiment, so it is off by default and only runs in notes where it was
turned on.

## Turn it on

1. In **Settings > Labs**, turn on **Text Rules** for this device.
2. Open **Rules > + > Browse Examples** and choose **Time Calculator**.
   Tap **Save**. The rule starts in **Chosen Notes**.
3. In a note, turn on **Note Actions > Editor Display > Time Calculator**.
   This choice syncs to your other devices.

If you used the old Labs calculator, the first copy inherits your note
choices when you add it. Each inherited note follows the old calculator’s
synced setting until you explicitly turn the rule on or off for that note.
After that, the two settings are independent. Only one inherited copy
runs. Turning on another copy in **Editor Display** switches that note to
the new copy. If you delete the selected copy, other copies stay off until
you select one. Combining notebooks keeps the choices with their own notes.

On a fresh installation, use the Text Rule to see totals. The old calculator
is available only on devices where you already enabled it or where an older
app still offers the Labs switch. Deleting the rule also leaves
the original choices intact. A new copy inherits those original choices
again, even on notes where you turned off the deleted copy.

If your edited script fails, totals disappear. The old calculator might
give different results, so meh.md won’t switch back automatically. Open
the rule and paste the affected note’s text into **Try It**. The preview
starts with example text, so you may need your own text to reproduce the
error. Fix the script or use **Review Original Example** to restore the
bundled version.

## Write a sum

End a line with `=` and Live Preview shows the result after it:

```markdown
Drive to airport 50m
Security and waiting 1h 30m
Flight 2h 55m
Time zone -1h

Travel day =
```

The last line shows `Travel day = 4h 15m`.

- **What counts:** every line above, up to the previous `=` line or heading,
  and the `=` line itself, so `2h + 30m =` works on one line. Blank lines do
  not stop a sum.
- **Values:** a number followed by `d`, `h`, `m` or `s`, with or without a
  space: `45m`, `1.5h`, `1,5h`, `2 d`. Words that only start with a unit,
  like `5min` or `3 days`, are not read.
- **Plus and minus:** `+` or `-` applies to the value right after it, even
  when that value is on the next line. In `1m`, `-5m +`, `1m` the result is
  `-3m`. Parts of one time share the sign: `-1h 30m` subtracts 90 minutes.
  Operators need no spaces: `+7m-1h` subtracts the hour. A `-` inside a
  word, as in `Mon-Fri`, is not an operator.
- **Not read:** list markers (`- `, `+ `, `* `), inline code, code blocks,
  and links. `- 5m` is a list item worth plus five minutes; write `- -5m` to
  subtract inside a list.
- **Results** use the largest units first and leave out zero parts:
  `1d 2h 5m`, `-3m`, `0m`.

A line that ends in `==`, such as a `==highlight==` or a heading underline,
does not ask for a sum.

## Nothing is saved

The result is calculated each time the line is drawn. It is never written
into the note, so it cannot go out of date, and two devices never edit the
same total at the same time. The Markdown copies, backups and version
history contain `Travel day =` without the result.

## Source mode and Live Preview

Source mode shows the text as written, without results, like it shows tables
as pipes. Live Preview draws the result after the `=` on every line,
including the one being edited, so it updates while typing. The result is
drawn, not text: the caret cannot enter it, it is not part of a selection,
and VoiceOver does not read it yet.

## Markdown compatibility

A line that ends in `=` after other text has no meaning in Markdown, so the
note looks the same in any other app, just without results.

A line with only `=` also works in a calculator note, but other apps read it
as a heading underline: the whole paragraph directly above it becomes a
level-1 heading ([CommonMark setext headings][setext]). The text stays, only
its style changes. Writing a label before the `=` avoids that. meh.md shows
underline headings too, but not in a calculator note: there `=` lines stay
sums and `---` stays a rule, so neither turns the times above into a heading
that ends the sum. Use `#` headings in calculator notes.

[setext]: https://spec.commonmark.org/0.31.2/#setext-headings
