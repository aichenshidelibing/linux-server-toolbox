#!/usr/bin/env bash
set -euo pipefail
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf -- "$TMP"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
source "$ROOT/local-server.sh"
LS_PROC_ROOT="$TMP/proc"

# Advance a synthetic clock and swap fixtures between reads without racing sleep.
ls_exec() {
    [ "$*" = "/usr/bin/python3 -I -S - $LS_PROC_ROOT" ] || fail 'unexpected process command'
    /usr/bin/python3 -I -S -c '
import os, sys, time
rootdir = sys.argv[1]
now = 10
def advance(seconds):
    global now
    assert seconds == 1
    now += seconds
    os.rename(rootdir, rootdir + ".old")
    os.rename(rootdir + ".new", rootdir)
time.monotonic = lambda: now
time.sleep = advance
exec(sys.stdin.read())
' "$LS_PROC_ROOT"
}

hz=$(getconf CLK_TCK)
pages=$((1048576 / $(getconf PAGESIZE)))
sample() {
    local dir=$1 pid=$2 name=$3 user=$4 system=$5 start=$6 mib=$7
    mkdir -p "$dir/$pid"
    printf '%s (%s) S 0 0 0 0 0 0 0 0 0 0 %s %s 0 0 0 0 1 0 %s 0 %s\n' \
        "$pid" "$name" "$user" "$system" "$start" "$((mib*pages))" >"$dir/$pid/stat"
    printf 'private-argument\n' >"$dir/$pid/cmdline"
}

for i in {1..6}; do
    sample "$LS_PROC_ROOT" "500000$i" "task$i" 100 0 4 "$i"
    sample "$LS_PROC_ROOT.new" "500000$i" "task$i" "$((100 + (7-i)*hz))" 0 4 "$i"
done
sample "$LS_PROC_ROOT" 5000010 gone 0 0 1 900
sample "$LS_PROC_ROOT" 5000011 old 0 0 2 800
sample "$LS_PROC_ROOT.new" 5000011 reused 99999 0 3 100
sample "$LS_PROC_ROOT" 5000012 worker 0 0 4 1
sample "$LS_PROC_ROOT.new" 5000012 $'a) b\n\033[31m' "$hz" "$((6*hz))" 4 1
mkdir -p "$LS_PROC_ROOT.new/5000013"
printf '5000013 (truncated) S 1 2\n' >"$LS_PROC_ROOT.new/5000013/stat"
ls_process_top >"$TMP/report" 2>&1
rows=$(awk '/^ *[0-9]+ / {print $1, $2}' "$TMP/report")
expected='5000012 700.0
5000001 600.0
5000002 500.0
5000003 400.0
5000004 300.0
5000011 100.0
5000006 6.0
5000005 5.0
5000004 4.0
5000003 3.0'
[ "$rows" = "$expected" ] || fail "incorrect CPU or RSS ranking: $rows"
grep -Fq 'a) b??[31m' "$TMP/report" || fail 'unusual process name not safely displayed'
if grep -Eq $'\033|private-argument|truncated|gone|Traceback' "$TMP/report"; then fail 'invalid or sensitive output'; fi

LS_PROC_ROOT="$TMP/empty"
mkdir -p "$LS_PROC_ROOT" "$LS_PROC_ROOT.new"
if ls_process_top >"$TMP/no-data" 2>&1; then fail 'empty proc should report failure'; fi
grep -q '没有可读取的进程统计' "$TMP/no-data" || fail 'missing empty proc explanation'
ls_health_available() { return 1; }
ls_process_top >"$TMP/missing" 2>&1
grep -q '未安装 python3' "$TMP/missing" || fail 'missing Python should skip sampling'
echo 'PASS: process sampling, CPU/RSS rankings, PID reuse, unusual names and missing data'
