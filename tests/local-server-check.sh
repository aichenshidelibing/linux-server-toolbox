#!/usr/bin/env bash
set -euo pipefail
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf -- "$TMP"' EXIT
fail() { printf 'FAIL: %s\n%s\n' "$1" "${out:-}" >&2; exit 1; }
source "$ROOT/local-server.sh"
LS_PROC_ROOT="$TMP/proc"
LS_RUN_ROOT="$TMP/run"
mkdir "$LS_PROC_ROOT" "$LS_RUN_ROOT"
printf 'cpu 1 2 3 4\ncpu0 1 2 3 4\ncpu2 1 2 3 4\n' > "$LS_PROC_ROOT/stat"
printf '5.00 1.99 1.00 1/2 3\n' > "$LS_PROC_ROOT/loadavg"
printf 'MemTotal: 1024000 kB\nMemFree: 10 kB\nMemAvailable: 103424 kB\n' > "$LS_PROC_ROOT/meminfo"
df_fixture=$'89% 89% /\n  08%   - /data dir'
failed_units=''
disk_rc=0 service_rc=0
ls_exec() {
    case "$*" in
        'df -l '*'--output=pcent,ipcent,target') printf 'Use%% IUse%% Mounted on\n%s\n' "$df_fixture"; return "$disk_rc";;
        'systemctl --failed '*'--plain') printf '%s\n' "$failed_units"; return "$service_rc";;
        *) echo "$*" >> "$TMP/unexpected"; return 1;;
    esac
}
check() {
    local rc=0
    out=$(ls_quick_check) || rc=$?
    [ "$rc" = "$1" ] || fail "expected status $1 but got $rc"
    [[ "$out" == *"$2 项需关注，$3 项未查。" ]] || fail 'wrong summary'
    [ ! -e "$TMP/unexpected" ] || fail 'unexpected command'
}
check 0 0 0
[[ "$out" == *'1.99 / 2 个逻辑 CPU'* && "$out" == *'101 / 1000 MiB（10.1%）'* ]] || fail 'load/available memory'
[[ "$out" == *'/data dir  空间 08%  inode 不提供'* ]] || fail 'mount with spaces or unavailable inode metric'

printf '0.10 2.00 0.50 1/2 3\n' > "$LS_PROC_ROOT/loadavg"
printf 'MemTotal: 1024000 kB\nMemAvailable: 102400 kB\n' > "$LS_PROC_ROOT/meminfo"
df_fixture=$'90% 1% /\n15% 90% /data dir\n100% 99% /dir\033[31m'
failed_units=$'first.service loaded failed failed A\nsecond.service loaded failed failed B'
touch "$LS_RUN_ROOT/reboot-required"
check 1 7 0
[[ "$out" == *'2 个失败服务： first.service second.service'* && "$out" != *$'\033'* ]] || fail 'services or terminal controls'
[[ "$out" == *'[15]'* && "$out" == *'[17]'* && "$out" == *'[11]'* && "$out" == *'需要重启'* ]] || fail 'missing guidance'

# A partial df result may still contain an actionable finding. Unknown takes precedence.
rm "$LS_RUN_ROOT/reboot-required" "$LS_PROC_ROOT/loadavg"
printf 'MemTotal: 100 kB\nMemAvailable: 101 kB\n' > "$LS_PROC_ROOT/meminfo"
df_fixture=$'91% 7% /data\nunknown 0% /broken'
disk_rc=1 service_rc=124
check 2 1 4
[[ "$out" == *'[关注] /data'* && "$out" != *'[正常]'* ]] || fail 'partial data was lost or treated as healthy'
df_fixture=''
disk_rc=0
printf 'MemTotal: 100 kB\nMemAvailable: 0 kB\n' > "$LS_PROC_ROOT/meminfo"
check 2 1 3
[[ "$out" == *'[关注] 可用内存'* ]] || fail 'zero available memory is a reading, not an error'

rc=0
LS_PROC_ROOT="$TMP/missing" bash "$ROOT/local-server.sh" --check </dev/null >"$TMP/cli" || rc=$?
[[ "$rc" == 2 ]] && grep -q '巡检完成' "$TMP/cli" || fail 'noninteractive --check must report missing data'
echo 'PASS: health check thresholds, incomplete data, guidance, exit codes and noninteractive CLI'
