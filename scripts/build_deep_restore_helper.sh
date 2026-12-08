#!/bin/zsh
set -euo pipefail

# 编译并签名 MRA 深度诊断子进程。
#
# 用法：
#   scripts/build_deep_restore_helper.sh <new-output-path> [source-root]
#
# source-root 默认是本仓库根目录；打包时传入 `git archive HEAD` 解出的快照根，
# 保证二进制与已提交源码一一对应（不依赖工作区未提交文件）。

script_dir="$(cd "$(dirname "$0")" && pwd)"
default_root="$(cd "$script_dir/.." && pwd)"
output="${1:-}"
source_root="${2:-$default_root}"

if [[ -z "$output" ]]; then
  print -u2 "usage: $0 <new-output-path> [source-root]"
  exit 2
fi
if [[ -e "$output" ]]; then
  print -u2 "Refusing to overwrite existing output: $output"
  exit 1
fi

source_file="$source_root/App/Helpers/MRADeepRestoreHelper/main.m"
if [[ ! -f "$source_file" ]]; then
  print -u2 "Helper source not found: $source_file"
  exit 1
fi

signing_identity="${MRA_UI_CODESIGN_IDENTITY:--}"
identifier="com.mra.devicecontrol.deep-restore-helper"
min_macos="${MRA_DEEP_HELPER_MIN_MACOS:-13.0}"

mkdir -p "$(dirname "$output")"

/usr/bin/clang \
  -fobjc-arc \
  -O2 \
  -Wall \
  -Wextra \
  -Werror \
  -arch arm64 \
  -mmacosx-version-min="$min_macos" \
  -framework Foundation \
  -framework CoreFoundation \
  -o "$output" \
  "$source_file"

chmod 0755 "$output"

/usr/bin/codesign \
  --force \
  --sign "$signing_identity" \
  --identifier "$identifier" \
  --options runtime \
  "$output"

/usr/bin/codesign --verify --strict --verbose=2 "$output"

print "helper_path=$output"
print "helper_identifier=$identifier"
print "helper_sha256=$(/usr/bin/shasum -a 256 "$output" | /usr/bin/awk '{print $1}')"
print "helper_source=$source_file"
