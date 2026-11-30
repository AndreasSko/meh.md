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
  The release notes copy only the first paragraph, so it must be plain
  prose that makes sense on its own; a list below a lead-in is left out.
  Say what the user will notice, in words they see in the app, and name
  the platform if only one is affected. Check the result with
  `scripts/release_notes.py paragraph < body.md`.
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
  way, but without a `#alt` suffix. Then read the PR body back: every
  file must sit where its path was, not at the end. Capture again when
  the UI changes after a capture. See docs/screenshots.md for sample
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

## Working with the user

* Keep changes small. Fix a bug where it lives, and ask before you add a
  dependency or when a review finding would grow the diff a lot. For an
  unrelated bug you find on the way, offer an issue instead of fixing it
  in the same PR.
* When the user wants to discuss or asks for ideas, change nothing yet:
  no edits, no branch, no PR. Don't alter wording or a design the user
  already approved unless they ask.
* Reply in short, plain language with the answer first, and explain terms
  the user has not used; they often read on a phone. For a status
  question, say what is done, what is running and what is blocked. Say
  what you could not verify.

## Building and testing

* Markdown-only changes need no build or test run.
* Use `-derivedDataPath build/<name>`; `build/` is ignored by git. Delete
  your `build/<name>` folders when you are done. Each takes several GB,
  and a full disk has stopped all work more than once.
* Pass `-skipPackagePluginValidation` to every `xcodebuild` that builds.
  The AWS SDK generates code with a package plug-in, and xcodebuild
  refuses to run an untrusted plug-in. In Xcode, trust it once when asked.
* Pipe `xcodebuild` output through `xcbeautify` when it is installed. Keep
  the raw log with `tee` and use `set -o pipefail` so failures still show.
* Run UI tests with `build-for-testing` once, then `test-without-building
  -only-testing:<target>/<class>/<test>` for each rerun.
* UI test runs often exceed the tool timeout. Run them in the background with
  output to a log file, and tell the user how many tests passed and failed
  each time you check on the log.
* Mac UI tests take over the mouse. Ask before you run one locally;
  otherwise build the Mac target and leave the tests to CI.
* UI tests wait for a condition, never for a fixed time. A UI test added
  to a PR test plan must also go on the `Nightly` plan's skip list, or a
  unit test fails. docs/test-foundation.md explains the plans and how CI
  picks tests.

## Simulators and devices

* The simulator cannot show every bug: a hardware keyboard, pointer hover,
  ⌘-click and paste behave differently or not at all. If a bug does not
  reproduce, say so and ask the user to check on their device. Don't ship
  a guessed fix, and don't change app code to make a test pass.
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
* Before you open a PR for a code change, ask a different model for a
  review (currently GPT Sol on Codex) and fix what it finds.
* CodeRabbit doesn't review on its own; comment `@coderabbitai review`.
  Its free plan limits how often it reviews. When it reports the limit,
  wait for the time it names and ask once more; if that fails, tell the
  user. Its "review skipped" notices, summary edits and docstring
  warnings need no action.
* Force-pushing your own branch with `--force-with-lease` is fine. Every
  push restarts a long CI run, so collect review fixes, fold them into
  the right commits and push once.
* Only two checks are required to merge: "Release builds" and
  "Deterministic replica and loopback checks". When another check fails,
  first see whether the same test fails on `main` or on other recent
  PRs. If it does, say so and move on. Rerun a failed job once at most.
* When the user says to merge, use `gh pr merge --auto --merge`. The repo
  allows only merge commits, and `--admin` cannot skip the required
  checks. Auto-merge waits only for those two checks, so first make sure
  no other failing check comes from your change. Don't wait for the
  TestFlight build afterwards.
