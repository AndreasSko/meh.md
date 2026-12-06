#!/bin/bash
# Fails when an app binary weak-imports Foundation's `Date` `<=` or `>=`.
# Early macOS 27.2 betas don't export them although they pass the
# back-deployment check, so the call crashes. meh.md/DateOrder.swift
# replaces them; this catches a module that compares dates without it.
set -euo pipefail

status=0
for app in "$@"; do
  binaries=()
  while IFS= read -r binary; do
    if file -b "$binary" | grep -q Mach-O; then binaries+=("$binary"); fi
  done < <(find "$app" -type f -perm -u+x)
  if ((${#binaries[@]} == 0)); then
    echo "error: no executables found in $app" >&2
    exit 1
  fi
  for binary in "${binaries[@]}"; do
    imports=$(dyld_info -imports "$binary")
    found=$(grep 'weak-import' <<<"$imports" \
      | grep -E '_\$s10Foundation4DateV2(le|ge)oiySbAC_ACtFZ' || true)
    if [[ -n "$found" ]]; then
      echo "error: $binary weak-imports Foundation's Date <= or >=:" >&2
      awk '{print $2}' <<<"$found" | xcrun swift-demangle | sed 's/^/  /' >&2
      status=1
    fi
  done
done
exit "$status"
