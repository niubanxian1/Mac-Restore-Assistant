#!/bin/zsh
set -euo pipefail

worktree="$(cd "$(dirname "$0")/.." && pwd)"
evidence_directory="${1:-}"

if [[ -z "$evidence_directory" ]]; then
  print -u2 "usage: $0 <new-or-empty-evidence-directory>"
  exit 2
fi

if [[ -e "$evidence_directory" ]] \
  && [[ -n "$(find "$evidence_directory" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then
  print -u2 "Evidence directory must be new or empty: $evidence_directory"
  exit 2
fi
mkdir -p "$evidence_directory"

# R11.31.4（P2-3）：门禁真隔离 HOME。
# R11.31.7（P0-A）：macOS 27 下 TMPDIR 不改变 FileManager.default.temporaryDirectory，
# 因此必须同时覆盖 5 个变量：
#   HOME / CFFIXED_USER_HOME / MRA_APPLICATION_SUPPORT_ROOT / MRA_TEMP_ROOT / MRA_TEST_LEASE_PATH
# 并在启动清理前断言「实际解析的目录路径与 (dev, ino)」全部位于本次沙箱内，
# 绝不只断言环境变量字符串。
real_home="${HOME:-}"
original_tmpdir="${TMPDIR:-/tmp}"
# 去掉尾部斜杠，避免出现 `T//mra-...` 形式的双斜杠（find -path 精确匹配会失效）。
original_tmpdir="${original_tmpdir%/}"
sandbox_root="$(mktemp -d "$original_tmpdir/mra-ui-candidate-root.XXXXXX")"
isolated_home="$sandbox_root/home"
isolated_tmp="$sandbox_root/tmp"
mkdir -p "$isolated_home/Library/Application Support/MRA_DeviceCapture_Prototype" \
  "$isolated_tmp" \
  "$isolated_tmp/mra-xctest-lease-gate"
export HOME="$isolated_home"
export CFFIXED_USER_HOME="$isolated_home"
export MRA_APPLICATION_SUPPORT_ROOT="$isolated_home/Library/Application Support/MRA_DeviceCapture_Prototype"
export MRA_TEMP_ROOT="$isolated_tmp"
# 路径同时满足 R11_30 租约隔离契约（TMPDIR 前缀 + mra-xctest-lease- 目录 + 权威文件名）。
export MRA_TEST_LEASE_PATH="$isolated_tmp/mra-xctest-lease-gate/MRA-Restore-Slot.lease"
export TMPDIR="$isolated_tmp"
export MRA_SANDBOX_ROOT="$sandbox_root"
export MRA_REQUIRE_SANDBOX=1

cleanup_isolated_home() {
  if [[ -n "${sandbox_root:-}" && -d "$sandbox_root" \
        && "$sandbox_root" == "${original_tmpdir}/mra-ui-candidate-root."* ]]; then
    rm -rf "$sandbox_root" 2>/dev/null || true
  fi
}
trap cleanup_isolated_home EXIT

# 真实目录 / (dev, ino) 断言：解析后的路径必须在沙箱 realpath 之下，且与沙箱同卷。
sandbox_real="$(cd "$sandbox_root" && pwd -P)"
sandbox_dev="$(stat -f '%d' "$sandbox_real")"
assert_sandbox_path() {
  # 注意：zsh 中 `path` 是绑定 PATH 的特殊数组，局部变量绝不能叫 path。
  local label="$1" target="$2" resolved dev ino
  if [[ ! -d "$target" ]]; then
    fail_gate "sandbox $label directory missing: $target"
    return
  fi
  resolved="$(cd "$target" && pwd -P)"
  case "$resolved" in
    "$sandbox_real"|"$sandbox_real"/*) ;;
    *) fail_gate "sandbox $label escapes sandbox: $resolved (root $sandbox_real)" ;;
  esac
  dev="$(stat -f '%d' "$resolved")"
  ino="$(stat -f '%i' "$resolved")"
  if [[ "$dev" != "$sandbox_dev" ]]; then
    fail_gate "sandbox $label on different volume: dev=$dev sandbox_dev=$sandbox_dev"
  fi
  if [[ "$ino" == "0" ]]; then
    fail_gate "sandbox $label inode unreadable"
  fi
  print -- "$label=$target" >> "$evidence_directory/sandbox-isolation.txt"
  print -- "  resolved=$resolved dev=$dev ino=$ino" >> "$evidence_directory/sandbox-isolation.txt"
}
write_sandbox_assertions() {
  assert_sandbox_path "HOME" "$HOME"
  assert_sandbox_path "CFFIXED_USER_HOME" "$CFFIXED_USER_HOME"
  assert_sandbox_path "MRA_APPLICATION_SUPPORT_ROOT" "$MRA_APPLICATION_SUPPORT_ROOT"
  assert_sandbox_path "MRA_TEMP_ROOT" "$MRA_TEMP_ROOT"
  assert_sandbox_path "MRA_TEST_LEASE_PATH_parent" "$(dirname "$MRA_TEST_LEASE_PATH")"
}
: > "$evidence_directory/sandbox-isolation.txt"
print -- "REAL_HOME=$real_home" >> "$evidence_directory/sandbox-isolation.txt"
print -- "SANDBOX_ROOT=$sandbox_root (real=$sandbox_real dev=$sandbox_dev)" >> "$evidence_directory/sandbox-isolation.txt"
print -- "TMPDIR=$TMPDIR" >> "$evidence_directory/sandbox-isolation.txt"
print -u2 "SANDBOX_ROOT=$sandbox_root"

# /var/folders 污染基线：只统计 MRA 相关条目，避免系统噪声。
varfolders_baseline="$evidence_directory/var-folders-baseline.txt"
varfolders_after="$evidence_directory/var-folders-after.txt"
snapshot_var_folders() {
  local target="$1"
  {
    # 沙箱自身（含其内部暂存）不算污染，显式剪枝后再找外部残留。
    /usr/bin/find "$original_tmpdir" -maxdepth 3 \
      -path "$sandbox_root" -prune -o -print 2>/dev/null
    /usr/bin/find /tmp -maxdepth 2 -name 'mra-*' 2>/dev/null
  } | /usr/bin/grep -E '/(MRA-Prewarm-|mra-xctest-lease-|mra-ui-candidate-|mra-prewarm-)' \
    | /usr/bin/grep -v "^${sandbox_root%/}" \
    | /usr/bin/sort > "$target" || true
}
snapshot_var_folders "$varfolders_baseline"

# P1（R11.24+）：门禁失败必须在落盘 test-summary.txt 之后以非零退出，
# 且单个 Swift 目标失败不得中断其余目标的执行与汇总。
gate_failed=0
gate_reasons=()
fail_gate() {
  print -u2 "GATE_FAIL: $1"
  gate_failed=1
  gate_reasons+=("$1")
}

# 启动清理前断言：实际解析路径必须在沙箱内。
write_sandbox_assertions

python3 -m unittest discover \
  -s "$worktree/tests" \
  -p 'test_*.py' \
  -v \
  2>&1 | tee "$evidence_directory/python.log" || fail_gate "python unittest exited non-zero"

swift test list \
  --package-path "$worktree/App" \
  --disable-build-manifest-caching \
  > "$evidence_directory/swift-test-list.log" \
  2>&1 || fail_gate "swift test list failed"

# 跨进程夹具：编译独立可执行文件，供真实两进程锁竞争测试使用。
lease_holder_source="$worktree/App/tools/lease-holder/main.swift"
if [[ -f "$lease_holder_source" ]]; then
  lease_holder_binary="$evidence_directory/mra-lease-holder"
  /usr/bin/swiftc -O \
    "$worktree/App/Sources/DeviceCapturePrototype/RestoreProcessLease.swift" \
    "$worktree/App/Sources/DeviceCapturePrototype/RestoreTransaction.swift" \
    "$lease_holder_source" \
    -o "$lease_holder_binary" || fail_gate "lease-holder build failed"
  export P1_LEASE_HOLDER="$lease_holder_binary"
fi

# 深度诊断子进程：在门禁内真实编译并签名，供 helper 契约矩阵真实执行（评审 F18）。
# 签名必须使用真实登录钥匙串，而门禁把 HOME 关进了沙箱；只在这一次构建命令上
# 恢复真实 HOME（构建产物仍在证据目录，测试数据仍全程隔离）。
deep_helper_path="$evidence_directory/mra-deep-restore-helper"
HOME="$real_home" CFFIXED_USER_HOME="$real_home" \
MRA_UI_CODESIGN_IDENTITY="${MRA_UI_CODESIGN_IDENTITY:--}" \
  "$worktree/scripts/build_deep_restore_helper.sh" \
  "$deep_helper_path" \
  "$worktree" \
  > "$evidence_directory/deep-helper-build.log" \
  2>&1 || fail_gate "deep helper build failed"
export MRA_DEEP_HELPER_PATH="$deep_helper_path"
# R10 prewarm runner tests use the same freshly built helper when available.
export MRA_R10_HELPER_PATH="$deep_helper_path"

: > "$evidence_directory/swift-full.log"
# R11.12: run each XCTest target serially. A single swift-test invocation
# started multiple xctest bundles concurrently and produced a cross-bundle
# XCTWaiter stall. The filter keeps every node and assertion intact.
swift_target_logs=()
for swift_target in \
  MRAHelperTests \
  MRA022AcceptanceTests \
  DeviceCapturePrototypeTests
do
  target_log="$evidence_directory/swift-target-$swift_target.log"
  swift_target_logs+=("$target_log")
  print "===== SWIFT TARGET: $swift_target =====" \
    | tee -a "$evidence_directory/swift-full.log"
  # 单个目标失败不影响其余目标继续跑：失败只记账，最终统一落盘并以非零退出。
  swift test \
    --package-path "$worktree/App" \
    --disable-build-manifest-caching \
    --no-parallel \
    --filter "$swift_target" \
    2>&1 | tee "$target_log" || fail_gate "swift target failed: $swift_target"
  cat "$target_log" >> "$evidence_directory/swift-full.log"
done

# 测试后再断言一次：路径未被替换/逃逸，且 /var/folders 无本任务新增 MRA 条目。
print -- "AFTER_TESTS" >> "$evidence_directory/sandbox-isolation.txt"
write_sandbox_assertions
snapshot_var_folders "$varfolders_after"
if ! /usr/bin/diff -u "$varfolders_baseline" "$varfolders_after" \
    > "$evidence_directory/var-folders-diff.txt" 2>&1; then
  fail_gate "var/folders gained new MRA temp entries during the gate"
fi

test_nodes="$(
  grep -Ec '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' \
    "$evidence_directory/swift-test-list.log" \
    || true
)"
executed_count=0
skipped_count=0
for target_log in "${swift_target_logs[@]}"; do
  read -r target_executed target_skipped <<< "$(
    awk '
      /^[[:space:]]*Executed [0-9]+ tests, with/ {
        if ($2 + 0 > executed) {
          executed = $2
          skipped = 0
          if ($5 ~ /^[0-9]+$/) { skipped = $5 }
        }
      }
      END { print executed + 0, skipped + 0 }
    ' "$target_log"
  )"
  executed_count=$((executed_count + target_executed))
  skipped_count=$((skipped_count + target_skipped))
done
failure_count="$(
  grep -Ec \
    'Executed [0-9]+ tests, with ([0-9]+ tests skipped and )?[1-9][0-9]* failures?' \
    "$evidence_directory/swift-full.log" \
    || true
)"

# R11.8: node count and actual xctest execution count are different facts;
# keep both in test-summary instead of forcing equality.
# The exact number of conditional skips depends on host tooling and the
# presence of the cross-process lease fixtures. Treat this as a ceiling, not
# an exact count: fewer skips are always acceptable, more is a gate failure.
max_skipped="${MRA_UI_EXPECTED_SKIPPED_TESTS:-24}"
if [[ "$skipped_count" -gt "$max_skipped" ]]; then
  fail_gate "unexpected skipped test count: maximum=$max_skipped actual=$skipped_count"
fi
if [[ -n "${MRA_UI_EXPECTED_SWIFT_TESTS:-}" ]] \
  && [[ "$test_nodes" != "$MRA_UI_EXPECTED_SWIFT_TESTS" ]]; then
  fail_gate "unexpected Swift test count: expected=$MRA_UI_EXPECTED_SWIFT_TESTS actual=$test_nodes"
fi
# 同时匹配单数 `1 failure` 与复数 `N failures`，且覆盖带/不带 skipped 的两种句式。
if [[ "$failure_count" != "0" ]]; then
  fail_gate "Swift tests reported failures: failure_lines=$failure_count"
fi

python_count="$(
  awk '/^Ran [0-9]+ tests? in / { print $2 }' \
    "$evidence_directory/python.log" \
    | tail -1
)"
python_result="$(
  grep -Eq '^OK$' "$evidence_directory/python.log" \
    && print OK \
    || print FAIL
)"
if [[ "$python_result" != "OK" ]]; then
  fail_gate "python tests did not report OK"
fi
if [[ -n "${MRA_UI_EXPECTED_PYTHON_TESTS:-}" ]] \
  && [[ "$python_count" != "$MRA_UI_EXPECTED_PYTHON_TESTS" ]]; then
  fail_gate "unexpected Python test count: expected=$MRA_UI_EXPECTED_PYTHON_TESTS actual=$python_count"
fi

if git -C "$worktree" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  git -C "$worktree" diff --check \
    > "$evidence_directory/git-diff-check.log" \
    2>&1
else
  printf '%s\n' \
    "SOURCE_SNAPSHOT_FROM_COMMIT: git diff-check is not applicable." \
    > "$evidence_directory/git-diff-check.log"
fi

printf '%s\n' \
  "swift_test_nodes=$test_nodes" \
  "swift_executed=$executed_count" \
  "swift_skipped=$skipped_count" \
  "swift_failures=$failure_count" \
  "python_tests=$python_count" \
  "python_result=$python_result" \
  "sandbox_root=$sandbox_root" \
  "gate_failed=$gate_failed" \
  "gate_reason=${(j:; :)gate_reasons}" \
  > "$evidence_directory/test-summary.txt"

# 先落盘 test-summary.txt，再以非零退出，保证失败证据永远可读。
if [[ "$gate_failed" -ne 0 ]]; then
  exit 1
fi
exit 0
