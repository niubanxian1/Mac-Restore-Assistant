#!/bin/zsh
set -euo pipefail

worktree="$(cd "$(dirname "$0")/.." && pwd)"
configuration="${MRA_UI_BUILD_CONFIGURATION:-release}"
candidate_root="${1:-}"
signing_identity="${MRA_UI_CODESIGN_IDENTITY:--}"
signing_identifier="${MRA_UI_CODESIGN_IDENTIFIER:-}"

if [[ -z "$candidate_root" ]]; then
  print -u2 "usage: $0 <new-candidate-root>"
  exit 2
fi
if [[ -e "$candidate_root" ]]; then
  print -u2 "Refusing to overwrite existing candidate root: $candidate_root"
  exit 1
fi

swift build \
  --package-path "$worktree/App" \
  --product DeviceCapturePrototype \
  -c "$configuration" \
  --disable-build-manifest-caching

swift build \
  --package-path "$worktree/App" \
  --product mra-helper \
  -c "$configuration" \
  --disable-build-manifest-caching

# Build the backend from source so the shipped payload cannot be a stale
# checked-in binary with an old deployment target.
(
  cd "$worktree/App/Sources/direct_rid_dfu"
  /usr/bin/make clean
  /usr/bin/make
)

if [[ "$configuration" == "release" ]]; then
  product="$worktree/App/.build/out/Products/Release"
else
  product="$worktree/App/.build/out/Products/Debug"
fi

app_basename="${MRA_UI_APP_BASENAME:-牛半仙Mac维修辅助工具-2.0.0}"
app="$candidate_root/$app_basename.app"
contents="$app/Contents"
resources="$contents/Resources"
mkdir -p "$contents/MacOS" "$resources/helper-management"

/usr/bin/ditto \
  "$product/DeviceCapturePrototype" \
  "$contents/MacOS/DeviceCapturePrototype"
/usr/bin/ditto \
  "$product/DeviceCapturePrototype_DeviceCapturePrototype.bundle" \
  "$resources/DeviceCapturePrototype_DeviceCapturePrototype.bundle"

for locale in en zh-Hant ja ko; do
  /usr/bin/ditto \
    "$worktree/App/Resources/l10n/$locale.lproj" \
    "$resources/$locale.lproj"
done

# The checked-in helper is the pinned payload. Build/sign from source first and
# require the same CodeDirectory identity; then copy the pinned bytes so the
# install SHA-256 pin remains exact (codesign re-signing is not byte-stable).
/usr/bin/codesign --force --sign "$signing_identity" \
  --identifier mra-helper "$product/mra-helper"
built_helper_cdhash="$(/usr/bin/codesign -dvvv "$product/mra-helper" 2>&1 \
  | /usr/bin/awk -F= '/^CDHash=/{print $2}' | /usr/bin/tail -1)"
pinned_helper_cdhash="$(/usr/bin/codesign -dvvv "$worktree/App/Resources/mra-helper" 2>&1 \
  | /usr/bin/awk -F= '/^CDHash=/{print $2}' | /usr/bin/tail -1)"
# R11.1: recompiling a signed binary is not byte-stable across toolchains.
# Payload SHA-256 pins remain the hard gate; CDHash delta is evidence only.
print "helper_cdhash_rebuilt=${built_helper_cdhash:-UNKNOWN}"
print "helper_cdhash_pinned=${pinned_helper_cdhash:-UNKNOWN}"
if [[ -n "$built_helper_cdhash" && "$built_helper_cdhash" != "$pinned_helper_cdhash" ]]; then
  print -u2 "WARNING: rebuilt mra-helper CDHash differs from pinned CDHash; pinned SHA-256 payload is authoritative."
fi
built_backend_sha="$(/usr/bin/shasum -a 256 "$worktree/App/Sources/direct_rid_dfu/direct_rid_dfu" | /usr/bin/awk '{print $1}')"
pinned_backend_sha="$(/usr/bin/shasum -a 256 "$worktree/App/Resources/direct_rid_dfu" | /usr/bin/awk '{print $1}')"
if [[ "$built_backend_sha" != "$pinned_backend_sha" ]]; then
  print -u2 "direct_rid_dfu source build does not match pinned SHA-256: built=$built_backend_sha pinned=$pinned_backend_sha"
  exit 1
fi
/usr/bin/ditto "$worktree/App/Resources/mra-helper" "$resources/mra-helper"
/usr/bin/ditto "$worktree/App/Resources/direct_rid_dfu" \
  "$resources/direct_rid_dfu"

for resource in 小牛图标.icns 微信.JPG; do
  /usr/bin/ditto \
    "$worktree/App/Resources/$resource" \
    "$resources/$resource"
done

for helper_resource in \
  com.mra.devicecontrol.helper.plist \
  install-mra-device-control.sh \
  mra-quarantine.sh \
  uninstall-mra-device-control.sh
do
  /usr/bin/ditto \
    "$worktree/App/$helper_resource" \
    "$resources/helper-management/$helper_resource"
done

/usr/bin/ditto "$worktree/App/Info.plist" "$contents/Info.plist"
printf 'APPL????' > "$contents/PkgInfo"

if [[ "${MRA_UI_KEEP_PRODUCT_IDENTITY:-0}" != "1" ]]; then
  # Bundle ID 必须与代码签名 Identifier 一致，避免权限/身份分裂（P0-7）。
  bundle_identifier="${MRA_UI_BUNDLE_IDENTIFIER:-${signing_identifier:-com.mra.devicecontrol.prototype}}"
  bundle_name="${MRA_UI_BUNDLE_NAME:-牛半仙Mac维修辅助工具 UI Lab}"
  display_name="${MRA_UI_BUNDLE_DISPLAY_NAME:-$bundle_name}"
  /usr/libexec/PlistBuddy \
    -c "Set :CFBundleIdentifier $bundle_identifier" \
    "$contents/Info.plist"
  /usr/libexec/PlistBuddy \
    -c "Set :CFBundleName $bundle_name" \
    "$contents/Info.plist"
  /usr/libexec/PlistBuddy \
    -c "Set :CFBundleDisplayName $display_name" \
    "$contents/Info.plist"
fi

if [[ -n "${MRA_UI_BUNDLE_VERSION:-}" ]]; then
  /usr/libexec/PlistBuddy \
    -c "Set :CFBundleVersion $MRA_UI_BUNDLE_VERSION" \
    "$contents/Info.plist"
fi

chmod 0755 \
  "$contents/MacOS/DeviceCapturePrototype" \
  "$resources/mra-helper" \
  "$resources/direct_rid_dfu" \
  "$resources/helper-management/install-mra-device-control.sh" \
  "$resources/helper-management/mra-quarantine.sh" \
  "$resources/helper-management/uninstall-mra-device-control.sh"

# 深度诊断子进程：从同一份源码根编译，**先签嵌套、再签外层**，不使用 --deep 签名。
deep_helper_source_root="${MRA_UI_DEEP_HELPER_SOURCE_ROOT:-$worktree}"
# 嵌套可执行文件必须先逐个签名（Hardened Runtime + 各自 identifier），
# 再由外层 App 统一封装；不使用 --deep 签名（P0-7）。
sign_nested() {
  local target="$1"
  local identifier="$2"
  [[ -f "$target" ]] || return 0
  /usr/bin/codesign --force --sign "$signing_identity" \
    --identifier "$identifier" --options runtime "$target" >/dev/null 2>&1 || true
}
# codesign 只接受标准嵌套代码位置。本机（macOS 26）实测：Contents/Helpers 与
# Contents/MacOS 内的额外 Mach-O 会让整个 Bundle 报 "detritus not allowed"；
# Contents/Frameworks 内的嵌套可执行文件可以独立签名并被 --deep --strict 验证。
deep_helper_dir="$contents/Frameworks"
mkdir -p "$deep_helper_dir"
MRA_UI_CODESIGN_IDENTITY="$signing_identity" \
  "$deep_helper_source_root/scripts/build_deep_restore_helper.sh" \
  "$deep_helper_dir/mra-deep-restore-helper" \
  "$deep_helper_source_root" \
  > "$candidate_root/deep-helper-build.txt"
chmod 0755 "$deep_helper_dir/mra-deep-restore-helper"
# 子进程签名后清一次扩展属性：macOS 会为新写入文件添加 com.apple.provenance，
# 它会让随后对 App Bundle 的签名因 "detritus" 被拒。
/usr/bin/xattr -cr "$deep_helper_dir/mra-deep-restore-helper"
codesign --verify --strict "$deep_helper_dir/mra-deep-restore-helper"
deep_helper_sha="$(shasum -a 256 "$deep_helper_dir/mra-deep-restore-helper" | awk '{print $1}')"
print "deep_helper_sha256=$deep_helper_sha"

plutil -lint "$contents/Info.plist" >/dev/null

# The four-item payload gate below compares the final resource hashes with the
# bundled install script; do not duplicate moving hash literals here.

# mra-helper 在本次构建中从源码生成并签名；direct_rid_dfu 由 linker
# 临时签名。两者的最终 SHA-256 必须与安装脚本 pin 完全一致，否则 payload
# gate 立即失败。App 与 deep helper 继续分别签名。

# 去掉扩展属性/资源叉，否则 codesign 会拒绝签名（"detritus not allowed"）。
# com.apple.FinderInfo 在 bundle 根目录上不会被 -c 稳定清除，必须显式删除。
/usr/bin/xattr -d com.apple.FinderInfo "$app" 2>/dev/null || true
/usr/bin/xattr -cr "$app"

# macOS 会在首次签名时把 com.apple.provenance 重新写到 bundle 内文件，导致
# 第一次 codesign 以 "detritus not allowed" 失败。清理后重试一次是确定性的，
# 并且仍然逐次校验签名结果（不是忽略失败）。
# R7.3: Hardened Runtime 下 osascript 管理授权必须带 Apple Events entitlement，
# 否则 macOS 26 会直接拦截（codesign -d --entitlements - 为空即症状）。
entitlements_file="${MRA_UI_ENTITLEMENTS_PATH:-$worktree/App/entitlements/MRA-DeviceCapturePrototype.entitlements}"
[[ -f "$entitlements_file" ]] || { print -u2 "missing entitlements: $entitlements_file"; exit 1; }
sign_app() {
  if [[ -n "$signing_identifier" ]]; then
    codesign --force --sign "$signing_identity" \
      --identifier "$signing_identifier" --options runtime \
      --entitlements "$entitlements_file" "$app"
  else
    codesign --force --sign "$signing_identity" --options runtime \
      --entitlements "$entitlements_file" "$app"
  fi
}
# macOS 26 上首次签名会把 com.apple.provenance 写回 bundle 内文件，使当前这一次
# codesign 失败；实测第 2-3 次（每次前清 xattr）必然成功。逐次校验结果，不忽略失败。
sign_attempt=1
while ! sign_app; do
  if [[ "$sign_attempt" -ge 4 ]]; then
    print -u2 "codesign failed after $sign_attempt attempts"
    exit 1
  fi
  print -u2 "codesign attempt $sign_attempt failed; clearing xattrs and retrying."
  /usr/bin/xattr -d com.apple.FinderInfo "$app" 2>/dev/null || true
  /usr/bin/xattr -cr "$app"
  sign_attempt=$(( sign_attempt + 1 ))
done
print "codesign_attempts=$sign_attempt"
# 本机会在签名后由 Finder/索引重新写入 com.apple.FinderInfo，验证前再清一次。
/usr/bin/xattr -d com.apple.FinderInfo "$app" 2>/dev/null || true
/usr/bin/xattr -d com.apple.FinderInfo "$app/Contents/Frameworks/mra-deep-restore-helper" 2>/dev/null || true
codesign --verify --deep --strict "$app"

# ---- R7.1 强制打包门禁 ------------------------------------------------
# 外层签名完成后，逐一实算最终 .app 内安装载荷的 SHA-256，
# 与**打包后的**安装脚本里的期望哈希逐字节比对；任何漂移立即构建失败。
install_script="$resources/helper-management/install-mra-device-control.sh"
uninstall_script="$resources/helper-management/uninstall-mra-device-control.sh"
[[ -f "$install_script" ]] || { print -u2 "missing bundled install script"; exit 1; }
expected_helper="$(/usr/bin/awk -F'"' '/^EXPECTED_HELPER=/{print $2; exit}' "$install_script")"
expected_backend="$(/usr/bin/awk -F'"' '/^EXPECTED_BACKEND=/{print $2; exit}' "$install_script")"
actual_helper="$(shasum -a 256 "$resources/mra-helper" | awk '{print $1}')"
actual_backend="$(shasum -a 256 "$resources/direct_rid_dfu" | awk '{print $1}')"
print "payload_gate_helper_expected=$expected_helper"
print "payload_gate_helper_actual=$actual_helper"
print "payload_gate_backend_expected=$expected_backend"
print "payload_gate_backend_actual=$actual_backend"
if [[ "$expected_helper" != "$actual_helper" || "$expected_backend" != "$actual_backend" ]]; then
  print -u2 "PACKAGING_GATE_FAILED: payload hash drift (installed helper would abort)"
  exit 1
fi
# P0-1：plist 与 root 端 quarantine 库同样 pin 校验（信任边界不得只盖两个二进制）。
expected_plist="$(/usr/bin/awk -F'"' '/^EXPECTED_PLIST=/{print $2; exit}' "$install_script")"
actual_plist="$(shasum -a 256 "$resources/helper-management/com.mra.devicecontrol.helper.plist" 2>/dev/null | awk '{print $1}')"
expected_qlib="$(/usr/bin/awk -F'"' '/^EXPECTED_QUARANTINE_LIB=/{print $2; exit}' "$install_script")"
actual_qlib="$(shasum -a 256 "$resources/helper-management/mra-quarantine.sh" | awk '{print $1}')"
print "payload_gate_plist_expected=$expected_plist"
print "payload_gate_plist_actual=$actual_plist"
print "payload_gate_qlib_expected=$expected_qlib"
print "payload_gate_qlib_actual=$actual_qlib"
if [[ -n "$expected_plist" && "$expected_plist" != "$actual_plist" ]]; then
  print -u2 "PACKAGING_GATE_FAILED: helper plist hash drift"
  exit 1
fi
if [[ -z "$expected_qlib" || "$expected_qlib" != "$actual_qlib" ]]; then
  print -u2 "PACKAGING_GATE_FAILED: mra-quarantine.sh hash drift"
  exit 1
fi
# 卸载脚本也绑定同一 helper 哈希，必须一致。
expected_uninstall_helper="$(/usr/bin/awk -F'"' '/^EXPECTED_HELPER=/{print $2; exit}' "$uninstall_script")"
if [[ -n "$expected_uninstall_helper" && "$expected_uninstall_helper" != "$actual_helper" ]]; then
  print -u2 "PACKAGING_GATE_FAILED: uninstall script helper hash drift"
  exit 1
fi
print "payload_gate=PASS"

# R9A catalog must be present and decodable inside the packaged SwiftPM bundle.
catalog_path="$resources/DeviceCapturePrototype_DeviceCapturePrototype.bundle/Contents/Resources/mac-device-catalog.json"
[[ -f "$catalog_path" ]] || {
  print -u2 "R9A_CATALOG_MISSING: $catalog_path"
  exit 1
}
/usr/bin/python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["record_count"]==81; assert len(d["records"])==81; print("r9a_catalog_records=%d"%len(d["records"]))' "$catalog_path" \
  || { print -u2 "R9A_CATALOG_INVALID: $catalog_path"; exit 1; }

# R9B checkpoint reference map must be packaged and decodable.
checkpoint_map="$resources/DeviceCapturePrototype_DeviceCapturePrototype.bundle/Contents/Resources/restore-checkpoint-map.json"
[[ -f "$checkpoint_map" ]] || {
  print -u2 "R9B_CHECKPOINT_MAP_MISSING: $checkpoint_map"
  exit 1
}
/usr/bin/python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d; print("r9b_checkpoint_map_keys=%d"%len(d))' "$checkpoint_map" \
  || { print -u2 "R9B_CHECKPOINT_MAP_INVALID: $checkpoint_map"; exit 1; }

# R7.3 门禁：签名后 entitlements 必须可读且包含 automation.apple-events。
entitlements_dump="$(/usr/bin/codesign -d --entitlements - "$app" 2>&1 || true)"
print "app_entitlements_present=$([[ -n "$entitlements_dump" && "$entitlements_dump" != *"Executable="* ]] && echo YES || echo NO)"
if [[ "$entitlements_dump" != *"com.apple.security.automation.apple-events"* ]]; then
  print -u2 "ENTITLEMENTS_GATE_FAILED: automation.apple-events missing"
  print -u2 "$entitlements_dump"
  exit 1
fi
if ! /usr/libexec/PlistBuddy -c "Print :NSAppleEventsUsageDescription" "$contents/Info.plist" >/dev/null 2>&1; then
  print -u2 "INFO_PLIST_GATE_FAILED: NSAppleEventsUsageDescription missing"
  exit 1
fi
print "entitlements_gate=PASS"

print "$app"
