#!/bin/bash
# make_dmg.sh — 为 MRA 候选 App 生成标准 macOS 只读压缩安装镜像（UDZO）。
#
# 用法：
#   ./make_dmg.sh --app "/path/to/Some.app" --output "/path/to/Out.dmg" [--volume "卷名"]
#   ./make_dmg.sh /path/to/Some.app /path/to/Out.dmg            # 位置参数形式
#
# 行为：
#   1. 用 ditto 逐字节复制 App（不改签名/权限/载荷）；
#   2. 放入 Applications -> /Applications 符号链接与「安装说明.txt」；
#   3. 先建 UDRW，尝试 Finder 图标视图布局（不支持则优雅跳过）；
#   4. 转只读 UDZO；
#   5. 只读挂载并做自检（签名 / entitlements / 四项载荷哈希 / 符号链接 /
#      镜像内 SHA256SUMS.txt 校验）；
#   6. 输出 dmg 路径、大小、SHA-256；镜像内与同目录 SHA256SUMS.txt 的路径
#      一律使用挂载卷内实际 .app 名称（不是构建产物目录名）。
set -euo pipefail

APP=""
OUTPUT=""
VOLUME="牛半仙Mac维修辅助工具"

usage() {
  echo "usage: $0 --app <Src.app> --output <Out.dmg> [--volume <Name>]" >&2
  exit 2
}

while [ $# -gt 0 ]; do
  case "$1" in
    --app) APP="${2:-}"; shift 2 ;;
    --output|--dmg) OUTPUT="${2:-}"; shift 2 ;;
    --volume) VOLUME="${2:-}"; shift 2 ;;
    -h|--help) usage ;;
    *)
      if [ -z "$APP" ]; then APP="$1"; shift
      elif [ -z "$OUTPUT" ]; then OUTPUT="$1"; shift
      else usage; fi
      ;;
  esac
done

[ -n "$APP" ] && [ -n "$OUTPUT" ] || usage
[ -d "$APP" ] || { echo "source app not found: $APP" >&2; exit 1; }
APP_NAME="$(basename "$APP")"
# 镜像内使用简洁规范的 bundle 名称（不改动签名/载荷，仅外层目录名）。
APP_NAME_FINAL="${MRA_DMG_APP_NAME:-牛半仙Mac维修辅助工具.app}"
[ -n "$APP_NAME_FINAL" ] || APP_NAME_FINAL="$APP_NAME"
OUT_DIR="$(cd "$(dirname "$OUTPUT")" && pwd)"
OUTPUT="$OUT_DIR/$(basename "$OUTPUT")"
SUMS="$OUT_DIR/SHA256SUMS.txt"

# R11.31.4（P2-5）：清单条目必须与 DMG 挂载卷实态一致。镜像内清单使用相对
# 挂载卷根的路径与镜像内实际 bundle 名；外部清单追加同样路径，绝不使用
# 构建产物目录名（例如 牛半仙Mac维修辅助工具-2.0.0.app/...）。
PAYLOAD_RELATIVE_PATHS=(
  "Contents/MacOS/DeviceCapturePrototype"
  "Contents/Resources/mra-helper"
  "Contents/Resources/direct_rid_dfu"
  "Contents/Frameworks/mra-deep-restore-helper"
)

write_payload_sums() {
  local root="$1"
  local app_name="$2"
  local target="$3"
  local rel hash
  : > "$target"
  for rel in "${PAYLOAD_RELATIVE_PATHS[@]}"; do
    # R11.31.7（P0）：缺失载荷必须 fail-closed，绝不静默跳过。
    if [ ! -e "$root/$app_name/$rel" ]; then
      echo "MISSING_PAYLOAD=$app_name/$rel" >&2
      return 1
    fi
    hash="$(/usr/bin/shasum -a 256 "$root/$app_name/$rel" \
      | /usr/bin/awk '{print $1}')"
    printf '%s  %s/%s\n' "$hash" "$app_name" "$rel" >> "$target"
  done
  local count
  count="$(/usr/bin/wc -l < "$target" | /usr/bin/tr -d ' ')"
  if [ "$count" != "4" ]; then
    echo "PAYLOAD_COUNT=$count expected=4" >&2
    return 1
  fi
}

WORK="$(mktemp -d "${TMPDIR:-/tmp}/mra-dmg.XXXXXX")"
RW_IMAGE="$WORK/rw.dmg"
STAGE="$WORK/stage"
MNT_RW="$WORK/mnt-rw"
MNT_RO="$WORK/mnt-ro"
mkdir -p "$STAGE" "$MNT_RW" "$MNT_RO"

cleanup() {
  /usr/bin/hdiutil detach "$MNT_RW" -quiet 2>/dev/null || true
  /usr/bin/hdiutil detach "$MNT_RO" -quiet 2>/dev/null || true
  /bin/rm -rf "$WORK"
}
trap cleanup EXIT

# ---------- 1. 准备内容（先落到 staging，保证复制逐字节） ----------
echo "== staging =="
/usr/bin/ditto "$APP" "$STAGE/$APP_NAME_FINAL"
[ "$APP_NAME_FINAL" = "$APP_NAME" ] || true
/bin/ln -s /Applications "$STAGE/Applications"
cat > "$STAGE/安装说明.txt" <<'NOTE'
牛半仙 Mac 维修辅助工具 · R11.32A8 小范围同行测试候选版
================================================================

本包为小范围同行测试候选版：使用同一 Team（TeamIdentifier 6NFD357KL3）
开发签名，未经过 Apple 公证。仅供同行小范围试用与实机验收，请勿公开分发。

一、安装（Apple 官方推荐流程）
1. 将左侧 App 拖入右侧「Applications」文件夹。
2. 在「应用程序」中按住 Control 点按 App，选择「打开」；或在「应用程序」
   中右键点按 App，选择「打开」。
3. 若系统提示「无法验证开发者」：打开「系统设置 → 隐私与安全性」，
   在「安全性」区域点「仍要打开」，再确认「打开」。
   · 只有「无法验证开发者」才适用上述「仍要打开」。
   · 若提示「文件已损坏 / 签名不符」而不是「无法验证开发者」，请立即停止
     安装，不要绕过；先重核本镜像的 SHA-256 与 SHA256SUMS.txt，确认下载
     完整后再重试。哈希一致仍失败时请联系发放人。
   · 请勿使用递归 xattr 命令批量清除隔离属性；上面的官方流程已足够。

二、运行环境（两套要求不同，请分别核对）
· MRA 最低启动环境：Apple Silicon Mac（M 系列芯片）· macOS 15.0 或更高。
· Apple Configurator 刷机依赖：需从 App Store 安装 Apple Configurator，
  并使用其命令行工具 cfgutil。App Store 当前要求 macOS 15.7+；低于该
  版本请先升级系统，否则无法安装或使用 Configurator / cfgutil。

三、首次控制设备
· 首次控制设备前，请在 App 内点「安装并授权」，安装并授权 MRA
  LaunchDaemon；未完成授权前，设备控制不可用。

四、刷机安全与 96% RSD 守卫
· 唤醒（Revive）保资料；恢复（Restore）会抹除目标 Mac 数据。
· 所有刷机动作必须人工确认唯一目标；本工具不会自动开始，也不会检测到
  设备后自动刷机。
· 若在 96% 附近遇到 RSD 守卫（RestoreOS 阶段成功、主机等待已结束）：
  请以目标 Mac 的真实重启/开机状态为准，不要仅凭进度或主机侧提示认定
  成功；设备终态待确认时按 App 内提示人工核对。
· 软件测试通过不等于真机通过；本包不替代真实设备验收。

五、完整性校验
· 镜像同目录与镜像卷内均提供 SHA256SUMS.txt。可在挂载卷根执行：
    shasum -a 256 -c SHA256SUMS.txt
· 四个载荷应全部 OK；任何一项失败都请停止使用并重新获取镜像。
NOTE

# 镜像内清单：挂载后在卷根直接 `shasum -a 256 -c SHA256SUMS.txt` 可全 OK。
write_payload_sums "$STAGE" "$APP_NAME_FINAL" "$STAGE/SHA256SUMS.txt"

APP_SIZE_KB=$(/usr/bin/du -sk "$STAGE" | /usr/bin/awk '{print $1}')
IMAGE_SIZE_KB=$(( APP_SIZE_KB + 65536 ))
[ "$IMAGE_SIZE_KB" -lt 131072 ] && IMAGE_SIZE_KB=131072

# ---------- 2. 可写镜像 + 图标视图布局 ----------
echo "== create RW image =="
/usr/bin/hdiutil create -quiet -size "${IMAGE_SIZE_KB}k" -fs HFS+ \
  -volname "$VOLUME" -type UDZO -format UDRW "$WORK/rw-tmp.dmg" >/dev/null 2>&1 || true
/bin/rm -f "$RW_IMAGE"
/usr/bin/hdiutil create -quiet -size "${IMAGE_SIZE_KB}k" -fs HFS+ \
  -volname "$VOLUME" "$RW_IMAGE" >/dev/null
# Finder 只认识挂在 /Volumes/<卷名> 的卷；自定义 mountpoint 会导致
# AppleScript 取不到 disk 对象（-1728）。这里让系统默认挂载并记录实际路径。
ATTACH_OUT="$(/usr/bin/hdiutil attach "$RW_IMAGE" 2>/dev/null)"
MNT_RW="$(printf '%s\n' "$ATTACH_OUT" | /usr/bin/awk -F'\t' 'NF>2 {print $NF}' | /usr/bin/tail -1)"
[ -n "$MNT_RW" ] || { echo "failed to mount RW image" >&2; exit 1; }
VOLUME_ACTUAL="$(basename "$MNT_RW")"

echo "== copy payload =="
/usr/bin/ditto "$STAGE" "$MNT_RW/"

echo "== finder layout (best effort) =="
LAYOUT_ERR="$WORK/layout.err"
if /usr/bin/osascript >"$WORK/layout.out" 2>"$LAYOUT_ERR" <<APPLESCRIPT
tell application "Finder"
  tell disk "$VOLUME"
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set the bounds of container window to {200, 120, 820, 520}
    set viewOptions to the icon view options of container window
    set arrangement of viewOptions to not arranged
    set icon size of viewOptions to 128
    set position of item "$APP_NAME_FINAL" of container window to {180, 220}
    set position of item "Applications" of container window to {480, 220}
    set position of item "安装说明.txt" of container window to {180, 400}
    close
    open
    update without registering applications
    delay 1
    close
  end tell
end tell
APPLESCRIPT
then
  echo "LAYOUT=APPLIED"
else
  echo "LAYOUT=SKIPPED (Finder AppleScript 不可用，不影响镜像内容)"
  /usr/bin/head -2 "$LAYOUT_ERR" 2>/dev/null | /usr/bin/sed 's/^/LAYOUT_ERR: /' || true
fi

/bin/sync
/usr/bin/hdiutil detach "$MNT_RW" -quiet
echo "== convert to UDZO =="
/bin/rm -f "$OUTPUT"
/usr/bin/hdiutil convert "$RW_IMAGE" -format UDZO -imagekey zlib-level=9 -o "$OUTPUT" >/dev/null

# ---------- 3. 只读挂载自检 ----------
echo "== self-check (read-only mount) =="
/usr/bin/hdiutil attach "$OUTPUT" -nobrowse -readonly -mountpoint "$MNT_RO" >/dev/null
MNT_APP="$MNT_RO/$APP_NAME_FINAL"
# 从只读挂载卷探测实际 .app 名称（挂载卷实态优先于构建参数）。
IMAGE_APP_PATH="$(/usr/bin/find "$MNT_RO" -maxdepth 1 -type d -name '*.app' -print -quit)"
[ -n "$IMAGE_APP_PATH" ] || { echo "no .app found in mounted image" >&2; exit 1; }
IMAGE_APP_NAME="$(basename "$IMAGE_APP_PATH")"
if [ "$IMAGE_APP_NAME" != "$APP_NAME_FINAL" ]; then
  echo "WARN_IMAGE_APP_NAME=$IMAGE_APP_NAME expected=$APP_NAME_FINAL" >&2
fi
FAIL=0
check() { if eval "$2"; then echo "$1=PASS"; else echo "$1=FAIL"; FAIL=1; fi; }

check "SELF_CHECK_CODESIGN" "/usr/bin/codesign --verify --deep --strict \"$MNT_APP\" >/dev/null 2>&1"
check "SELF_CHECK_ENTITLEMENTS" "/usr/bin/codesign -d --entitlements :- \"$MNT_APP\" 2>/dev/null | /usr/bin/grep -q 'com.apple.security.automation.apple-events'"
check "SELF_CHECK_SYMLINK" "[ \"\$(/usr/bin/readlink \"$MNT_RO/Applications\")\" = \"/Applications\" ]"

for pair in \
  "Contents/MacOS/DeviceCapturePrototype:main" \
  "Contents/Resources/mra-helper:helper" \
  "Contents/Resources/direct_rid_dfu:backend" \
  "Contents/Resources/helper-management/com.mra.devicecontrol.helper.plist:plist" \
  "Contents/Resources/helper-management/mra-quarantine.sh:quarantine-lib" \
  "Contents/Frameworks/mra-deep-restore-helper:deep-helper"; do
  rel="${pair%%:*}"; label="${pair##*:}"
  src_hash=$(/usr/bin/shasum -a 256 "$APP/$rel" | /usr/bin/awk '{print $1}')
  dmg_hash=$(/usr/bin/shasum -a 256 "$MNT_APP/$rel" | /usr/bin/awk '{print $1}')
  echo "SELF_CHECK_PAYLOAD_${label}_SRC=$src_hash"
  echo "SELF_CHECK_PAYLOAD_${label}_DMG=$dmg_hash"
  check "SELF_CHECK_PAYLOAD_${label}" "[ \"$src_hash\" = \"$dmg_hash\" ]"
done

# 镜像内清单必须能在挂载目录直接用 `shasum -a 256 -c SHA256SUMS.txt` 校验通过，
# 且必须恰好 4 条载荷（缺任一即 fail-closed）。
check "SELF_CHECK_SHA256SUMS_IN_IMAGE" "( cd \"$MNT_RO\" && /usr/bin/shasum -a 256 -c SHA256SUMS.txt >/dev/null 2>&1 )"
SUMS_LINES="$(/usr/bin/wc -l < "$MNT_RO/SHA256SUMS.txt" | /usr/bin/tr -d ' ')"
echo "SELF_CHECK_SUMS_LINES=$SUMS_LINES"
check "SELF_CHECK_SHA256SUMS_4_OF_4" "[ \"$SUMS_LINES\" = \"4\" ]"
# 外部清单条目同样从挂载卷实态生成（路径相对卷根、实际 .app 名称）。
write_payload_sums "$MNT_RO" "$IMAGE_APP_NAME" "$WORK/payload-sums.txt"

/usr/bin/hdiutil detach "$MNT_RO" -quiet
[ "$FAIL" -eq 0 ] || { echo "SELF_CHECK=FAILED" >&2; exit 1; }
echo "SELF_CHECK=ALL_PASS"

# ---------- 4. 交付信息 ----------
SIZE_HUMAN=$(/bin/ls -lh "$OUTPUT" | /usr/bin/awk '{print $5}')
SIZE_BYTES=$(/usr/bin/stat -f '%z' "$OUTPUT")
DMG_SHA=$(/usr/bin/shasum -a 256 "$OUTPUT" | /usr/bin/awk '{print $1}')
# 历史清单里若含构建产物目录名，先改写为镜像内实际 .app 名称，保证清单
# 在挂载目录可校验（同一 app 载荷的哈希值不变）。
if [ -f "$SUMS" ] && [ "$APP_NAME" != "$IMAGE_APP_NAME" ]; then
  /usr/bin/sed -i '' "s|  ${APP_NAME}/|  ${IMAGE_APP_NAME}/|g" "$SUMS" || true
fi
# 追加镜像内实际路径的主程序/helper 条目（与应用目录名一致）。
printf '%s  %s\n' "$DMG_SHA" "$(basename "$OUTPUT")" >> "$SUMS"
cat "$WORK/payload-sums.txt" >> "$SUMS"
echo "SUMS_IMAGE_APP_NAME=$IMAGE_APP_NAME"
echo "DMG_PATH=$OUTPUT"
echo "DMG_SIZE=$SIZE_HUMAN ($SIZE_BYTES bytes)"
echo "DMG_SHA256=$DMG_SHA"
echo "SUMS_FILE=$SUMS"
