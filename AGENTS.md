# AGENTS.md

Just a few things to note:

* When wirting markdown files in this repo, ensure Markdown text is limited to
  79 chars per line. Line-wrap otherwise
* If DeviceHub automation times out, quit it and launch its binary directly:
  From `/Applications/Xcode.app/Contents/Applications/DeviceHub.app`, run
  `Contents/MacOS/DeviceHub`.
* Don't change the app version in PRs; CI sets it. docs/releasing.md
  covers versions, beta builds and App Store releases. Promote a build to
  beta or publish a release only when the user asks. For an App Store
  release, follow `.agents/skills/app-store-release/SKILL.md`.
* Ensure the start of the PR description is easy to understand for an end-user.
  It should use easy english that explains if the change uses a new feature,
  fixes a bug, etc. Its first paragraph is added to the draft release notes
  for the App Store. In a later section you can go into more technical
  details. But always make sure it still easy to understand and to quickly
  skim over. Simple, concise language is the goal.
* Label PRs that users won't notice (CI, tests, docs, refactors) with
  `no-release-note`.
* For visible UI changes, include concise before/after screenshots in the PR.
  Default to iPhone; add other platforms only for meaningful differences.
  Use matching content and state, fictional data, and actual app captures.
  Focus on the main changes; state when a before capture is unavailable.
  Upload screenshots as PR attachments; do not commit them to the repository.
  Use `gh pr edit <number> --body-file <body.md> --attach <image.png>`;
  repeat `--attach` for more files. Matching local Markdown image paths in
  the body are replaced with uploaded GitHub URLs. Videos attach the same
  way, but without a `#alt` suffix. See docs/screenshots.md for sample
  content and launch settings.
* After adding or updating a Swift package, run
  `python3 scripts/generate_licenses.py` and commit the updated
  `meh.md/OpenSourceLicenses.json`. Settings shows it as Open Source
  Licenses, and `OpenSourceLicensesTests` fails until it matches
  `Package.resolved`.
* The App Store page, text and screenshots, lives in `Tools/AppStore/`.
  See docs/app-store.md to change or publish it. Run `publish.sh` without
  `--confirm` first, and with it only when the user asks.
* The goal of this app is to be minimalistic, easy-to-use and feeling like
  a proper, native iOS app. Keep that in mind when proposing UI changes.
  Consider Apple’s Human Interface Guidelines for UI design:
  https://developer.apple.com/design/human-interface-guidelines
* When building on a local machine for testing, ALWAYS use the iCloud Dev
  Build, unless the user explicitly asks otherwise.

## Building and testing

* Markdown-only changes need no build or test run.
* Run `scripts/xcodebuild.sh` instead of `xcodebuild`; it takes the same
  arguments. It shares Swift packages between worktrees
  (docs/build-caches.md) and adds `-skipPackagePluginValidation`, which
  the AWS SDK's package plug-in needs. In Xcode, trust the plug-in once.
* Build into `-derivedDataPath build/ios` or `build/mac`. Add another
  folder under `build/` only for a second build of the same platform that
  must exist at the same time. Each folder costs a few GB.
* To add or update a Swift package, run plain `xcodebuild
  -resolvePackageDependencies`; the script only uses the versions in
  `Package.resolved`.
* Pipe `xcodebuild` output through `xcbeautify` when it is installed. Keep
  the raw log with `tee` and use `set -o pipefail` so failures still show.
* Run UI tests with `build-for-testing` once, then `test-without-building
  -only-testing:<target>/<class>/<test>` for each rerun.
* A new or changed iOS UI test must also pass with the app slowed down, as
  CI runners are much slower than a local Mac. Keep `scripts/sim.py slow
  iphone` (or `ipad`) running in the background during the test run. Wait
  for what the test checks, such as a value or an element, never for a
  fixed time.
* UI test runs often exceed the tool timeout. Run them in the background with
  output to a log file, and tell the user how many tests passed and failed
  each time you check on the log.

## Simulators and devices

* Get a simulator with `scripts/sim.py create iphone` (or `ipad`). It prints
  the UDID of a booted simulator that belongs to this worktree.
* Run `scripts/sim.py cleanup` when you are done with a simulator. It also
  deletes simulators left behind by worktrees that no longer exist.
* Never shut down, erase, or delete simulators you didn't create, and never
  restart DeviceHub while other sessions may be running tests.
* Install on a real iPhone or iPad with `scripts/install_device.sh [name]`.
  Use `--production` only when the user explicitly asks for it: it replaces
  the TestFlight app and works on their real iCloud notes.

## Pull requests

* A PR is done when it is ready to merge: tests pass, a screen recording
  shows the touched parts still work, CodeRabbit reviewed it, and you
  followed up on its comments. Merge only when the user asks.
* CodeRabbit doesn't review on its own; comment `@coderabbitai review`.
* Force-pushing your own branch with `--force-with-lease` is fine.
