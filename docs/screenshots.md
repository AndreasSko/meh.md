# Screenshots

The README and App Store screenshots should look like a real, tidy
notebook: fictional notes, a clean status bar, and sync shown as working.
They come from the actual app, captured by a UI test, so they can be
retaken in a few minutes whenever the UI changes.

## What the screenshots show

`ReadmeScreenshotUITests` launches the app with the `readme` fixture. It
seeds a small PARA-style notebook: the "Lisbon in May" trip note with a
version history, a weekly review made from a template, and a training log
with one snippet per workout.
`testReadmeScreens` opens the library, notes, and History.
`testSnippetScreens` opens the snippet menu over the training log.
`testWidgetScreens` adds the Notes widget to the Home Screen on iPhone
and iPad, sets some of them to show one note, and opens the app once
more so the widget gets that note's text. Each screen is attached to the
test result.

To change what a screenshot shows, change the fixture in
`NotebookUITestFixture.seedReadme` or the steps in the test. Keep the
content fictional.

## Launch settings

The test sets these, and they help for any other screenshot or recording:

| Setting | Effect |
| --- | --- |
| `MEH_NOTEBOOK_PREVIEW=1` | Uses a throwaway preview notebook. |
| `MEH_NOTEBOOK_PREVIEW_RUN` | Names the run, so each run starts fresh. |
| `MEH_NOTEBOOK_TEST_FIXTURE` | Seeds sample content, such as `readme`. |
| `MEH_NOTEBOOK_PREVIEW_SYNC=1` | Syncs with an in-memory iCloud stand-in. |
| `MEH_SYNC_AUTOMATIC=0` | Skips scheduled sync after startup. |
| `-editor.mode livePreview` | Shows rendered Markdown. |
| `-AppleLanguages "(en)"` | Keeps the app in English. |

A preview notebook never talks to iCloud, so without
`MEH_NOTEBOOK_PREVIEW_SYNC` the toolbar shows sync as off. With it, the
preview syncs with an in-memory copy and shows the normal synced state.
This only works in Debug builds.

From the shell, prefix test environment variables with `TEST_RUNNER_`, and
app environment variables for `simctl launch` with `SIMCTL_CHILD_`.

## Capture

```sh
Tools/AppStore/capture.sh            # iPhone, iPad and Mac
Tools/AppStore/capture.sh iphone     # just one device
SCREENSHOT_TEST=testReadmeScreens Tools/AppStore/capture.sh  # README only
SCREENSHOT_TEST=testSnippetScreens \
  Tools/AppStore/capture.sh          # just one test
```

To refresh the Labs page on all three platforms, run
`SCREENSHOT_TEST=testStoreLabs Tools/AppStore/capture.sh`.
It captures the running timer over a talk and the results of three text
rules. The timer reading varies with capture speed. Check that the floating
timer clears the title and that the rule results fit their crops.

The README command uses the original notebook without the store flag.
The script builds meh.md iCloud Dev. The store tests enable
`MEH_STORE_DRAFT` to use the fictional notebook in `seedStoreDraft`.
They use dedicated English iPhone 12 Pro Max and iPad Air 11-inch
simulators. Each run removes the dev app first to clear old widgets.
Snippets use dark mode on both mobile devices. The shopping list also
needs a landscape iPad capture.

The Mac run takes over the mouse for a few minutes. The window is
1100 × 800 points, with an extra wider capture for the iPhone sync slide.
Run all three platforms when refreshing shared notes.

A full capture starts with an empty folder and replaces `Tools/AppStore/raw/`
only after all required inputs are present. Selecting a device or test
keeps the other captures from the previous set.
Logs and result bundles stay in `build/app-store-shots/`.

## App Store framing

`Tools/AppStore/render.sh` turns the raw screenshots into the
App Store images in `out/`. Each one gets a headline and a device frame,
with zoomed details where a feature is small on screen. Headlines and
layouts live in `shots.js`, `wide.js` and `labs.js`. Crops use raw pixels,
so check them after a UI change moves things around. The script needs
Google Chrome, which renders `template.html` headless at the exact App
Store sizes. It replaces the whole output folder only after
all three platforms render successfully.

The raw screenshots in `raw/` and the images in `out/` are both
committed. That way a headline can be changed and the set re-rendered
from any checkout, without capturing again, and a PR shows how the
images change. Both are stored in Git LFS, so a checkout needs
`git-lfs` installed to get the actual images.

To upload the images to the App Store, see [App Store page](app-store.md).
