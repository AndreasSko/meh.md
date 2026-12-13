#!/bin/bash
# Runs xcodebuild with Swift packages kept in one folder that all worktrees
# share, so each build folder no longer downloads and keeps its own copy.
# See docs/build-caches.md.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
cache=$HOME/Library/Caches/meh.md/SourcePackages

location=()
scheme=()
derived=
resolved=
extra=()
previous=
for arg in "$@"; do
  case $arg in
    -version | -showsdks | -exportArchive | -xctestrun | -help | -usage | \
      -create-xcframework | -downloadPlatform | -runFirstLaunch)
      exec xcodebuild "$@" ;;
  esac
  case $previous in
    -workspace)
      location=(-workspace "$arg")
      resolved=$arg/xcshareddata/swiftpm/Package.resolved ;;
    -project)
      location=(-project "$arg")
      resolved=$arg/project.xcworkspace/xcshareddata/swiftpm/Package.resolved ;;
    -scheme) scheme=(-scheme "$arg") ;;
    -derivedDataPath) derived=$arg ;;
  esac
  previous=$arg
done
if [[ -z $resolved ]]; then
  # Without -project, xcodebuild opens the only project in the current
  # folder, or else its Swift package.
  shopt -s nullglob
  projects=(*.xcodeproj)
  if [[ ${#projects[@]} == 1 ]]; then
    resolved=${projects[0]}/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
  else
    resolved=Package.resolved
  fi
fi
# Without pinned versions, Xcode would pick versions and could change a
# shared folder under another build.
[[ -f $resolved ]] || exec xcodebuild "$@"

for flag in -skipPackagePluginValidation -onlyUsePackageVersionsFromResolvedFile; do
  [[ " $* " == *" $flag "* ]] || extra+=("$flag")
done
if [[ -z $derived && ${#scheme[@]} != 0 ]]; then
  # Without it, Xcode builds into a new folder under
  # ~/Library/Developer/Xcode/DerivedData for every worktree.
  derived=$root/build/default
  extra+=(-derivedDataPath "$derived")
fi
resolve=(${location[@]+"${location[@]}"})
[[ -n $derived ]] && resolve+=(${scheme[@]+"${scheme[@]}"} -derivedDataPath "$derived")

# One folder per set of package versions, so a branch with other versions
# never rewrites the checkouts another worktree builds from.
key=$(shasum -a 256 "$resolved" | cut -c1-12)
packages=$cache/$key

# File locks that the system drops when the holder exits. Resolving and
# pruning take the lock alone; each build shares it until it ends.
lock() {
  python3 -c 'import fcntl, sys; fcntl.flock(9, getattr(fcntl, sys.argv[1]))' "$1"
}

# xcodebuild must not inherit the lock: the git daemons it starts outlive it
# and would hold the lock for hours. So this script holds it, and passes on
# signals, until xcodebuild ends.
run() {
  local child= status=0 stop=
  trap 'stop=1; [[ -z $child ]] || kill -TERM "$child" 2>/dev/null' HUP INT TERM
  "$@" 9>&- <&0 &
  child=$!
  [[ -z $stop ]] || kill -TERM "$child" 2>/dev/null
  wait "$child" || status=$?
  while kill -0 "$child" 2>/dev/null; do
    wait "$child" || status=$?
  done
  trap - HUP INT TERM
  return "$status"
}
mkdir -p "$cache"
exec 9>>"$packages.lock"
while true; do
  if [[ ! -e $packages/.resolved ]]; then
    lock LOCK_EX
    if [[ ! -e $packages/.resolved ]]; then
      echo "Resolving Swift packages into $packages" >&2
      run xcodebuild -resolvePackageDependencies ${resolve[@]+"${resolve[@]}"} \
        -clonedSourcePackagesDirPath "$packages" \
        -onlyUsePackageVersionsFromResolvedFile >&2
      touch "$packages/.resolved"
    fi
  fi
  lock LOCK_SH
  # Pruning may have removed the folder before the lock was taken.
  [[ -e $packages/.resolved ]] && break
done
touch "$packages"

# Remove folders no build has used for 14 days, skipping any in use.
python3 - "$cache" "$key" <<'PY'
import fcntl, os, shutil, sys, time

cache, key = sys.argv[1:]
def stale(path):
    try:
        return time.time() - os.path.getmtime(path) > 14 * 86400
    except FileNotFoundError:
        return False

for name in os.listdir(cache):
    path = os.path.join(cache, name)
    if name == key or not os.path.isdir(path) or not stale(path):
        continue
    with open(path + ".lock", "a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            continue
        # Another wrapper may have removed or used it before the lock.
        if stale(path):
            shutil.rmtree(path, ignore_errors=True)
PY

run xcodebuild "$@" -clonedSourcePackagesDirPath "$packages" \
  ${extra[@]+"${extra[@]}"}
