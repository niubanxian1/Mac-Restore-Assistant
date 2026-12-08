#!/bin/zsh
set -euo pipefail
app="${1:-/Users/Shared/MRA_CANDIDATE_V2_0_0/牛半仙Mac维修辅助工具-2.0.0.app}"
out="${2:-/Users/Shared/MRA_CANDIDATE_V2_0_0/forum_screenshots}"
# R11.31.20（A21）：透传 MRA_UI_APPEARANCE_MODE（light|dark）。
# 深/浅双套由调用方各跑一次：MRA_UI_APPEARANCE_MODE=light 与 =dark。
appearance="${MRA_UI_APPEARANCE_MODE:-}"
mode_prefix=""
if [[ -n "$appearance" ]]; then
  mode_prefix="${appearance}-"
fi
mkdir -p "$out"
root="$(mktemp -d "${TMPDIR:-/tmp}/mra-r11-shots.XXXXXX")"
trap 'rm -rf "$root"' EXIT
cat > "$root/listwin.swift" <<'SWIFT'
import CoreGraphics
import Foundation
let infos = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
for i in infos {
  let owner = i[kCGWindowOwnerName as String] as? String ?? ""
  if owner.contains("牛半仙") { print(i[kCGWindowNumber as String] ?? "") }
}
SWIFT
capture() {
  local fixture="$1" name="$2" screen="${3:-}"
  local fixture_root="$root/$fixture"
  mkdir -p "$fixture_root"
  local appearance_env=()
  if [[ -n "$appearance" ]]; then
    appearance_env=(--env "MRA_UI_APPEARANCE_MODE=$appearance")
  fi
  open -n --env MRA_UI_FIXTURE="$fixture" \
    --env MRA_UI_FIXTURE_SCREEN="$screen" \
    --env UI_ONLY_SKIP_IOKIT=1 \
    "${appearance_env[@]}" \
    --env MRA_APPLICATION_SUPPORT_ROOT="$fixture_root" "$app"
  sleep 4
  local wid
  wid="$(swift "$root/listwin.swift" 2>/dev/null | head -1)"
  if [[ -n "$wid" ]]; then
    screencapture -x -l"$wid" "$out/${mode_prefix}$name" || true
  fi
  pkill -f "$app/Contents/MacOS/DeviceCapturePrototype" 2>/dev/null || true
  sleep 1
}
capture t532-main 01-workbench-dfu-prewarm.png main
capture restore-running 02-progress-warning.png main
capture restore-running 03-deep-diagnostic-card.png deep
capture t532-main 04-cache-cleanup.png cache
