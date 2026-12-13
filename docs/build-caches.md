# Build caches across worktrees

We work on many git worktrees at once, and every build folder used to hold
its own copy of the Swift packages: about 1 GB of source checkouts and
prebuilt libraries, plus a 3.2 GB git cache. Resolving them took about a
minute per folder. Calls without `-derivedDataPath`, such as `xcodebuild
-list`, also left a new package folder in
`~/Library/Developer/Xcode/DerivedData` for every worktree, which nothing
ever deleted. Together this filled the disk.

`scripts/xcodebuild.sh` keeps the packages in one shared folder instead. It
takes the same arguments as `xcodebuild` and adds:

* `-clonedSourcePackagesDirPath`, pointing at
  `~/Library/Caches/meh.md/SourcePackages/<key>`. The key is a hash of the
  `Package.resolved` of the project being built, so a branch with other
  package versions gets its own folder and never changes the files another
  worktree builds from. Without a `Package.resolved`, the script runs
  plain `xcodebuild`.
* `-onlyUsePackageVersionsFromResolvedFile`, so a build never rewrites the
  shared folder. To add or update a package, run plain `xcodebuild
  -resolvePackageDependencies` and commit the new `Package.resolved`.
* `-skipPackagePluginValidation`, which the AWS SDK's plug-in needs.
* `-derivedDataPath build/default` when a scheme is given without one.

Each folder has a lock file next to it. The first run for a new key takes
the lock alone while it resolves the packages, because two worktrees filling
the same new folder at once can corrupt it. Every build then shares the lock
until it ends, and each run deletes folders unused for 14 days only if it can
take their lock alone. The locks are `flock` locks, so the system drops them
when a process dies. `xcodebuild` itself never gets the lock: resolving
starts git daemons that outlive the build and would keep holding it. The
script holds it instead, passes stop signals on to `xcodebuild`, and exits
only after `xcodebuild` has.

Commands that don't load the project, such as `-version` or a test run from
an `-xctestrun` file, go straight to `xcodebuild`.

The 3.2 GB git cache in each old build folder was mostly an APFS clone of
SwiftPM's own cache in `~/Library/Caches/org.swift.swiftpm`, so `du`
overstates it. The checkouts and libraries were real copies.

## Not shared

* **Build output.** Two builds in the same derived data folder fail on a
  locked build database, so each worktree keeps its own `build/ios` and
  `build/mac`.
* **Compilation cache.** Xcode can keep compiled files in a cache that
  several build folders share (`COMPILATION_CACHE_ENABLE_CACHING` and
  `COMPILATION_CACHE_CAS_PATH`). A worktree only gets cache hits from
  another one when every worktree path is replaced by a fixed name:
  `SWIFT_ENABLE_PREFIX_MAPPING`, `SWIFT_ENABLE_PROJECT_PREFIX_MAPPING`,
  the `CLANG_` versions of both, and `SWIFT_OTHER_PREFIX_MAPPINGS` and
  `CLANG_OTHER_PREFIX_MAPPINGS` for the worktree and its build folder.
  With all of that, 98% of compile steps in a second worktree hit the
  cache, but the build still took 93 s, the same as without a cache. A
  fully cached build took 73 s, and filling the cache made the first
  build 20 s slower. Most of the time goes to planning the build and
  scanning dependencies, which the cache doesn't skip. The cache took
  3.5 GB on top of the build folders, which stay the same size. The debug
  info then holds the fixed names instead of real paths, so lldb can't
  show source or resolve breakpoints set by full path, the way Xcode sets
  them. So it stays off.
* **Xcode itself.** Builds started from the Xcode app still use
  `~/Library/Developer/Xcode/DerivedData`.
* **`swift build` and `swift test`.** SwiftPM shares its git cache already,
  but keeps checkouts in each `.build` folder.
