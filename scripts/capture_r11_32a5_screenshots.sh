#!/bin/zsh
# R11.32A5 双主题窄窗离屏截图验收 harness（主代理 Wave 2 专用）。
#
# 用法：
#   scripts/capture_r11_32a5_screenshots.sh <app-path> <out-dir> [light|dark|both]
#
# 要求：
#   - 920x680 窗口、130% 缩放（MRA_UI_PORT_DEVICE_ZOOM=extraLarge）；
#   - 明/暗双主题；
#   - 五处（左栏/主页英雄卡/快捷卡/恢复详情/深度诊断）× 五态
#     （普通480M/已验证机型当前480M/实测10G/未知/A-B并行）；
#   - 每张图必须为非空白且尺寸 >= 920x680；同态明暗图 md5 不同；
#   - 全程夹具模式，0 真实设备/0 真实 IOKit 查询（UI_ONLY_SKIP_IOKIT=1）。
set -euo pipefail

app="${1:-}"
out="${2:-}"
themes_arg="${3:-both}"

if [[ -z "$app" || ! -d "$app" ]]; then
  print -u2 "usage: $0 <app-path> <out-dir> [light|dark|both]"
  exit 2
fi
if [[ -z "$out" ]]; then
  print -u2 "usage: $0 <app-path> <out-dir> [light|dark|both]"
  exit 2
fi

case "$themes_arg" in
  both) themes=(light dark) ;;
  light|dark) themes=("$themes_arg") ;;
  *) print -u2 "invalid theme: $themes_arg"; exit 2 ;;
esac

mkdir -p "$out"
root="$(mktemp -d "/private/tmp/mra-a5-shots.XXXXXX")"
trap 'rm -rf "$root"' EXIT

# 920x680 窄窗：临时把 App 的窗口 frame 偏好写成目标尺寸，结束后原样恢复
# （仅截图夹具使用；生产与用户真实偏好不受影响）。
prefs_domain="com.mra.devicecontrol.prototype"
prefs_key="NSWindow Frame main"
original_frame="$(/usr/bin/defaults read "$prefs_domain" "$prefs_key" 2>/dev/null || true)"
restore_window_prefs() {
  if [[ -n "$original_frame" ]]; then
    /usr/bin/defaults write "$prefs_domain" "$prefs_key" "$original_frame" >/dev/null 2>&1 || true
  fi
}
trap 'restore_window_prefs; rm -rf "$root"' EXIT
set_window_frame() {
  /usr/bin/defaults write "$prefs_domain" "$prefs_key" \
    "80 80 920 712 0 0 2056 1290 " >/dev/null 2>&1 || true
}

md5_bin="/sbin/md5"
[[ -x "$md5_bin" ]] || md5_bin="/usr/bin/md5"

# 预编译窗口 ID 查询器，避免每张图都启动 swift 解释器。
cat > "$root/listwin.swift" <<'SWIFT'
import CoreGraphics
import Foundation
let infos = CGWindowListCopyWindowInfo(
  [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
) as? [[String: Any]] ?? []
for i in infos {
  let owner = i[kCGWindowOwnerName as String] as? String ?? ""
  if owner.contains("牛半仙") {
    let wid = i[kCGWindowNumber as String] ?? ""
    let h = i[kCGWindowBounds as String] as? [String: Any] ?? [:]
    print("\(wid) \(h["Width"] ?? 0) \(h["Height"] ?? 0)")
  }
}
SWIFT
xcrun swiftc -O "$root/listwin.swift" -o "$root/listwin" >/dev/null 2>&1 \
  || { print -u2 "failed to build window lister"; exit 1; }

log="$out/capture.log"
: > "$log"
index="$out/screenshot-index.md"
echo "# R11.32A5 窄窗双主题截图索引（920x680 · 130% 缩放）" > "$index"
echo "" >> "$index"
echo "| 文件 | 位置 | 状态 | 主题 | fixture | speed | dual |" >> "$index"
echo "|---|---|---|---|---|---|---|" >> "$index"

failures=0
last_theme=""

# capture <theme> <place> <state> <fixture> <screen> <usb-state> <dual-state> [extra-args...]
capture() {
  local theme="$1" place="$2" state="$3" fixture="$4" screen="${5:-}" \
        usb="${6:-none}" dual="${7:-none}" metro="${8:-none}" \
        cleanupfixture="${9:-none}" bannerfixture="${10:-none}"
  local support
  support="$(mktemp -d "$root/support.XXXXXX")"
  local name="${theme}-${place}-${state}.png"

  print -r -- "=== capture $name fixture=$fixture screen=$screen usb=$usb dual=$dual" >> "$log"

  local -a env_args
  env_args=(
    --env "MRA_UI_FIXTURE=$fixture"
    --env "MRA_UI_FIXTURE_SCREEN=$screen"
    --env "MRA_UI_WINDOW_SIZE=920x680"
    --env "MRA_UI_PORT_DEVICE_ZOOM=extraLarge"
    --env "MRA_UI_APPEARANCE_MODE=$theme"
    --env "MRA_UI_SILENT_CAPTURE=1"
    --env "UI_ONLY_SKIP_IOKIT=1"
    --env "MRA_APPLICATION_SUPPORT_ROOT=$support"
  )
  if [[ "$usb" != "none" ]]; then
    env_args+=(--env "MRA_UI_USB_LINK_SPEED_FIXTURE=$usb")
  fi
  if [[ "$dual" != "none" ]]; then
    env_args+=(--env "MRA_UI_USB_DUAL_HINT_FIXTURE=$dual")
  fi
  if [[ "$metro" != "none" ]]; then
    env_args+=(--env "MRA_UI_DFU_METRONOME_FIXTURE=$metro")
  fi
  if [[ "$cleanupfixture" != "none" ]]; then
    env_args+=(--env "MRA_UI_CLEANUP_TRANSPARENCY_FIXTURE=$cleanupfixture")
  fi
  if [[ "$bannerfixture" != "none" ]]; then
    env_args+=(--env "MRA_UI_PREWARM_BANNER_FIXTURE=$bannerfixture")
  fi

  set_window_frame
  /usr/bin/open -n "${env_args[@]}" "$app" >> "$log" 2>&1 || true

  local wid="" dims="" i
  for i in {1..20}; do
    /bin/sleep 0.5
    local line
    line="$("$root/listwin" 2>/dev/null | /usr/bin/head -1 || true)"
    if [[ -n "$line" ]]; then
      wid="${line%% *}"
      dims="${line#* }"
      break
    fi
  done
  # App 窗口 frame 由 SwiftUI 恢复/夹具强制尺寸，二者有先后；等尺寸稳定到
  # 920x680 档再截图（最多 8s），避免拿到恢复前的旧 frame。
  if [[ -n "$wid" ]]; then
    for i in {1..16}; do
      local w="${dims%% *}" h="${dims##* }"
      if [[ "${w%%.*}" -ge 900 && "${w%%.*}" -le 960 \
            && "${h%%.*}" -ge 680 && "${h%%.*}" -le 760 ]]; then
        break
      fi
      /bin/sleep 0.5
      local line2
      line2="$("$root/listwin" 2>/dev/null | /usr/bin/head -1 || true)"
      if [[ -n "$line2" ]]; then
        wid="${line2%% *}"
        dims="${line2#* }"
      fi
    done
  fi

  if [[ -z "$wid" ]]; then
    print -r -- "MISSING_WINDOW $name" | tee -a "$log" >&2
    failures=$((failures + 1))
  else
    /bin/sleep 2.0
    /usr/sbin/screencapture -x -l"$wid" "$out/$name" >> "$log" 2>&1 || true
    if [[ -s "$out/$name" ]]; then
      local px
      px="$(/usr/bin/sips -g pixelWidth -g pixelHeight "$out/$name" 2>/dev/null \
        | /usr/bin/awk '/pixelWidth/{w=$2} /pixelHeight/{h=$2} END{print w"x"h}')"
      local bytes
      bytes="$(/usr/bin/stat -f '%z' "$out/$name")"
      print -r -- "SHOT $name window=${dims} pixels=$px bytes=$bytes" | tee -a "$log"
      local win_w="${dims%% *}" win_h="${dims##* }"
      if [[ "${win_w%%.*}" -lt 900 || "${win_w%%.*}" -gt 960 \
            || "${win_h%%.*}" -lt 680 || "${win_h%%.*}" -gt 760 ]]; then
        print -r -- "WINDOW_SIZE_DRIFT $name ${dims}（期望 920x680 内容窗）" \
          | tee -a "$log" >&2
        failures=$((failures + 1))
      fi
      echo "| $name | $place | $state | $theme | $fixture | $usb | $dual |" >> "$index"
      if [[ "$bytes" -lt 20000 ]]; then
        print -r -- "BLANK_SUSPECT $name bytes=$bytes" | tee -a "$log" >&2
        failures=$((failures + 1))
      fi
    else
      print -r -- "CAPTURE_FAILED $name" | tee -a "$log" >&2
      failures=$((failures + 1))
    fi
  fi

  /usr/bin/pkill -f "$app/Contents/MacOS/DeviceCapturePrototype" 2>/dev/null || true
  /bin/sleep 0.8
  /bin/rm -rf "$support"
  last_theme="$theme"
}

# 五处 × 五态。fixture 选择遵循「该状态下进入哪个页面/是否有活动任务」。
for theme in "${themes[@]}"; do
  # 左栏接口行
  capture "$theme" "rail" "normal480" "restore-running" "main" "normal480" "none"
  capture "$theme" "rail" "verified480" "t532-main" "main" "verified480" "none"
  capture "$theme" "rail" "high10g" "restore-running" "main" "high10g" "none"
  capture "$theme" "rail" "unknown" "t532-main" "main" "unknown" "none"
  capture "$theme" "rail" "ab" "restore-running-multi" "main" "ab" "same_bus"

  # 主页英雄卡
  capture "$theme" "hero" "normal480" "restore-running" "main" "normal480" "none"
  capture "$theme" "hero" "verified480" "t532-main" "main" "verified480" "none"
  capture "$theme" "hero" "high10g" "restore-running" "main" "high10g" "none"
  capture "$theme" "hero" "unknown" "t532-main" "main" "unknown" "none"
  capture "$theme" "hero" "ab" "restore-running-multi" "main" "ab" "same_bus"

  # 快捷恢复卡
  capture "$theme" "quick" "normal480" "restore-running" "main" "normal480" "none"
  capture "$theme" "quick" "verified480" "t532-main" "main" "verified480" "none"
  capture "$theme" "quick" "high10g" "restore-running" "main" "high10g" "none"
  capture "$theme" "quick" "unknown" "t532-main" "main" "unknown" "none"
  capture "$theme" "quick" "ab" "restore-running-multi" "main" "ab" "same_bus"

  # 恢复详情
  capture "$theme" "details" "normal480" "restore-running" "main" "normal480" "none"
  capture "$theme" "details" "verified480" "restore-running" "main" "verified480" "none"
  capture "$theme" "details" "high10g" "restore-running" "main" "high10g" "none"
  capture "$theme" "details" "unknown" "restore-running" "main" "unknown" "none"
  capture "$theme" "details" "ab" "restore-running-multi" "main" "ab" "same_bus"

  # 深度诊断
  capture "$theme" "deep" "normal480" "restore-running" "deep" "normal480" "none"
  capture "$theme" "deep" "verified480" "restore-running" "deep" "verified480" "none"
  capture "$theme" "deep" "high10g" "restore-running" "deep" "high10g" "none"
  capture "$theme" "deep" "unknown" "restore-running" "deep" "unknown" "none"
  capture "$theme" "deep" "ab" "restore-running-multi" "deep" "ab" "same_bus"
done

# 取证补充（合同 5×5 之外，用于现场三项辅助与透明化证据；不计入失败计数）。
extras_failures=0
capture_extra() {
  local theme="$1" name="$2" fixture="$3" screen="$4" usb="$5" dual="$6" \
        metro="${7:-none}" cleanupfixture="${8:-none}" bannerfixture="${9:-none}"
  local before="$failures"
  capture "$theme" "extra-${name}" "info" "$fixture" "$screen" "$usb" "$dual" \
    "$metro" "$cleanupfixture" "$bannerfixture" || true
  if [[ "$failures" -ne "$before" ]]; then extras_failures=$((extras_failures + 1)); fi
}
if [[ "${#themes[@]}" -ge 1 ]]; then
  capture_extra light "dfu-metronome-idle" "t532-main" "main" "unknown" "none" "0"
  capture_extra light "dfu-metronome-7s" "t532-main" "main" "unknown" "none" "7"
  capture_extra light "dfu-metronome-done" "t532-main" "main" "unknown" "none" "done"
  capture_extra light "cleanup-permission" "t532-main" "cleanup" "unknown" "none" "none" "permission"
  capture_extra light "prewarm-banner-multi" "t532-main" "main" "verified480" "none" "none" "none" "multi"
fi

# 同态明暗必须不同（杜绝空白/同图冒充）。
if [[ "${#themes[@]}" -eq 2 ]]; then
  for place in rail hero quick details deep; do
    for state in normal480 verified480 high10g unknown ab; do
      a="$out/light-${place}-${state}.png"
      b="$out/dark-${place}-${state}.png"
      if [[ -f "$a" && -f "$b" ]]; then
        ha="$("$md5_bin" -q "$a")"
        hb="$("$md5_bin" -q "$b")"
        if [[ "$ha" == "$hb" ]]; then
          print -r -- "SAME_LIGHT_DARK ${place}-${state}" | tee -a "$log" >&2
          failures=$((failures + 1))
        fi
      fi
    done
  done
fi

echo "" >> "$index"
echo "共 $(/usr/bin/find "$out" -name '*.png' | /usr/bin/wc -l | /usr/bin/tr -d ' ') 张；失败计数=$failures" >> "$index"

if [[ "$failures" -ne 0 ]]; then
  print -u2 "screenshot gate failed: $failures issue(s)"
  exit 1
fi
print "screenshots OK: $out"
