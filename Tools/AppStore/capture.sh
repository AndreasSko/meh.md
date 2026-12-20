#!/bin/zsh
# Captures the raw App Store screenshots on iPhone, iPad and Mac into raw/.
# Usage: capture.sh [iphone] [ipad] [mac]   (default: all three)
# SCREENSHOT_TEST=testSnippetScreens capture.sh  retakes only one test's shots.
# The Mac run takes over the mouse for about a minute. On iPhone and iPad the
# widget shots add widgets to the Home Screen; each run removes the app first,
# which removes them again.
set -euo pipefail
here="${0:A:h}"
cd "$here/../.."

# Only an explicitly targeted refresh may reuse previous inputs.
stage=$(mktemp -d "$here/.capture.XXXXXX")
cleanup() {
  if [[ -d "$stage/previous" && ! -e "$here/raw" ]]; then
    mv "$stage/previous" "$here/raw" || return 1
  fi
  rm -rf "$stage"
}
trap cleanup EXIT
mkdir "$stage/new"
if (( $# )) || [[ -n ${SCREENSHOT_TEST:-} ]]; then
  cp -R "$here/raw/." "$stage/new/"
fi
devices=("$@")
if (( ! $# )); then devices=(iphone ipad mac); fi
build=build/app-store-shots
scheme="meh.md iCloud Dev"
# The newest general iOS runtime, not one made for a single device
runtime=$(xcrun simctl list runtimes available \
  | grep -oE 'com\.apple\.CoreSimulator\.SimRuntime\.iOS-[0-9]+(-[0-9]+)*$' \
  | sort -V | tail -1)
typeset -A models=(iphone "iPhone 12 Pro Max" ipad "iPad Air 11-inch (M4)")

# A dedicated simulator per device, so other sessions' simulators stay untouched
simulator() {
  local name="meh shots $1 store"
  local id=$(xcrun simctl list devices available | grep "$name (" \
    | grep -o '[0-9A-F-]\{36\}' | head -1)
  if [[ -z $id ]]; then
    id=$(xcrun simctl create "$name" "${models[$1]}" "$runtime")
    xcrun simctl boot "$id"
    xcrun simctl bootstatus "$id" -b > /dev/null
    xcrun simctl spawn "$id" defaults write -g AppleLanguages -array en
    xcrun simctl spawn "$id" defaults write -g AppleLocale en_US
    xcrun simctl shutdown "$id"
  fi
  xcrun simctl boot "$id" 2> /dev/null || true
  xcrun simctl bootstatus "$id" -b > /dev/null
  xcrun simctl status_bar "$id" override --time 9:41 \
    --batteryState discharging --batteryLevel 100 --cellularBars 4 --wifiBars 3
  echo "$id"
}

run_capture() (
  local id=$1
  shift
  tests=("$@")
  if [[ -n ${SCREENSHOT_TEST:-} ]]; then
    selected=${SCREENSHOT_TEST#test}
    (( ${tests[(Ie)$selected]} )) || return 0
    tests=("$selected")
  fi
  run=$(mktemp -d "$PWD/build/app-store-shots/test.XXXXXX")
  products=build/ios/Build/Products
  destination="id=$id"
  if [[ $id == mac ]]; then
    products=build/mac/Build/Products
    destination=platform=macOS
  else
    # Pin the status bar across separate light, dark and tablet test runs.
    xcrun simctl status_bar "$id" override --time 9:41 \
      --batteryState discharging --batteryLevel 100 --cellularBars 4 --wifiBars 3
  fi
  plan=("$products"/meh.md\ iCloud\ Dev_*.xctestrun)
  # The scheme normally selects only live development tests. Replace that
  # selection on a temporary copy, alongside the original built products.
  file="$products/${run:t}.xctestrun"
  trap 'rm -f "$file"' EXIT
  python3 - "$plan[1]" "$file" "${tests[@]}" <<'PY'
import plistlib, sys
with open(sys.argv[1], 'rb') as f:
    plan = plistlib.load(f)
ui = plan["meh.mdUITests"]
ui["OnlyTestIdentifiers"] = ["ReadmeScreenshotUITests/test" + t for t in sys.argv[3:]]
env = ui["EnvironmentVariables"]
env["MEH_README_SCREENS"] = "1"
if sys.argv[3:] == ["ReadmeScreens"]:
    env.pop("MEH_STORE_DRAFT", None)
else:
    env["MEH_STORE_DRAFT"] = "1"
with open(sys.argv[2], 'wb') as f:
    plistlib.dump(plan, f)
PY
  pretty=(cat)
  if command -v xcbeautify >/dev/null; then pretty=(xcbeautify); fi
  scripts/xcodebuild.sh test-without-building -xctestrun "$file" \
    -destination "$destination" -parallel-testing-enabled NO \
    -resultBundlePath "$run/result.xcresult" 2>&1 | tee "$run/test.log" | "${pretty[@]}"
  xcrun xcresulttool export attachments --path "$run/result.xcresult" --output-path "$run/images"
  python3 - "$run/images" "$stage/new" <<'PY'
import json, pathlib, shutil, sys
source = pathlib.Path(sys.argv[1])
exported = 0
for test in json.loads((source / "manifest.json").read_text()):
    for item in test["attachments"]:
        name = item["suggestedHumanReadableName"].split("_")[0]
        if name.startswith(("iphone-", "ipad-", "mac-")) and item["exportedFileName"].endswith(".png"):
            shutil.copy(source / item["exportedFileName"], pathlib.Path(sys.argv[2]) / f"{name}.png")
            exported += 1
if not exported:
    sys.exit("No screenshots exported")
PY
)

mkdir -p "$build" "$here/raw"
build_tests() {
  scripts/xcodebuild.sh build-for-testing -project meh.md.xcodeproj -scheme "$scheme" \
    -destination "$2" -derivedDataPath "build/$1" -quiet > "$build/$1-build.log" 2>&1 \
    || { echo "See $build/$1-build.log"; exit 1; }
}
if (( ${devices[(Ie)iphone]} || ${devices[(Ie)ipad]} )); then
  build_tests ios 'generic/platform=iOS Simulator'
fi
for device in "${devices[@]}"; do
  case $device in
    mac)
      build_tests mac 'platform=macOS'
      if [[ ${SCREENSHOT_TEST:-} == testReadmeScreens ]]; then
        run_capture mac ReadmeScreens
        continue
      fi
      run_capture mac StoreContact StoreFolders StoreShopping StoreWide StoreLabs SnippetScreens
      ;;
    iphone|ipad)
      id=$(simulator "$device")
      xcrun simctl uninstall "$id" de.andreas-sk.meh-md.icloud-dev
      xcrun simctl ui "$id" appearance light
      if [[ ${SCREENSHOT_TEST:-} == testReadmeScreens ]]; then
        run_capture "$id" ReadmeScreens
        continue
      fi
      if [[ $device == iphone ]]; then
        run_capture "$id" StoreContact StoreLibrary StoreLists StoreScreens StoreLabs WidgetScreens
      else
        run_capture "$id" StoreContact StoreFolders StoreWide StoreLabs WidgetScreens
        run_capture "$id" StoreTablet
      fi
      if [[ ${SCREENSHOT_TEST:-testSnippetScreens} == testSnippetScreens ]]; then
        xcrun simctl ui "$id" appearance dark
        run_capture "$id" SnippetScreens
        xcrun simctl ui "$id" appearance light
      fi
      ;;
    *) echo "Unknown device: $device" >&2; exit 2 ;;
  esac
done
# Verify shared inputs before making any of the new files visible.
"$here/render.sh" --check-inputs "$stage/new"
mv "$here/raw" "$stage/previous"
mv "$stage/new" "$here/raw"
