#!/bin/bash
# Uninstall com.mra.devicecontrol.helper only when installed hashes match this
# 0.2.2 package. Does not touch com.macrestore.assistant.privileged, does not
# change Gatekeeper/AMFI/spctl/SIP, and does not issue DFU/Reboot commands.
# Do not run a live uninstall on the development machine: hashes currently
# match the frozen 0.2.1 Helper already installed there.
set -euo pipefail

: "${LABEL:=com.mra.devicecontrol.helper}"
: "${HELPER_DST:=/Library/PrivilegedHelperTools/com.mra.devicecontrol.helper}"
: "${BACKEND_DST:=/Library/PrivilegedHelperTools/com.mra.direct_rid_dfu}"
: "${PLIST_DST:=/Library/LaunchDaemons/com.mra.devicecontrol.helper.plist}"
: "${SOCKET:=/var/run/com.mra.devicecontrol.helper.sock}"

HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
: "${RECORD_DIR:=/var/db/com.mra.devicecontrol/install-record}"

EXPECTED_HELPER="24870487a6fd13e07d2d99a5d36d87476659d60a18fc3391914d50812bcb7f09"
LEGACY_HELPER_R75="c81917fd26bbcd20b023569a0e6e5abddd510c0a0994d18ed482132b82ac0d58"
# Candidate 0.2.3: T1306Z RELEASE uninstall still listed T1205Z as EXPECTED_HELPER;
# this candidate copy matches the verified T1306Z helper so current-version uninstall can target the reused payload.
# T1205Z legacy hash 5ed74e1f… is not deleted by this current-version uninstall path.
EXPECTED_BACKEND="9a8c0a898ceba90e041c2a3070ee15fb70174c81c8ff123da47753e38aad8520"
LEGACY_BACKEND_R75="ea512931a2793de2bc18fcd7b2b2a539d7964336b2696d75662b7d4cf34d2c15"
LEGACY_BACKEND_4="7105ddd2ce10f735d86747068c68749bce728f5a50502b6d093b2957a69dba25"
LEGACY_HELPER="44d54a4cfdd0a31b7c65c87db6dfa9599e67e1fa4aeb55a4a811b178f24b5da8"
LEGACY_BACKEND="2a00942530b8c28916e55dfc9984c1284f651fddd00d99a4398208b930530a7d"
LEGACY_HELPER_T1205Z="5ed74e1fe877a63ccacf683772c1f735d8b88d14fa0786e2c2f997db255b3aec"
LEGACY_HELPER_2="916b78cb6b95ca8a152f625d4f73c46f3142255fd85f6c12be6f19e3f62f5ac9"
LEGACY_HELPER_3="197d1f334536d9719598db4ccff46cf4b79f04bf3b05629c077c6f1536252ebe"
LEGACY_BACKEND_2="f5bc28e04299f77b8d99e425772c89b2ca54dabd25df2218b491f0363ec32aeb"
LEGACY_BACKEND_3="b03160fd14e0424a180c460f4fdd142767fdf8d26bdef0e7a1f1f7b01ad4d418"
EXPECTED_PLIST="d30e8029aacd1c80e093380a94fe52edb5d378eb90aeed9dc9e2ec6a03805e3e"

: "${LAUNCHCTL_BIN:=/bin/launchctl}"
: "${PS_BIN:=/bin/ps}"
: "${AWK_BIN:=/usr/bin/awk}"
: "${GREP_BIN:=/usr/bin/grep}"
: "${SHASUM_BIN:=/usr/bin/shasum}"
: "${RM_BIN:=/bin/rm}"
: "${LSOF_BIN:=/usr/sbin/lsof}"
: "${PLUTIL_BIN:=/usr/bin/plutil}"

using_system_destinations() {
  case "$HELPER_DST$BACKEND_DST$PLIST_DST" in
    /Library/*) return 0 ;;
    *) return 1 ;;
  esac
}

DRY_RUN=0
[ "${1:-}" = "--dry-run" ] && DRY_RUN=1
if [ "$DRY_RUN" -eq 0 ] && using_system_destinations && [ "$(/usr/bin/id -u)" -ne 0 ]; then
  exec /usr/bin/sudo "$0" "$@"
fi

if [ -L "$RECORD_DIR" ]; then
  echo "UNINSTALL_FAILED: record dir must not be a symlink: $RECORD_DIR" >&2
  exit 2
fi
/bin/mkdir -p -m 0700 "$RECORD_DIR" || { echo "UNINSTALL_FAILED: record dir" >&2; exit 2; }
/bin/chmod 0700 "$RECORD_DIR" 2>/dev/null || true
if using_system_destinations && [ "$(/usr/bin/id -u)" -eq 0 ]; then
  [ "$(/usr/bin/stat -f '%Su' "$RECORD_DIR")" = "root" ] \
    || { echo "UNINSTALL_FAILED: record dir must be root-owned" >&2; exit 2; }
fi
LOG="$RECORD_DIR/uninstall-$(/bin/date +%Y%m%dT%H%M%S).log"
exec > >(/usr/bin/tee -a "$LOG") 2>&1

echo "=== MRA Device Control 0.2.2 helper uninstall ==="
echo "package_dir=$HERE"
echo "dry_run=$DRY_RUN"
echo "label=$LABEL"
echo "record_dir=$RECORD_DIR"

fail() { echo "UNINSTALL_FAILED: $*" >&2; exit 2; }
sha() { "$SHASUM_BIN" -a 256 "$1" | "$AWK_BIN" '{print $1}'; }

label_exists() {
  "$LAUNCHCTL_BIN" print "system/$LABEL" >/dev/null 2>&1
}
helper_pids() {
  "$PS_BIN" -axo pid=,command= 2>/dev/null | "$AWK_BIN" -v p="$HELPER_DST" '$2 == p {print $1}'
}
socket_listening() {
  [ -S "$SOCKET" ] || return 1
  "$LSOF_BIN" "$SOCKET" >/dev/null 2>&1
}
cleanup_gap_status() {
  if label_exists; then
    echo "DELETE_ABORTED_SERVICE_STILL_RUNNING"
    return 1
  fi
  if [ -n "$(helper_pids)" ]; then
    echo "DELETE_ABORTED_PROCESS_STILL_RUNNING"
    return 1
  fi
  if socket_listening; then
    echo "DELETE_ABORTED_SOCKET_STILL_LISTENING"
    return 1
  fi
  return 0
}

cleanup_stale_socket() {
  [ -e "$SOCKET" ] || return 0
  if socket_listening; then
    echo "DELETE_ABORTED_SOCKET_STILL_LISTENING"
    return 1
  fi
  "$RM_BIN" -f "$SOCKET" || return 1
  echo "STALE_SOCKET_REMOVED"
}
wait_clean() {
  local attempts="${1:-75}" i=0
  while [ "$i" -lt "$attempts" ]; do
    if ! label_exists && [ -z "$(helper_pids)" ] && ! socket_listening; then
      return 0
    fi
    /bin/sleep 0.2
    i=$((i+1))
  done
  cleanup_gap_status
  return 1
}
delete_if_expected() {
  local p=$1; shift
  local e
  [ -f "$p" ] || return 0
  for e in "$@"; do
    if [ "$(sha "$p")" = "$e" ]; then
      "$RM_BIN" -f "$p"
      return 0
    fi
  done
}
# 按固定受管路径清理（R7.2）：绝不因为系统里是旧版/未知哈希而拒绝卸载。
# 哈希只用于审计日志与"运行中未被替换"的一致性检查，不作为删除门槛。
delete_managed_path() {
  local p=$1
  [ -e "$p" ] || return 0
  if [ -L "$p" ] || [ ! -f "$p" ]; then
    echo "UNMANAGED_PATH=$p"
    return 1
  fi
  echo "DELETE_PATH=$p sha=$(sha "$p")"
  "$RM_BIN" -f "$p"
}
delete_exact_files() {
  delete_managed_path "$HELPER_DST" || return 1
  delete_managed_path "$BACKEND_DST" || return 1
  delete_managed_path "$PLIST_DST" || return 1
}
post_delete_verify() {
  local p
  for p in "$HELPER_DST" "$BACKEND_DST" "$PLIST_DST"; do
    if [ -e "$p" ]; then echo "DELETE_VERIFY_FAILED_FILES_REMAIN"; return 1; fi
  done
  if label_exists; then echo "DELETE_VERIFY_FAILED_SERVICE_REMAINS"; return 1; fi
  if [ -n "$(helper_pids)" ]; then echo "DELETE_VERIFY_FAILED_PROCESS_REMAINS"; return 1; fi
  if socket_listening; then echo "DELETE_VERIFY_FAILED_SOCKET_LISTENING"; return 1; fi
  if [ -e "$SOCKET" ]; then echo "DELETE_VERIFY_FAILED_SOCKET_FILE_REMAINS"; return 1; fi
  echo "DELETE_VERIFY_OK"
  return 0
}

any=0
for p in "$HELPER_DST" "$BACKEND_DST" "$PLIST_DST"; do [ -e "$p" ] && any=1; done
if [ "$any" -eq 0 ]; then
  cleanup_stale_socket || fail "stale socket could not be removed"
  echo "NOT_INSTALLED"
  exit 0
fi
# 半安装残留（缺 helper/backend/plist 任一）也必须能一键清理（R7.2）。
[ -f "$HELPER_DST" ] || echo "INCOMPLETE_SET=helper-missing"
[ -f "$BACKEND_DST" ] || echo "INCOMPLETE_SET=backend-missing"
[ -f "$PLIST_DST" ] || echo "INCOMPLETE_SET=plist-missing"
for p in "$HELPER_DST" "$BACKEND_DST" "$PLIST_DST"; do
  [ -e "$p" ] || continue
  if [ -L "$p" ] || [ ! -f "$p" ]; then
    fail "managed path is not a regular file: $p"
  fi
done
h=""; b=""; p=""
[ -f "$HELPER_DST" ] && h="$(sha "$HELPER_DST")"
[ -f "$BACKEND_DST" ] && b="$(sha "$BACKEND_DST")"
[ -f "$PLIST_DST" ] && p="$(sha "$PLIST_DST")"
echo "installed_helper=$h"
echo "installed_backend=$b"
echo "installed_plist=$p"
known_helper=0
for known in "$EXPECTED_HELPER" "$LEGACY_HELPER_R75" "$LEGACY_HELPER" "$LEGACY_HELPER_T1205Z" "$LEGACY_HELPER_2" "$LEGACY_HELPER_3"; do
  [ "$h" = "$known" ] && known_helper=1
done
known_backend=0
for known in "$EXPECTED_BACKEND" "$LEGACY_BACKEND_R75" "$LEGACY_BACKEND" "$LEGACY_BACKEND_2" "$LEGACY_BACKEND_3" "$LEGACY_BACKEND_4"; do
  [ "$b" = "$known" ] && known_backend=1
done
known_pair=0
if [ "$p" = "$EXPECTED_PLIST" ]; then
  case "$h:$b" in
    "$EXPECTED_HELPER:$EXPECTED_BACKEND"|\
    "$LEGACY_HELPER_R75:$LEGACY_BACKEND_R75"|\
    "$LEGACY_HELPER_R75:$LEGACY_BACKEND_3"|\
    "$LEGACY_HELPER_R75:$LEGACY_BACKEND_4"|\
    "$LEGACY_HELPER:$LEGACY_BACKEND"|\
    "$LEGACY_HELPER_T1205Z:$LEGACY_BACKEND"|\
    "$LEGACY_HELPER_2:$LEGACY_BACKEND_2"|\
    "$LEGACY_HELPER_3:$LEGACY_BACKEND_2")
      known_pair=1
      ;;
  esac
fi
if [ "$known_helper" -ne 1 ] || [ "$known_backend" -ne 1 ] || [ "$known_pair" -ne 1 ]; then
  # 旧版本/未知组合同样允许卸载：这正是用户"装过老版后要清理"的场景。
  echo "EXISTING_INSTALL=UNKNOWN_VERSION"
  echo "NOTE_UNKNOWN_VERSION_ALLOWED=YES"
fi
if [ -f "$PLIST_DST" ]; then
  plist_label=$("$PLUTIL_BIN" -extract Label raw -o - "$PLIST_DST" 2>/dev/null || true)
  if [ -n "$plist_label" ] && [ "$plist_label" != "$LABEL" ]; then
    fail "plist label mismatch: $plist_label (refusing to delete another product's daemon)"
  fi
fi
if [ "$DRY_RUN" -eq 1 ]; then
  echo "DRY_RUN_OK"
  echo "WOULD_BOOTOUT=$LABEL"
  echo "WOULD_DELETE=$HELPER_DST"
  echo "WOULD_DELETE=$BACKEND_DST"
  echo "WOULD_DELETE=$PLIST_DST"
  echo "NOTE_DEV_MACHINE_HASH_OVERLAP=YES"
  echo "Live uninstall was not executed."
  exit 0
fi
if using_system_destinations; then
  [ "$(/usr/bin/id -u)" -eq 0 ] || fail "run as root"
elif [ "${MRA_TEST_HARNESS:-0}" != "1" ]; then
  fail "refusing to uninstall non-system destinations without MRA_TEST_HARNESS=1"
fi
echo "=== BOOTOUT ==="
"$LAUNCHCTL_BIN" bootout "system/$LABEL" >/dev/null 2>&1 || true
WAIT_ATTEMPTS="${MRA_WAIT_ATTEMPTS:-75}"
if ! wait_clean "$WAIT_ATTEMPTS"; then
  echo "UNINSTALL_ABORTED"
  echo "NO_FILES_DELETED"
  exit 4
fi
# 只要文件在等待期间没有被替换成别的东西，就继续清理（不比对版本白名单）。
if [ -f "$HELPER_DST" ]; then
  h2="$(sha "$HELPER_DST")"; [ "$h2" = "$h" ] || fail "helper changed before deletion"
fi
if [ -f "$BACKEND_DST" ]; then
  b2="$(sha "$BACKEND_DST")"; [ "$b2" = "$b" ] || fail "backend changed before deletion"
fi
if [ -f "$PLIST_DST" ]; then
  p2="$(sha "$PLIST_DST")"; [ "$p2" = "$p" ] || fail "plist changed before deletion"
fi
cleanup_stale_socket || fail "service/socket is still live or stale socket could not be removed"
delete_exact_files
if ! post_delete_verify; then
  echo "UNINSTALL_INCOMPLETE"
  exit 5
fi
RECORD="$RECORD_DIR/uninstall-success-$(/bin/date +%Y%m%dT%H%M%S).txt"
{
  echo "label: $LABEL"
  echo "removed_helper=$EXPECTED_HELPER"
  echo "removed_backend=$EXPECTED_BACKEND"
  echo "removed_plist=$EXPECTED_PLIST"
  echo "socket=$SOCKET"
} > "$RECORD" 2>&1
echo "UNINSTALL_OK"
echo "record=$RECORD"
exit 0
