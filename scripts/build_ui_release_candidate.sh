#!/bin/zsh
set -euo pipefail

worktree="$(cd "$(dirname "$0")/.." && pwd)"
candidate_root="${1:-}"
signing_identity="${MRA_UI_CODESIGN_IDENTITY:-}"

if [[ -z "$candidate_root" ]]; then
  print -u2 "usage: $0 <new-candidate-root>"
  print -u2 "required: MRA_UI_CODESIGN_IDENTITY"
  exit 2
fi
if [[ -e "$candidate_root" ]]; then
  print -u2 "Refusing to overwrite existing candidate root: $candidate_root"
  exit 1
fi
if [[ -z "$signing_identity" ]]; then
  print -u2 "MRA_UI_CODESIGN_IDENTITY is required for a release candidate."
  exit 2
fi

# R11.1: prove helper source tree is unchanged relative to the pinned payload
# commit while we still have a real repository (the build runs from an archive).
helper_pin_commit="${MRA_HELPER_PIN_COMMIT:-bbbc81e47fc757eaf736afbf15a6ea4d724e2327}"
if ! git -C "$worktree" diff --quiet "$helper_pin_commit" -- \
  App/Sources/MRAHelper App/Sources/MRAHelperProtocol; then
  print -u2 "mra-helper source tree differs from pin commit $helper_pin_commit"
  exit 1
fi
pinned_helper_sha="$(/usr/bin/shasum -a 256 "$worktree/App/Resources/mra-helper" | /usr/bin/awk '{print $1}')"
if [[ "$pinned_helper_sha" != "24870487a6fd13e07d2d99a5d36d87476659d60a18fc3391914d50812bcb7f09" ]]; then
  print -u2 "mra-helper payload SHA-256 changed: $pinned_helper_sha"
  exit 1
fi

if [[ "${MRA_UI_ALLOW_DIRTY:-0}" != "1" ]] \
  && [[ -n "$(git -C "$worktree" status --porcelain --untracked-files=normal)" ]]; then
  print -u2 "Release candidate requires a clean committed worktree."
  exit 1
fi

mkdir -p "$candidate_root/evidence"
evidence="$candidate_root/evidence"
source_commit="$(git -C "$worktree" rev-parse HEAD)"
source_tree="$(git -C "$worktree" rev-parse HEAD^{tree})"
branch="$(git -C "$worktree" branch --show-current)"
bundle_build="${MRA_UI_BUNDLE_BUILD:-$(date -r "$(git -C "$worktree" show -s --format=%ct "$source_commit")" '+%Y%m%d.%H%M')}"
snapshot_parent="$(mktemp -d "${TMPDIR:-/tmp}/mra-ui-release.XXXXXX")"
snapshot="$snapshot_parent/source"
mkdir -p "$snapshot"
trap 'rm -rf "$snapshot_parent"' EXIT
archive_tar="$(mktemp "${TMPDIR:-/tmp}/mra-source.XXXXXX.tar")"
trap 'rm -f "$archive_tar"; rm -rf "$snapshot_parent"' EXIT
git -C "$worktree" archive --format=tar -o "$archive_tar" "$source_commit"
tar -xf "$archive_tar" -C "$snapshot"
rm -f "$archive_tar"

# R11.31.7：基线计数来自 `swift test list` 实测 node 数（1909）与 Python 用例数。
# R11.31.20b：以 `swift test list --package-path App` 实测 node 数重 pin
# （`grep -Ec '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$'` = 2192）：
#   基线 2180 之上新增 `R11_31_20bTrackABehaviorTests` 8 + B1/B2/B3/P1-4 新用例 5
#   − 删除恒真 UI 用例 1 = +12；`R11_31_20Step2BehaviorTests` 55、`R11_31_1UITests` 16。
# R11.31.20c（FE-1 收口）：在 2192 之上新增 1 条平台硬过滤时序回归用例
#   （`R11_31_20bTrackABehaviorTests/testP16CancelledPreloadStillBlocksIncompatibleFirmware`）
#   → 2193；`R11_31_20bTrackABehaviorTests` 9。
# R11.32A：`swift test list --package-path App` 实测 2237 =
#   2193 + `R11_32A_TrackA1Tests` 19（16 项 A1-2…A1-7 + 3 项 Wave 2 逆序/区间仲裁 E2E）
#   + `R11_32A_TrackA2Tests` 25（A2-1…A2-4）。
# R11.32A2：2237 + `R11_32A2AuditFixTests` 19（Fix 1–7 真行为回归）= 2256。
# R11.32A2 补充修补：再 + 9（Debug USB 撕裂 / 未知机型放行 / 签名重试）= 2265。
# R11.32A3：2265 + Track1 32 + Track2 15 = 2312。
# R11.32A4：`swift test list --package-path App` 实测 2363 =
#   2312 + R11_32A4Track1 15 + R11_32A4Track2 14 + R11_32A4Track3 22。
# R11.32A5：实测 2466 = 2363 + Track1 54 + Track2 33 + Track3 16。
# R11.32A6：`swift test list --package-path App` 实测 2548 =
#   2466 + R11_32A6Track1 36 + Track2 26 + Track3 20（未删测、未加 XCTSkip）。
# 若新增/删除用例必须同步重 pin。
MRA_UI_EXPECTED_SWIFT_TESTS="${MRA_UI_EXPECTED_SWIFT_TESTS:-2548}" \
MRA_UI_EXPECTED_SKIPPED_TESTS="${MRA_UI_EXPECTED_SKIPPED_TESTS:-24}" \
MRA_UI_EXPECTED_PYTHON_TESTS="${MRA_UI_EXPECTED_PYTHON_TESTS:-7}" \
  "$snapshot/scripts/test_ui_candidate.sh" "$evidence"

MRA_UI_BUILD_CONFIGURATION=release \
MRA_UI_CODESIGN_IDENTITY="$signing_identity" \
MRA_UI_CODESIGN_IDENTIFIER=com.mra.devicecontrol.prototype \
MRA_UI_KEEP_PRODUCT_IDENTITY=0 \
MRA_UI_APP_BASENAME=牛半仙Mac维修辅助工具-2.0.0 \
MRA_UI_BUNDLE_NAME=牛半仙Mac维修辅助工具-2.0.0 \
MRA_UI_BUNDLE_DISPLAY_NAME=牛半仙Mac维修辅助工具-2.0.0 \
MRA_UI_BUNDLE_VERSION="$bundle_build" \
  "$snapshot/scripts/build_ui_candidate_shell.sh" "$candidate_root/app" \
  > "$evidence/release-build.log" \
  2>&1

app="$candidate_root/app/牛半仙Mac维修辅助工具-2.0.0.app"
app_zip="$candidate_root/牛半仙Mac维修辅助工具-2.0.0.zip"
source_zip="$candidate_root/牛半仙Mac维修辅助工具-2.0.0-Source.zip"
manifest="$candidate_root/CANDIDATE_MANIFEST.txt"

test -d "$app"
plutil -lint "$app/Contents/Info.plist"
/usr/bin/codesign --verify --deep --strict --verbose=2 "$app" \
  > "$evidence/codesign-verify.log" \
  2>&1
/usr/bin/codesign -d --verbose=4 "$app" \
  > "$evidence/codesign-identity.log" \
  2>&1
signature_identifier="$(
  sed -n 's/^Identifier=//p' "$evidence/codesign-identity.log" \
    | head -1
)"
signature_team="$(
  sed -n 's/^TeamIdentifier=//p' "$evidence/codesign-identity.log" \
    | head -1
)"
if [[ "$signature_identifier" != "com.mra.devicecontrol.prototype" ]]; then
  print -u2 "Unexpected signing identifier: $signature_identifier"
  exit 1
fi
if [[ "$signature_team" != "6NFD357KL3" ]]; then
  print -u2 "Unexpected signing team: $signature_team"
  exit 1
fi

/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$app" "$app_zip"
git -C "$worktree" archive \
  --format=zip \
  --prefix="MRA-2.0.0-Source/" \
  -o "$source_zip" \
  "$source_commit"

unzip -t "$app_zip" > "$evidence/unzip-app.log"
unzip -t "$source_zip" > "$evidence/unzip-source.log"

(
  cd "$candidate_root"
  shasum -a 256 \
    "$(basename "$app_zip")" \
    "$(basename "$source_zip")" \
    "$app/Contents/Resources/mra-helper" \
    "$app/Contents/Resources/direct_rid_dfu"
) > "$candidate_root/SHA256SUMS.txt"

cat > "$manifest" <<EOF
MRA 2.0.0 LOCAL RELEASE CANDIDATE

classification:
  UI integration candidate; not formal distribution

source:
  branch=$branch
  commit=$source_commit
  tree=$source_tree
  base_commit=408fdb438bc60f690a8c52c78f74affc4123d654
  base_tree=d81c2a4b6e3aa7826a04525c8e5bb81322a8f9bc
  build_source=git archive of commit
  product_baseline=2.0.0
  ui_development_line=2.0.0
  firmware_discovery_source=04078d197c6b36b53344110f90ef2cb09421c382
  firmware_discovery_patch_sha256=d63119219c7253724d25fd486b462b76c1c2c726200f15732ee4ff197a23b814

signing:
  identity=$signing_identity
  identifier=$signature_identifier
  team_identifier=$signature_team
  bundle_build=$bundle_build
  verification=codesign --verify --deep --strict PASS
  notarization=not requested

artifacts:
  app=$(basename "$app")
  app_zip=$(basename "$app_zip")
  source_zip=$(basename "$source_zip")
  checksums=SHA256SUMS.txt

evidence:
  python=$evidence/python.log
  swift=$evidence/swift-full.log
  swift_test_list=$evidence/swift-test-list.log
  test_summary=$evidence/test-summary.txt
  build=$evidence/release-build.log
  codesign_verify=$evidence/codesign-verify.log
  codesign_identity=$evidence/codesign-identity.log

constraints:
  real_device_operations=not executed
  original_candidate=unchanged
  firmware_discovery_integration=VERIFIED_OFFLINE
  production_firmware_index_unchanged_by_tests=true
EOF

/usr/bin/ditto "$manifest" "$evidence/CANDIDATE_MANIFEST.txt"

print "$candidate_root"
