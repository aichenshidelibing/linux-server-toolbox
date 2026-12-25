#!/usr/bin/env bash
set -euo pipefail
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
source "$ROOT/local-server.sh"
TMP=$(mktemp -d)
trap 'rm -r -- "$TMP"' EXIT
export LC_ALL=C
base="$TMP/空间 排行"
nested=$'a\tfolder\n\033[31m'
out="$TMP/output"
fail() { cat "$out" >&2; echo "FAIL: $1" >&2; exit 1; }

mkdir -p "$base/$nested" "$TMP/outer/child"
dd if=/dev/urandom of="$base/$nested/inside" bs=1024 count=512 status=none
dd if=/dev/urandom of="$base/.hidden" bs=1024 count=128 status=none
dd if=/dev/urandom of="$TMP/outer/outside" bs=1M count=2 status=none
ln -s "$TMP/outer" "$base/link"
truncate -s 1G "$base/sparse"

ls_space_menu <<<"$base" >"$out" 2>&1 || fail 'initial report'
grep -Fq '空间 排行' "$out" || fail 'unicode path'
grep -q '^ \[ 1\].*KiB.*目录.*folder' "$out" || fail 'largest directory by allocated space'
grep -q '^ \[ 2\].*文件.*\.hidden' "$out" || fail 'hidden file'
grep -Fq "链接  'link'" "$out" || fail 'symlink classification'
grep -Fq '\tfolder\n\x1b' "$out" || fail 'escaped control characters'
if grep -Eq 'inside|outside|MiB' "$out" || grep -q $'\033' "$out"; then fail 'depth, link or escape'; fi
ls_space_menu <<<"$base"$'\n1\n' >"$out" 2>&1 || fail 'drill down'
grep -Fq "文件  'inside'" "$out" || fail 'nested file'
for choice in 2 1+0 11; do
    if ls_space_menu <<<"$base"$'\n'"$choice" >"$out" 2>&1; then fail 'invalid directory choice'; fi
done
for path in relative "$base/link" "$base/link/child" "$base/.hidden"; do
    if ls_space_menu <<<"$path" >"$out" 2>&1; then fail 'invalid root'; fi
done
ls_space_menu <<<"$TMP/outer/child" >"$out" 2>&1 || fail 'empty directory'
grep -q '没有可列出的条目' "$out" || fail 'empty directory message'
mkdir "$base/many"
touch "$base/many"/small{1..18}
ls_space_menu <<<"$base"$'\ni\n1\n' >"$out" 2>&1 || fail 'inode mode'
grep -q '^ \[ 1\].*19 inode.*目录.*many' "$out" || fail 'inode ranking must identify many small files'
grep -q '1 inode.*文件.*small' "$out" || fail 'nested selection must keep inode mode'
touch "$base"/tiny{1..14}
ls_space_menu <<<"$base" >"$out" 2>&1 || fail 'top 10'
[[ $(grep -c '^ \[' "$out") == 10 ]] || fail 'row limit'
if (( EUID != 0 )); then
    mkdir -m 000 "$base/locked"
    ls_space_menu <<<"$base" >"$out" 2>&1 || fail 'partial report'
    chmod 700 "$base/locked"
    grep -q '统计不完整' "$out" || fail 'unreadable subtree'
fi
(
    SECONDS=5
    if LS_COMMAND_DEADLINE=1 ls_space_menu <<<"$base" >"$out" 2>&1; then fail 'deadline'; fi
    grep -q '超时' "$out" || fail 'timeout message'
)
echo 'local-server space tests passed'
