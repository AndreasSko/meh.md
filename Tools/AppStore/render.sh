#!/bin/zsh -f
set -euo pipefail
cd "${0:A:h}"
chrome="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
raw=raw
if [[ ${1:-} == --check-inputs ]]; then raw=${2:?Missing input directory}; fi
profile=$(mktemp -d)
stage=$(mktemp -d "$PWD/.render.XXXXXX")
cleanup() {
  if [[ -d "$stage/previous" && ! -e out ]]; then
    mv "$stage/previous" out || return 1
  fi
  rm -rf "$profile" "$stage"
}
trap cleanup EXIT
typeset -A sizes=(iphone 1320,2868 ipad 2048,2732 mac 2880,1800)
for platform in iphone ipad mac; do
  out=$stage/new/$platform
  mkdir -p "$out"
  size=$sizes[$platform]
  slides=(note sync merge recents history snippets widgets)
  if [[ $platform == mac ]]; then slides[-1]=(); fi
  slides+=(labs)
  for ((i=1; i<=${#slides}; i++)); do
    name=$slides[$i]
    case $name in
      note) images=($platform-intro) ;;
      sync)
        case $platform in
          mac) images=(mac-contact-narrow iphone-contact) ;;
          ipad) images=(ipad-contact iphone-contact) ;;
          iphone) images=(iphone-contact mac-contact) ;;
        esac ;;
      merge)
        images=(iphone-milk iphone-oats iphone-merged)
        if [[ $platform == mac ]]; then images+=(mac-shopping); else images+=(ipad-milk); fi ;;
      recents) images=($platform-files) ;;
      history) images=($platform-versions) ;;
      snippets) images=($platform-snippets $platform-inserted) ;;
      labs) images=($platform-speaker $platform-rules) ;;
      widgets) images=($platform-widgets) ;;
    esac
    for img in "${images[@]}"; do
      [[ -s "$raw/$img.png" ]] || { echo "Missing capture: $img" >&2; exit 1; }
    done
    if [[ ${1:-} == --check-inputs ]]; then continue; fi
    "$chrome" --headless=new --user-data-dir="$profile" --disable-gpu \
      --hide-scrollbars --force-device-scale-factor=1 --window-size=$size \
      --virtual-time-budget=2000 --allow-file-access-from-files \
      --screenshot="$out/$i-$name.png" \
      "file://$PWD/template.html?device=$platform&name=$name"
    [[ -s "$out/$i-$name.png" ]] || exit 1
  done
done
if [[ ${1:-} == --check-inputs ]]; then exit 0; fi
# Replace the entire gallery only after every platform has rendered.
if [[ -d out ]]; then mv out "$stage/previous"; fi
mv "$stage/new" out
