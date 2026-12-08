#!/bin/bash
# Install the independent MRA device-control helper with a self-contained,
# race-aware rollback. Does not touch com.macrestore.assistant.privileged.
# 0.2.2: hash and signature pre-checks complete before any quarantine prompt.
# This package does not depend on the 0.2.1 development-machine BACKUP_DIR.
# This script never changes Gatekeeper, AMFI, spctl, or SIP, never reinstalls
# a Helper unless this script is explicitly executed, and never issues
# DFU/Reboot/Restore commands.
set -euo pipefail

: "${LABEL:=com.mra.devicecontrol.helper}"
: "${HELPER_DST:=/Library/PrivilegedHelperTools/com.mra.devicecontrol.helper}"
: "${BACKEND_DST:=/Library/PrivilegedHelperTools/com.mra.direct_rid_dfu}"
: "${PLIST_DST:=/Library/LaunchDaemons/com.mra.devicecontrol.helper.plist}"
: "${SOCKET:=/var/run/com.mra.devicecontrol.helper.sock}"

HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
: "${RECORD_DIR:=/var/db/com.mra.devicecontrol/install-record}"
# P0-2：每次运行使用 root 私有 mktemp -d 的独立 snapshot（不再复用固定 pre-install-backup）。
RUN_SNAPSHOT_DIR=""
PACKAGE_BACKUP=""
APP_DIR=""
if [ -n "${MRA_APP_DIR:-}" ] && [ -d "$MRA_APP_DIR" ]; then
  APP_DIR="$MRA_APP_DIR"
fi
if [ -z "$APP_DIR" ]; then
for CANDIDATE in \
  "$HERE/牛半仙Mac维修辅助工具.app" \
  "$HERE/Candidate/牛半仙Mac维修辅助工具.app" \
  "$HERE/MRA Device Control Prototype.app" \
  "$HERE/Candidate/MRA Device Control Prototype.app"; do
  if [ -d "$CANDIDATE" ]; then
    APP_DIR="$CANDIDATE"
    break
  fi
done
if [ -z "$APP_DIR" ]; then
  APP_DIR="$HERE/牛半仙Mac维修辅助工具.app"
fi
fi
HELPER_SRC="$APP_DIR/Contents/Resources/mra-helper"
BACKEND_SRC="$APP_DIR/Contents/Resources/direct_rid_dfu"
APP_INFO="$APP_DIR/Contents/Info.plist"
APP_BIN="$APP_DIR/Contents/MacOS/DeviceCapturePrototype"
if [ -f "$HERE/com.mra.devicecontrol.helper.plist" ]; then
  PLIST_SRC="$HERE/com.mra.devicecontrol.helper.plist"
elif [ -f "$HERE/Candidate/com.mra.devicecontrol.helper.plist" ]; then
  PLIST_SRC="$HERE/Candidate/com.mra.devicecontrol.helper.plist"
else
  PLIST_SRC="$HERE/com.mra.devicecontrol.helper.plist"
fi

: "${XATTR_BIN:=/usr/bin/xattr}"
: "${FIND_BIN:=/usr/bin/find}"
: "${VTOOL_BIN:=/usr/bin/vtool}"
: "${SW_VERS_BIN:=/usr/bin/sw_vers}"
: "${PLUTIL_BIN:=/usr/bin/plutil}"
: "${SORT_BIN:=/usr/bin/sort}"
: "${LAUNCHCTL_BIN:=/bin/launchctl}"
: "${PS_BIN:=/bin/ps}"
: "${LSOF_BIN:=/usr/sbin/lsof}"
: "${RM_BIN:=/bin/rm}"
: "${INSTALL_BIN:=/usr/bin/install}"
: "${CODESIGN_BIN:=/usr/bin/codesign}"
: "${SHA_BIN:=/usr/bin/shasum}"

DRY_RUN=0
[ "${1:-}" = "--dry-run" ] && DRY_RUN=1

EXPECTED_HELPER="24870487a6fd13e07d2d99a5d36d87476659d60a18fc3391914d50812bcb7f09"
EXPECTED_BACKEND="9a8c0a898ceba90e041c2a3070ee15fb70174c81c8ff123da47753e38aad8520"
EXPECTED_PLIST="d30e8029aacd1c80e093380a94fe52edb5d378eb90aeed9dc9e2ec6a03805e3e"
# R7.5 payload before the macOS 15 rebuild. Kept literal so later releases
# never silently reinterpret this historical installation.
EXPECTED_R75_HELPER="c81917fd26bbcd20b023569a0e6e5abddd510c0a0994d18ed482132b82ac0d58"
EXPECTED_R75_BACKEND="ea512931a2793de2bc18fcd7b2b2a539d7964336b2696d75662b7d4cf34d2c15"
# P0-1：root 脚本信任边界。mra-quarantine.sh 与 App TeamIdentifier 一并 pin。
EXPECTED_QUARANTINE_LIB="9a12b637c05522f53c9d24c37cbe849fe00c33422bde5fa4a156362c77ae6ec6"
EXPECTED_TEAM_ID="6NFD357KL3"
# Predecessor triplet (older helper/backend, same plist). Known only so an
# upgrade may snapshot and replace it. This package never reads
# /Users/Shared/MRA_HELPER_ROLLBACK_20261110T1650.
EXPECTED_OLD_HELPER="916b78cb6b95ca8a152f625d4f73c46f3142255fd85f6c12be6f19e3f62f5ac9"
EXPECTED_OLD_HELPER_2="197d1f334536d9719598db4ccff46cf4b79f04bf3b05629c077c6f1536252ebe"
EXPECTED_R11_31_18_HELPER="3ad5d7fe711e02ff5f24ee9310a8d16525f9ac00e495a79e82bb2d460749986e"
EXPECTED_T1205Z_HELPER="5ed74e1fe877a63ccacf683772c1f735d8b88d14fa0786e2c2f997db255b3aec"
EXPECTED_T1306Z_HELPER="44d54a4cfdd0a31b7c65c87db6dfa9599e67e1fa4aeb55a4a811b178f24b5da8"
EXPECTED_OLD_BACKEND_T1205Z="2a00942530b8c28916e55dfc9984c1284f651fddd00d99a4398208b930530a7d"
EXPECTED_OLD_BACKEND_2="b03160fd14e0424a180c460f4fdd142767fdf8d26bdef0e7a1f1f7b01ad4d418"
EXPECTED_OLD_BACKEND_3="7105ddd2ce10f735d86747068c68749bce728f5a50502b6d093b2957a69dba25"
EXPECTED_OLD_BACKEND="f5bc28e04299f77b8d99e425772c89b2ca54dabd25df2218b491f0363ec32aeb"
EXPECTED_OLD_PLIST="d30e8029aacd1c80e093380a94fe52edb5d378eb90aeed9dc9e2ec6a03805e3e"
: "${ABSENT_TIMEOUT:=15}"
: "${READY_TIMEOUT:=15}"
ROLLBACK_ARMED=0
ROLLBACK_RUNNING=0
ROLLBACK_DONE=0
FAILURE_LOGGED=0
HAD_PREVIOUS_INSTALL=0
FAIL_LOG=""

QUARANTINE_LIB="$HERE/mra-quarantine.sh"
if [ ! -f "$QUARANTINE_LIB" ] && [ -f "$HERE/Candidate/mra-quarantine.sh" ]; then
  QUARANTINE_LIB="$HERE/Candidate/mra-quarantine.sh"
fi
QUARANTINE_STAGE_DIR=""
QUARANTINE_STAGE_LIB_DIR=""

# P0-1：验证前严禁 source root 脚本。先校验 mra-quarantine.sh 的 SHA-256 与
# App TeamIdentifier，再复制到 root-owned 0700 私有目录后 source。
load_verified_quarantine_lib() {
  [ -f "$QUARANTINE_LIB" ] || die_preflight "quarantine lib missing: $QUARANTINE_LIB"
  local actual team stage
  actual=$(sha "$QUARANTINE_LIB")
  echo "HASH quarantine-lib $actual"
  [ "$actual" = "$EXPECTED_QUARANTINE_LIB" ] \
    || die_preflight "quarantine lib hash mismatch (expected $EXPECTED_QUARANTINE_LIB)"
  team=$("$CODESIGN_BIN" -dvvv "$APP_DIR" 2>&1 \
    | /usr/bin/awk -F'=' '/^TeamIdentifier=/{print $2; exit}')
  echo "APP_TEAM_IDENTIFIER=${team:-none}"
  if [ "$team" != "$EXPECTED_TEAM_ID" ] \
     && [ "${MRA_TEST_HARNESS:-0}" = "1" ] \
     && [ "${MRA_ALLOW_UNSIGNED_TEST_APP:-0}" = "1" ]; then
    # 仅离线验收夹具使用；生产调用绝不设置这两个变量。
    echo "TEAMID_CHECK_SKIPPED_TEST=YES"
  elif [ "$team" != "$EXPECTED_TEAM_ID" ]; then
    die_preflight "App TeamIdentifier mismatch (expected $EXPECTED_TEAM_ID)"
  fi
  stage=$(umask 077; /usr/bin/mktemp -d "${TMPDIR:-/tmp}/mra-quarantine-lib.XXXXXX")
  /bin/cp -p "$QUARANTINE_LIB" "$stage/mra-quarantine.sh" \
    || die_preflight "unable to stage quarantine lib"
  /bin/chmod 0500 "$stage/mra-quarantine.sh"
  QUARANTINE_STAGE_LIB_DIR="$stage"
  QUARANTINE_LIB="$stage/mra-quarantine.sh"
  echo "QUARANTINE_LIB_VERIFIED=YES"
  # shellcheck source=mra-quarantine.sh
  . "$QUARANTINE_LIB"
}

# P0-2：安装记录目录必须是 root-owned、非符号链接、0700。
prepare_record_dir() {
  # 离线验收夹具没有 root：显式测试开关下退回包内目录（生产默认仍是 /var/db）。
  if [ "${MRA_TEST_HARNESS:-0}" = "1" ] \
     && [ "$RECORD_DIR" = "/var/db/com.mra.devicecontrol/install-record" ]; then
    RECORD_DIR="$HERE/install-record"
    echo "RECORD_DIR_TEST_FALLBACK=$RECORD_DIR"
  fi
  if [ -L "$RECORD_DIR" ]; then
    die_preflight "record dir must not be a symlink: $RECORD_DIR"
  fi
  if [ ! -d "$RECORD_DIR" ]; then
    /bin/mkdir -p -m 0700 "$RECORD_DIR" \
      || die_preflight "unable to create record dir: $RECORD_DIR"
  fi
  /bin/chmod 0700 "$RECORD_DIR" 2>/dev/null || true
  if using_system_destinations && [ "$(/usr/bin/id -u)" -eq 0 ]; then
    local owner
    owner=$(/usr/bin/stat -f '%Su' "$RECORD_DIR")
    [ "$owner" = "root" ] \
      || die_preflight "record dir must be root-owned (got $owner): $RECORD_DIR"
  fi
  # 每次运行一个独立、root 私有 snapshot 目录。
  RUN_SNAPSHOT_DIR=$(umask 077; /usr/bin/mktemp -d "$RECORD_DIR/run.XXXXXX") \
    || die_preflight "unable to create run snapshot dir"
  PACKAGE_BACKUP="$RUN_SNAPSHOT_DIR"
  echo "RECORD_DIR_READY=$RECORD_DIR"
  echo "RUN_SNAPSHOT_DIR=$RUN_SNAPSHOT_DIR"
}

sha() { "$SHA_BIN" -a 256 "$1" | /usr/bin/awk '{print $1}'; }
service_print() { "$LAUNCHCTL_BIN" print "system/$LABEL" 2>&1; }
service_exists() { "$LAUNCHCTL_BIN" print "system/$LABEL" >/dev/null 2>&1; }
pid_of_service() { service_print | /usr/bin/awk '/^[[:space:]]*pid = /{print $3; exit}'; }
helper_process_pids() { "$PS_BIN" -axo pid=,command= | /usr/bin/awk -v p="$HELPER_DST" '$2 == p { print $1 }'; }
socket_has_listener() {
  [ -S "$SOCKET" ] || return 1
  "$LSOF_BIN" "$SOCKET" >/dev/null 2>&1
}

using_system_destinations() {
  case "$HELPER_DST$BACKEND_DST$PLIST_DST" in
    /Library/*) return 0 ;;
    *) return 1 ;;
  esac
}

prepare_destination_directories() {
  local dir
  for dir in "$(/usr/bin/dirname "$HELPER_DST")" "$(/usr/bin/dirname "$PLIST_DST")"; do
    if [ -L "$dir" ]; then
      die_preflight "destination directory is a symlink: $dir"
    fi
    if using_system_destinations; then
      "$INSTALL_BIN" -d -o root -g wheel -m 0755 "$dir" \
        || die_preflight "unable to create destination directory: $dir"
    else
      /bin/mkdir -p -m 0755 "$dir" \
        || die_preflight "unable to create test destination directory: $dir"
    fi
  done
  echo "DESTINATION_DIRECTORIES_READY=YES"
}

die_preflight() {
  echo "INSTALL_ABORT: $*" >&2
  exit 1
}

# ---- minos / quarantine pre-checks (no system changes) ----
ver_max() {
  printf '%s\n' "$@" | "$SORT_BIN" -V | /usr/bin/tail -n 1
}

ver_ge() {
  [ "$(ver_max "$1" "$2")" = "$1" ]
}

# Read LC_BUILD_VERSION from a thin 64-bit Mach-O using macOS base tools.
# Supports LC_VERSION_MIN_MACOSX for older binaries. Reject malformed,
# unsupported or non-macOS files instead of guessing a minimum version.
macho_word() {
  /usr/bin/od -An -tu4 -j "$2" -N 4 "$1" 2>/dev/null | /usr/bin/tr -d '[:space:]'
}

macho_minos_fallback() {
  local file=$1 size magic ncmds cmdbytes offset limit i cmd cmdsize platform packed major minor patch
  size=$(/usr/bin/stat -f %z "$file" 2>/dev/null) || return 1
  [[ "$size" =~ ^[0-9]+$ ]] && [ "$size" -ge 32 ] || return 1
  magic=$(macho_word "$file" 0)
  [ "$magic" = "4277009103" ] || return 1
  ncmds=$(macho_word "$file" 16); cmdbytes=$(macho_word "$file" 20)
  [[ "$ncmds" =~ ^[0-9]+$ && "$cmdbytes" =~ ^[0-9]+$ ]] || return 1
  [ "$ncmds" -le 4096 ] && [ "$cmdbytes" -le $((size - 32)) ] || return 1
  offset=32; limit=$((32 + cmdbytes))
  for ((i=0; i<ncmds; i++)); do
    [ $((offset + 8)) -le "$limit" ] || return 1
    cmd=$(macho_word "$file" "$offset")
    cmdsize=$(macho_word "$file" $((offset + 4)))
    [[ "$cmd" =~ ^[0-9]+$ && "$cmdsize" =~ ^[0-9]+$ ]] || return 1
    [ "$cmdsize" -ge 8 ] && [ $((offset + cmdsize)) -le "$limit" ] || return 1
    if [ "$cmd" -eq 50 ]; then
      [ "$cmdsize" -ge 24 ] || return 1
      platform=$(macho_word "$file" $((offset + 8)))
      [ "$platform" = "1" ] || return 1
      packed=$(macho_word "$file" $((offset + 12)))
    elif [ "$cmd" -eq 36 ]; then
      [ "$cmdsize" -ge 16 ] || return 1
      packed=$(macho_word "$file" $((offset + 8)))
    else
      offset=$((offset + cmdsize)); continue
    fi
    [[ "$packed" =~ ^[0-9]+$ ]] || return 1
    major=$(((packed >> 16) & 65535)); minor=$(((packed >> 8) & 255)); patch=$((packed & 255))
    if [ "$patch" -eq 0 ]; then printf '%s.%s\n' "$major" "$minor"
    else printf '%s.%s.%s\n' "$major" "$minor" "$patch"; fi
    return 0
  done
  return 1
}

minos_of() {
  local file=$1 value=""
  [ -f "$file" ] || die_preflight "minos target missing: $file"
  if [ -x "$VTOOL_BIN" ]; then
    value=$("$VTOOL_BIN" -show-build "$file" 2>/dev/null | /usr/bin/awk '/minos/{print $2; exit}') || value=""
  fi
  if [ -z "$value" ]; then
    value=$(macho_minos_fallback "$file") || die_preflight "could not read minos from $file"
  fi
  [[ "$value" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || die_preflight "invalid minos in $file"
  printf '%s\n' "$value"
}

plist_minos_of() {
  local file=$1 value
  [ -f "$file" ] || die_preflight "Info.plist missing: $file"
  value=$("$PLUTIL_BIN" -extract LSMinimumSystemVersion raw -- "$file" 2>/dev/null || true)
  [ -n "$value" ] || die_preflight "LSMinimumSystemVersion missing in $file"
  printf '%s\n' "$value"
}

# Payload only: App bundle (covers Helper and backend inside it), plist, and
# this installer. Never recursively clear the running App bundle, which may be
# inside a read-only AppTranslocation directory.
quarantine_payload_roots() {
  printf '%s\n' "$HELPER_SRC"
  printf '%s\n' "$BACKEND_SRC"
  [ -f "$PLIST_SRC" ] && printf '%s\n' "$PLIST_SRC"
  return 0
}

cleanup_quarantine_stage() {
  [ -n "$QUARANTINE_STAGE_DIR" ] || return 0
  case "$QUARANTINE_STAGE_DIR" in
    "${TMPDIR:-/tmp}"/mra-payload-stage.*)
      "$RM_BIN" -rf "$QUARANTINE_STAGE_DIR"
      ;;
  esac
  QUARANTINE_STAGE_DIR=""
}

stage_quarantined_payload() {
  QUARANTINE_STAGE_DIR=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/mra-payload-stage.XXXXXX") \
    || die_preflight "unable to create private payload stage"
  trap cleanup_quarantine_stage EXIT
  /bin/cp -p "$HELPER_SRC" "$QUARANTINE_STAGE_DIR/mra-helper" \
    || die_preflight "unable to stage quarantined Helper"
  /bin/cp -p "$BACKEND_SRC" "$QUARANTINE_STAGE_DIR/direct_rid_dfu" \
    || die_preflight "unable to stage quarantined backend"
  /bin/cp -p "$PLIST_SRC" "$QUARANTINE_STAGE_DIR/com.mra.devicecontrol.helper.plist" \
    || die_preflight "unable to stage quarantined plist"
  chmod 755 "$QUARANTINE_STAGE_DIR/mra-helper" "$QUARANTINE_STAGE_DIR/direct_rid_dfu"
  chmod 644 "$QUARANTINE_STAGE_DIR/com.mra.devicecontrol.helper.plist"
  HELPER_SRC="$QUARANTINE_STAGE_DIR/mra-helper"
  BACKEND_SRC="$QUARANTINE_STAGE_DIR/direct_rid_dfu"
  PLIST_SRC="$QUARANTINE_STAGE_DIR/com.mra.devicecontrol.helper.plist"
  if ! check_file "$HELPER_SRC" "$EXPECTED_HELPER" staged-helper \
     || ! check_file "$BACKEND_SRC" "$EXPECTED_BACKEND" staged-backend \
     || ! check_file "$PLIST_SRC" "$EXPECTED_PLIST" staged-plist; then
    cleanup_quarantine_stage
    die_preflight "staged payload hash verification failed"
  fi
  if ! "$CODESIGN_BIN" --verify --strict "$HELPER_SRC" \
     || ! "$CODESIGN_BIN" --verify --strict "$BACKEND_SRC" \
     || ! "$PLUTIL_BIN" -lint "$PLIST_SRC"; then
    cleanup_quarantine_stage
    die_preflight "staged payload signature verification failed"
  fi
  quarantine_clear_scoped "$QUARANTINE_STAGE_DIR" \
    || { cleanup_quarantine_stage; die_preflight "failed to clear quarantine on private payload stage"; }
  if [ -n "$(check_quarantine_remaining)" ]; then
    cleanup_quarantine_stage
    die_preflight "quarantine remains on private payload stage"
  fi
  echo "QUARANTINE_STAGED_PAYLOAD=YES"
  echo "STAGED_PAYLOAD_VERIFIED=YES"
}

check_minos() {
  local app_minos helper_minos backend_minos plist_minos effective host_os
  app_minos=$(minos_of "$APP_BIN")
  helper_minos=$(minos_of "$HELPER_SRC")
  backend_minos=$(minos_of "$BACKEND_SRC")
  plist_minos=$(plist_minos_of "$APP_INFO")
  effective=$(ver_max "$app_minos" "$helper_minos" "$backend_minos")
  host_os=$("$SW_VERS_BIN" -productVersion)
  echo "MINOS_APP=$app_minos"
  echo "MINOS_HELPER=$helper_minos"
  echo "MINOS_BACKEND=$backend_minos"
  echo "MINOS_PLIST=$plist_minos"
  echo "MINOS_EFFECTIVE=$effective"
  echo "HOST_OS=$host_os"
  if [ "$plist_minos" != "$effective" ]; then
    echo "MINOS_MISMATCH"
    die_preflight "Info.plist LSMinimumSystemVersion ($plist_minos) must equal the highest bundled minos ($effective)"
  fi
  if ! ver_ge "$host_os" "$effective"; then
    echo "STOP_UNSUPPORTED_OS"
    die_preflight "host macOS $host_os is below required $effective"
  fi
  echo "MINOS_CONSISTENT=YES"
}

check_signatures() {
  "$CODESIGN_BIN" --verify --strict "$HELPER_SRC"
  "$CODESIGN_BIN" --verify --strict "$BACKEND_SRC"
  # Finder can attach metadata that strict codesign refuses even though the
  # sealed content is unchanged. Do not alter the user's app or its quarantine:
  # retry verification only on a private temporary copy with those two xattrs
  # removed. A bad code signature must still fail the strict verification.
  local app_verify_output verify_dir verify_rc
  if app_verify_output=$("$CODESIGN_BIN" --verify --strict --deep "$APP_DIR" 2>&1); then
    :
  elif [[ "$app_verify_output" == *"resource fork, Finder information, or similar detritus not allowed"* ]]; then
    verify_dir=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/mra-app-verify.XXXXXX")
    if ! /usr/bin/ditto "$APP_DIR" "$verify_dir/app.app"; then
      /bin/rm -rf "$verify_dir"
      die_preflight "unable to copy App for signature verification"
    fi
    "$XATTR_BIN" -dr com.apple.FinderInfo "$verify_dir/app.app" 2>/dev/null || true
    "$XATTR_BIN" -dr com.apple.ResourceFork "$verify_dir/app.app" 2>/dev/null || true
    verify_rc=0
    "$CODESIGN_BIN" --verify --strict --deep "$verify_dir/app.app" || verify_rc=$?
    /bin/rm -rf "$verify_dir"
    [ "$verify_rc" -eq 0 ] || die_preflight "App signature verification failed"
    echo "SIGNATURE_METADATA_COPY_VERIFIED=YES"
  else
    printf '%s\n' "$app_verify_output" >&2
    die_preflight "App signature verification failed"
  fi
  "$PLUTIL_BIN" -lint "$PLIST_SRC"
  "$PLUTIL_BIN" -lint "$APP_INFO"
  echo "SIGNATURE_OK"
}

is_known_triplet() {
  local h=$1 b=$2 p=$3
  if [ "$h" = "$EXPECTED_HELPER" ] && [ "$b" = "$EXPECTED_BACKEND" ] && [ "$p" = "$EXPECTED_PLIST" ]; then
    return 0
  fi
  if [ "$h" = "$EXPECTED_R75_HELPER" ] && [ "$b" = "$EXPECTED_R75_BACKEND" ] && [ "$p" = "$EXPECTED_OLD_PLIST" ]; then
    return 0
  fi
  if [ "$h" = "$EXPECTED_OLD_HELPER" ] && [ "$b" = "$EXPECTED_OLD_BACKEND" ] && [ "$p" = "$EXPECTED_OLD_PLIST" ]; then
    return 0
  fi
  if [ "$h" = "$EXPECTED_OLD_HELPER_2" ] && [ "$b" = "$EXPECTED_OLD_BACKEND" ] && [ "$p" = "$EXPECTED_OLD_PLIST" ]; then
    return 0
  fi
  if [ "$h" = "$EXPECTED_R11_31_18_HELPER" ] && [ "$b" = "$EXPECTED_BACKEND" ] && [ "$p" = "$EXPECTED_PLIST" ]; then
    return 0
  fi
  if [ "$h" = "$EXPECTED_T1205Z_HELPER" ] && [ "$b" = "$EXPECTED_OLD_BACKEND_T1205Z" ] && [ "$p" = "$EXPECTED_OLD_PLIST" ]; then
    return 0
  fi
  if [ "$h" = "$EXPECTED_T1306Z_HELPER" ] && [ "$b" = "$EXPECTED_OLD_BACKEND_T1205Z" ] && [ "$p" = "$EXPECTED_OLD_PLIST" ]; then
    return 0
  fi
  if [ "$h" = "$EXPECTED_R75_HELPER" ] && [ "$b" = "$EXPECTED_OLD_BACKEND_2" ] && [ "$p" = "$EXPECTED_OLD_PLIST" ]; then
    return 0
  fi
  if [ "$h" = "$EXPECTED_R75_HELPER" ] && [ "$b" = "$EXPECTED_OLD_BACKEND_3" ] && [ "$p" = "$EXPECTED_OLD_PLIST" ]; then
    return 0
  fi
  return 1
}

check_existing_install() {
  local present=0 h b p
  [ -e "$HELPER_DST" ] && present=1
  [ -e "$BACKEND_DST" ] && present=1
  [ -e "$PLIST_DST" ] && present=1
  if [ "$present" -eq 0 ]; then
    echo "EXISTING_INSTALL=NONE"
    HAD_PREVIOUS_INSTALL=0
    return 0
  fi
  # 旧版/残留清理（R7.2）：只要路径属于本产品的固定受管位置，
  # 即使哈希与当前版不同、或缺少某个组件，也必须允许 bootout + 原地替换/修复。
  # 只有「待安装载荷」才做哈希 pin 校验（见 candidate-helper/candidate-backend）。
  if [ ! -f "$HELPER_DST" ] || [ ! -f "$BACKEND_DST" ] || [ ! -f "$PLIST_DST" ]; then
    echo "EXISTING_INSTALL=INCOMPLETE"
    [ -f "$HELPER_DST" ] || echo "EXISTING_MISSING=helper"
    [ -f "$BACKEND_DST" ] || echo "EXISTING_MISSING=backend"
    [ -f "$PLIST_DST" ] || echo "EXISTING_MISSING=plist"
    HAD_PREVIOUS_INSTALL=1
    return 0
  fi
  h=$(sha "$HELPER_DST")
  b=$(sha "$BACKEND_DST")
  p=$(sha "$PLIST_DST")
  echo "EXISTING_HELPER=$h"
  echo "EXISTING_BACKEND=$b"
  echo "EXISTING_PLIST=$p"
  if ! is_known_triplet "$h" "$b" "$p"; then
    # 任意旧版本（哈希不在已知清单）也允许升级/修复：记录用于审计，绝不拒绝。
    echo "EXISTING_INSTALL=UNKNOWN_VERSION"
    HAD_PREVIOUS_INSTALL=1
    return 0
  fi
  echo "EXISTING_INSTALL=KNOWN"
  HAD_PREVIOUS_INSTALL=1
}

# 离线测试专用：只做“已安装集合分类”，不触碰系统（R7.2）。
# 生产流程永不设置该变量；它只用于验证旧版/残留安装不会被哈希 pin 拒绝。
if [ "${MRA_CLASSIFY_ONLY:-0}" = "1" ]; then
  echo "=== CLASSIFY_ONLY ==="
  check_existing_install
  echo "CLASSIFY_ONLY_DONE"
  exit 0
fi

check_quarantine() {
  local roots root p
  QUARANTINE_FOUND=0
  QUARANTINE_PATHS=""
  roots=$(quarantine_payload_roots)
  while IFS= read -r root; do
    [ -n "$root" ] || continue
    while IFS= read -r p; do
      [ -n "$p" ] || continue
      echo "QUARANTINE_DETECTED=$p"
      QUARANTINE_FOUND=1
      if [ -n "$QUARANTINE_PATHS" ]; then
        QUARANTINE_PATHS="$QUARANTINE_PATHS
$p"
      else
        QUARANTINE_PATHS="$p"
      fi
    done < <(quarantine_scan "$root" || true)
  done <<< "$roots"
  if [ "$QUARANTINE_FOUND" -eq 0 ]; then
    echo "QUARANTINE_DETECTED=NONE"
    echo "QUARANTINE_CLEARED=NO"
    return 0
  fi
  echo "QUARANTINE_CLEARED=NO"
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "DRY_RUN_QUARANTINED=YES"
    echo "STOP_QUARANTINED_PACKAGE"
    die_preflight "quarantine present; dry-run reports only and does not clear xattrs"
  fi
  local answer=""
  if [ "${MRA_QUARANTINE_CONFIRM:-}" = "yes" ]; then
    answer="yes"
  elif [ "${MRA_GUI_APPROVED_QUARANTINE:-}" = "1" ]; then
    # R7.4: App 的「安装并授权」已获得用户明确点击、即将弹出系统管理员框，
    # 且候选载荷 SHA-256 pin 已在此前全部通过 → 允许跳过 TTY 交互确认。
    # CLI 直接无参数运行时仍保留原 TTY 保护。
    echo "GUI_APPROVED_QUARANTINE=YES"
    answer="yes"
  elif [ ! -t 0 ]; then
    echo "STOP_QUARANTINED_PACKAGE"
    die_preflight "quarantine present and no TTY for confirmation; no system files were copied"
  else
    echo "检测到 com.apple.quarantine。哈希和签名校验已完成。"
    echo "是否只清除当前部署目录的 quarantine？不会修改 Gatekeeper、AMFI、spctl 或 SIP。"
    if ! read -r -p "输入 yes 继续，其他取消: " answer; then
      echo "STOP_QUARANTINED_PACKAGE"
      die_preflight "quarantine confirmation failed; no system files were copied"
    fi
  fi
  case "$answer" in
    y|Y|yes|YES) ;;
    *)
      echo "STOP_QUARANTINED_PACKAGE"
      die_preflight "quarantine not confirmed; no system files were copied"
      ;;
  esac
  # Never modify the running App bundle. AppTranslocation can make it
  # read-only even for root. Install from a private, verified payload copy.
  stage_quarantined_payload
  if [ -n "$(check_quarantine_remaining)" ]; then
    echo "QUARANTINE_CLEAR_FAILED"
    echo "STOP_QUARANTINED_PACKAGE"
    die_preflight "quarantine still present after scoped clear"
  fi
  echo "QUARANTINE_APPROVAL=${MRA_GUI_APPROVED_QUARANTINE:+gui}${MRA_QUARANTINE_CONFIRM:+tty}"
  echo "QUARANTINE_CLEARED=YES"
}

check_quarantine_remaining() {
  local roots root
  roots=$(quarantine_payload_roots)
  while IFS= read -r root; do
    [ -n "$root" ] || continue
    quarantine_scan "$root"
  done <<< "$roots"
}

check_file() {
  local file=$1 expected=$2 label=$3
  [ -f "$file" ] || die_preflight "$label missing: $file"
  local actual; actual=$(sha "$file")
  echo "HASH $label $actual"
  [ "$actual" = "$expected" ] || die_preflight "$label hash mismatch (expected $expected)"
}

cleanup_stale_socket() {
  if [ -S "$SOCKET" ] && ! socket_has_listener; then
    echo "removing stale socket without listener: $SOCKET"
    "$RM_BIN" -f "$SOCKET"
  fi
}

wait_absent() {
  local deadline=$((SECONDS + ABSENT_TIMEOUT))
  local initial_pid; initial_pid=$(pid_of_service || true)
  while [ "$SECONDS" -lt "$deadline" ]; do
    local exists=0 live_pids
    service_exists && exists=1
    live_pids=$(helper_process_pids || true)
    if [ -n "${initial_pid:-}" ] && kill -0 "$initial_pid" 2>/dev/null; then
      :
    elif [ "$exists" -eq 0 ] && [ -z "$live_pids" ]; then
      return 0
    fi
    sleep 0.2
  done
  echo "DELETE_ABORTED_SERVICE_STILL_RUNNING"
  return 1
}

wait_socket_released() {
  local deadline=$((SECONDS + ABSENT_TIMEOUT))
  while [ "$SECONDS" -lt "$deadline" ]; do
    if ! socket_has_listener; then return 0; fi
    sleep 0.2
  done
  echo "DELETE_ABORTED_SOCKET_STILL_LISTENING"
  return 1
}

wait_ready() {
  local deadline=$((SECONDS + READY_TIMEOUT))
  local out
  while [ "$SECONDS" -lt "$deadline" ]; do
    out=$(service_print || true)
    if printf '%s\n' "$out" | grep -q 'state = running' \
       && printf '%s\n' "$out" | grep -q 'pid = ' \
       && socket_has_listener; then
      echo "SERVICE_READY"
      printf '%s\n' "$out" | grep -E 'state =|pid =|program =' | head -5
      return 0
    fi
    sleep 0.2
  done
  return 1
}

log_failure_context() {
  [ "$FAILURE_LOGGED" -eq 1 ] && return 0
  FAILURE_LOGGED=1
  mkdir -p "$RECORD_DIR"
  FAIL_LOG="$RECORD_DIR/install-failure-$(date +%Y%m%dT%H%M%S).log"
  {
    echo "=== install/rollback failure $(date '+%F %T %z') ==="
    echo "service: $LABEL"
    echo "socket: $SOCKET"
    echo "--- launchctl print ---"
    service_print || true
    echo "--- launchd/AMFI/syspolicyd excerpt ---"
    log show --last 5m --style compact --predicate \
      'process == "launchd" OR process == "amfid" OR process == "syspolicyd" OR eventMessage CONTAINS[c] "com.mra.devicecontrol.helper"' \
      2>/dev/null | tail -160 || true
  } >"$FAIL_LOG" 2>&1 || true
  echo "failure log: $FAIL_LOG"
}

rollback_evidence() {
  local result=$1
  mkdir -p "$RECORD_DIR"
  local rec="$RECORD_DIR/rollback-$(date +%Y%m%dT%H%M%S).txt"
  {
    echo "=== rollback $result $(date '+%F %T %z') ==="
    echo "label: $LABEL"
    service_print || true
    echo "helper sha: $(sha "$HELPER_DST" 2>/dev/null || echo MISSING)"
    echo "backend sha: $(sha "$BACKEND_DST" 2>/dev/null || echo MISSING)"
    echo "plist sha: $(sha "$PLIST_DST" 2>/dev/null || echo MISSING)"
    echo "--- codesign ---"
    "$CODESIGN_BIN" -dvvv "$HELPER_DST" 2>&1 | grep -E 'Identifier|TeamIdentifier|CDHash' || true
    echo "--- socket ---"
    [ -S "$SOCKET" ] && echo "socket exists" || echo "socket missing"
  } >"$rec" 2>&1 || true
  echo "rollback evidence: $rec"
}

snapshot_existing_install() {
  if [ "$HAD_PREVIOUS_INSTALL" -ne 1 ]; then
    echo "SNAPSHOT=NONE"
    return 0
  fi
  [ -n "$RUN_SNAPSHOT_DIR" ] || { echo "SNAPSHOT=NONE"; return 0; }
  # 残留安装可能缺文件：只快照存在的部分，缺失不算失败（R7.2）。
  # P0-2：每个快照文件写 .sha256 旁证，回滚前重新校验。
  snapshot_one() {
    local src=$1 name=$2 mode=$3
    [ -f "$src" ] || return 0
    "$INSTALL_BIN" -m "$mode" "$src" "$RUN_SNAPSHOT_DIR/$name" || return 0
    sha "$RUN_SNAPSHOT_DIR/$name" > "$RUN_SNAPSHOT_DIR/$name.sha256"
  }
  snapshot_one "$HELPER_DST" com.mra.devicecontrol.helper 0755
  snapshot_one "$BACKEND_DST" com.mra.direct_rid_dfu 0755
  snapshot_one "$PLIST_DST" com.mra.devicecontrol.helper.plist 0644
  echo "SNAPSHOT=$RUN_SNAPSHOT_DIR"
}

payload_service_is_clean() {
  if service_exists; then
    echo "DELETE_ABORTED_SERVICE_STILL_RUNNING"
    return 1
  fi
  if [ -n "$(helper_process_pids || true)" ]; then
    echo "DELETE_ABORTED_PROCESS_STILL_RUNNING"
    return 1
  fi
  if socket_has_listener; then
    echo "DELETE_ABORTED_SOCKET_STILL_LISTENING"
    return 1
  fi
  return 0
}

safe_delete_expected_payload() {
  if ! payload_service_is_clean; then
    echo "NO_FILES_DELETED"
    return 1
  fi
  local p
  for p in "$HELPER_DST" "$BACKEND_DST" "$PLIST_DST"; do
    [ -e "$p" ] || continue
    if [ -L "$p" ] || [ ! -f "$p" ]; then
      echo "STOP_UNMANAGED_PATH=$p"
      echo "NO_FILES_DELETED"
      return 1
    fi
    echo "ROLLBACK_DELETE=$p sha=$(sha "$p")"
    "$RM_BIN" -f "$p"
  done
  return 0
}

perform_rollback() {
  if [ "$ROLLBACK_RUNNING" -eq 1 ] || [ "$ROLLBACK_DONE" -eq 1 ]; then
    return 1
  fi
  ROLLBACK_RUNNING=1
  set +e
  echo "=== ROBUST ROLLBACK ==="
  local ok=1

  "$LAUNCHCTL_BIN" bootout "system/$LABEL" 2>/dev/null || true

  if ! wait_absent; then
    echo "ROLLBACK_FAILED: label still present or real process still alive" >&2
    echo "NO_FILES_DELETED"
    ok=0
  fi
  if [ "$ok" -eq 1 ] && ! wait_socket_released; then
    echo "ROLLBACK_FAILED: old socket still has a listener" >&2
    echo "NO_FILES_DELETED"
    ok=0
  fi
  if [ "$ok" -eq 1 ] && ! payload_service_is_clean; then
    echo "ROLLBACK_FAILED: service not fully stopped; refusing to copy or delete" >&2
    echo "NO_FILES_DELETED"
    ok=0
  fi
  [ "$ok" -eq 1 ] && cleanup_stale_socket

  if [ "$ok" -eq 1 ]; then
    local snap_ok=1 snap
    if [ -n "$RUN_SNAPSHOT_DIR" ]; then
      for snap in com.mra.devicecontrol.helper com.mra.direct_rid_dfu com.mra.devicecontrol.helper.plist; do
        [ -f "$RUN_SNAPSHOT_DIR/$snap" ] || continue
        if [ ! -f "$RUN_SNAPSHOT_DIR/$snap.sha256" ] \
           || [ "$(sha "$RUN_SNAPSHOT_DIR/$snap")" != "$(cat "$RUN_SNAPSHOT_DIR/$snap.sha256")" ]; then
          echo "ROLLBACK_SNAPSHOT_TAMPERED=$snap" >&2
          snap_ok=0
        fi
      done
    else
      snap_ok=0
    fi
    [ "$snap_ok" -eq 1 ] || { echo "ROLLBACK_SNAPSHOT_REJECTED" >&2; ok=0; }
    if [ "$ok" -eq 1 ] && [ -f "$PACKAGE_BACKUP/com.mra.devicecontrol.helper" ] \
       && [ -f "$PACKAGE_BACKUP/com.mra.direct_rid_dfu" ] \
       && [ -f "$PACKAGE_BACKUP/com.mra.devicecontrol.helper.plist" ]; then
      "$INSTALL_BIN" -o root -g wheel -m 755 "$PACKAGE_BACKUP/com.mra.devicecontrol.helper" "$HELPER_DST" || ok=0
      "$INSTALL_BIN" -o root -g wheel -m 755 "$PACKAGE_BACKUP/com.mra.direct_rid_dfu" "$BACKEND_DST" || ok=0
      "$INSTALL_BIN" -o root -g wheel -m 644 "$PACKAGE_BACKUP/com.mra.devicecontrol.helper.plist" "$PLIST_DST" || ok=0
      if [ "$ok" -eq 1 ]; then
        if ! "$LAUNCHCTL_BIN" bootstrap system "$PLIST_DST"; then
          echo "ROLLBACK_FAILED: bootstrap of snapshotted plist failed" >&2
          ok=0
        elif ! wait_ready; then
          echo "ROLLBACK_FAILED: restored service not running with PID/socket" >&2
          ok=0
        fi
      fi
    else
      echo "ROLLBACK_FRESH_INSTALL: no package-local snapshot; deleting only this payload after stop"
      if ! safe_delete_expected_payload; then
        ok=0
      fi
    fi
  fi

  if [ "$ok" -eq 1 ]; then
    rollback_evidence SUCCESS
    echo "ROLLBACK_OK"
  else
    rollback_evidence FAILURE
    echo "ROLLBACK_FAILED" >&2
  fi
  ROLLBACK_DONE=1
  ROLLBACK_RUNNING=0
  set -e
  [ "$ok" -eq 1 ] && return 0 || return 1
}

on_err() {
  local rc=$?
  if [ "$ROLLBACK_RUNNING" -eq 1 ] || [ "$ROLLBACK_DONE" -eq 1 ]; then
    return "$rc"
  fi
  if [ "$ROLLBACK_ARMED" -eq 1 ]; then
    log_failure_context
    perform_rollback || rc=1
  fi
  cleanup_quarantine_stage
  exit "$rc"
}

on_exit() {
  local rc=$?
  trap - ERR EXIT
  if [ "$rc" -ne 0 ] && [ "$ROLLBACK_ARMED" -eq 1 ] && [ "$ROLLBACK_RUNNING" -eq 0 ] && [ "$ROLLBACK_DONE" -eq 0 ]; then
    log_failure_context
    perform_rollback || rc=1
  fi
  cleanup_quarantine_stage
  exit "$rc"
}

run_preflight() {
  echo "=== PREFLIGHT ==="
  echo "package_dir=$HERE"
  echo "app_dir=$APP_DIR"
  echo "record_dir=$RECORD_DIR"
  echo "BACKUP_DIR_DEPENDENCY=NO"
  [ -d "$APP_DIR" ] || die_preflight "App missing: $APP_DIR"
  [ -f "$APP_BIN" ] || die_preflight "App executable missing: $APP_BIN"
  [ -f "$APP_INFO" ] || die_preflight "Info.plist missing: $APP_INFO"
  echo "--- hash ---"
  check_file "$HELPER_SRC" "$EXPECTED_HELPER" candidate-helper
  check_file "$BACKEND_SRC" "$EXPECTED_BACKEND" candidate-backend
  check_file "$PLIST_SRC" "$EXPECTED_PLIST" candidate-plist
  echo "--- signature ---"
  check_signatures
  echo "--- minos ---"
  check_minos
  echo "--- record dir ---"
  prepare_record_dir
  echo "--- existing install (read-only) ---"
  check_existing_install
  echo "--- quarantine lib (P0-1) ---"
  load_verified_quarantine_lib
  echo "--- quarantine ---"
  check_quarantine
  echo "preflight OK"
}

run_install() {
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "=== DRY RUN: no launchctl/system changes ==="
    echo "would snapshot existing known install into $PACKAGE_BACKUP (not 0.2.1 BACKUP_DIR)"
    echo "would arm EXIT/ERR rollback before bootout"
    echo "would bootout: $LABEL"
    echo "would wait absent/process exit/socket release ${ABSENT_TIMEOUT}s"
    echo "would install: $HELPER_DST"
    echo "would install: $BACKEND_DST"
    echo "would install: $PLIST_DST"
    echo "would verify installed hashes/codesign/plutil"
    echo "would bootstrap once and wait ${READY_TIMEOUT}s"
    echo "on failure: log to $RECORD_DIR, robust rollback from package-local snapshot or safe delete, no retry"
    echo "DRY_RUN_OK"
    exit 0
  fi

  if using_system_destinations; then
    [ "$(id -u)" -eq 0 ] || die_preflight "run as root: sudo $0"
  elif [ "${MRA_TEST_HARNESS:-0}" != "1" ]; then
    die_preflight "refusing to install to non-system destinations without MRA_TEST_HARNESS=1"
  fi

  prepare_destination_directories

  ROLLBACK_ARMED=1
  trap on_err ERR
  trap on_exit EXIT

  mkdir -p "$RECORD_DIR"
  snapshot_existing_install
  service_print > "$RECORD_DIR/launchctl-preinstall-$(date +%Y%m%dT%H%M%S).txt" 2>&1 || true

  echo "=== BOOTOUT ==="
  "$LAUNCHCTL_BIN" bootout "system/$LABEL" 2>/dev/null || true
  if ! wait_absent; then
    log_failure_context
    exit 1
  fi
  echo "service absent"
  if ! wait_socket_released; then
    log_failure_context
    exit 1
  fi
  cleanup_stale_socket
  echo "socket released"

  # R7.3: 已安装副本可能继承 com.apple.quarantine（Hardened Runtime + 未公证分发），
# 会在 launchd 启动前被 Gatekeeper 拦下。这里只清除**已安装副本**的隔离属性，
# 不影响包内原始载荷的 SHA-256 pin（校验在拷贝前已完成，xattr 不改变文件内容哈希）。
clear_installed_quarantine() {
  local p
  for p in "$HELPER_DST" "$BACKEND_DST" "$PLIST_DST"; do
    [ -e "$p" ] || continue
    if "$XATTR_BIN" -p com.apple.quarantine "$p" >/dev/null 2>&1; then
      "$XATTR_BIN" -d com.apple.quarantine "$p" 2>/dev/null || true
      echo "QUARANTINE_CLEARED_ON_INSTALLED=$p"
    fi
  done
}
echo "=== COPY ==="
  if using_system_destinations; then
    "$INSTALL_BIN" -o root -g wheel -m 755 "$HELPER_SRC" "$HELPER_DST"
    "$INSTALL_BIN" -o root -g wheel -m 755 "$BACKEND_SRC" "$BACKEND_DST"
    "$INSTALL_BIN" -o root -g wheel -m 644 "$PLIST_SRC" "$PLIST_DST"
  else
    "$INSTALL_BIN" -m 755 "$HELPER_SRC" "$HELPER_DST"
    "$INSTALL_BIN" -m 755 "$BACKEND_SRC" "$BACKEND_DST"
    "$INSTALL_BIN" -m 644 "$PLIST_SRC" "$PLIST_DST"
  fi

  echo "=== VERIFY INSTALLED PATHS ==="
  check_file "$HELPER_DST" "$EXPECTED_HELPER" installed-helper
  check_file "$BACKEND_DST" "$EXPECTED_BACKEND" installed-backend
  check_file "$PLIST_DST" "$EXPECTED_PLIST" installed-plist
  "$CODESIGN_BIN" --verify --strict "$HELPER_DST"
  "$CODESIGN_BIN" --verify --strict "$BACKEND_DST"
  "$PLUTIL_BIN" -lint "$PLIST_DST"
  echo "installed files verified"

  # 清掉已安装副本的隔离属性后再交给 launchd（R7.3）。
  clear_installed_quarantine

  echo "=== BOOTSTRAP (ONCE) ==="
  if ! "$LAUNCHCTL_BIN" bootstrap system "$PLIST_DST"; then
    log_failure_context
    exit 1
  fi
  if ! wait_ready; then
    log_failure_context
    exit 1
  fi

  echo "=== INSTALLED ==="
  echo "label: $LABEL"
  service_print | grep -E 'state =|pid =|program =' | head -5
  echo "helper CDHash:"
  "$CODESIGN_BIN" -dvvv "$HELPER_DST" 2>&1 | grep -E 'CDHash=' | head -1 || true
  echo "installed helper sha: $(sha "$HELPER_DST")"
  echo "installed backend sha: $(sha "$BACKEND_DST")"
  echo "installed plist sha: $(sha "$PLIST_DST")"
  # P0-2：成功路径先解除回滚武装，best-effort 写记录失败绝不触发回滚。
  ROLLBACK_ARMED=0
  RECORD="$RECORD_DIR/install-success-$(date +%Y%m%dT%H%M%S).txt"
  {
    echo "label: $LABEL"
    service_print || true
    echo "helper sha: $(sha "$HELPER_DST")"
    echo "backend sha: $(sha "$BACKEND_DST")"
    echo "plist sha: $(sha "$PLIST_DST")"
    "$CODESIGN_BIN" -dvvv "$HELPER_DST" 2>&1 | grep -E 'Identifier|TeamIdentifier|CDHash' || true
  } > "$RECORD" 2>/dev/null || echo "RECORD_WRITE_FAILED (install continues)"
  echo "record: $RECORD"
  ROLLBACK_ARMED=0
  echo "INSTALL_OK"
}

if [ "${MRA_SOURCE_ONLY:-0}" = "1" ]; then
  # 离线夹具（MRA_SOURCE_ONLY=1）会 source 本脚本再直接调用内部函数：
  # 此处完成一次带哈希校验的 quarantine 库装载（TeamIdentifier 检查跳过，
  # 因为夹具 App 不是用本机开发证书签名；生产入口绝不设置该变量）。
  MRA_ALLOW_UNSIGNED_TEST_APP="${MRA_ALLOW_UNSIGNED_TEST_APP:-1}" \
    load_verified_quarantine_lib
else
  run_preflight
  run_install
fi
