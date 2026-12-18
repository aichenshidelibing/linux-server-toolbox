#!/usr/bin/env bash
# Installer dashboard fixtures only: no downloads, host writes or device probes.
set -euo pipefail
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf -- "$TMP"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
eq() { [ "$1" = "$2" ] || fail "$3: [$1] != [$2]"; }
contains() { grep -Fq -- "$2" "$1" || fail "$3"; }
source "$ROOT/install.sh"
declare -F dashboard_collect_metrics >/dev/null || fail 'dashboard collector missing from install.sh'
declare -F dashboard_render >/dev/null || fail 'dashboard renderer missing from install.sh'

SEC_DASH_PROC_ROOT="$TMP/proc" SEC_DASH_SYS_ROOT="$TMP/sys" SEC_DASH_ETC_ROOT="$TMP/etc"
export SEC_DASH_PROC_ROOT SEC_DASH_SYS_ROOT SEC_DASH_ETC_ROOT
DF_RC=0 UPDATE_STAT=1
curl() { fail 'dashboard contacted the network'; }
wget() { fail 'dashboard contacted the network'; }
hostname() {
    case "${1:-}" in -I) printf '192.0.2.11 2001:db8::11\n';; *) printf 'fixture-server\n';; esac
}
df() {
    [ "$*" = '-Pk -l /' ] || fail "dashboard probed unexpected mounts: $*"
    [ "$DF_RC" = 0 ] || return "$DF_RC"
    cat "$TMP/df"
}
timeout() {
    [ "${1:-}" = --kill-after=1s ] && [ "${2:-}" = 2s ] || fail "unbounded dashboard command: $*"
    shift 2
    "$@"
}
sleep() {
    [ "${1:-}" = 0.12 ] || fail "unexpected dashboard delay: $*"
    if [ "$UPDATE_STAT" = 1 ] && [ -e "$TMP/stat-next" ]; then
        cp -- "$TMP/stat-next" "$SEC_DASH_PROC_ROOT/stat"
    fi
}
fixture() {
    rm -rf -- "$SEC_DASH_PROC_ROOT" "$SEC_DASH_SYS_ROOT" "$SEC_DASH_ETC_ROOT"
    mkdir -p "$SEC_DASH_PROC_ROOT" "$SEC_DASH_SYS_ROOT/class/thermal/thermal_zone0" \
        "$SEC_DASH_SYS_ROOT/class/hwmon/hwmon0" "$SEC_DASH_SYS_ROOT/class/hwmon/hwmon1" "$SEC_DASH_ETC_ROOT"
    cat >"$SEC_DASH_PROC_ROOT/cpuinfo" <<'CPU'
processor : 0
model name : Fixture Server CPU
processor : 1
model name : Fixture Server CPU
CPU
    printf 'cpu 100 20 30 800 40 5 5 0 10 0\ncpu0 50 10 15 400 20 2 3 0 5 0\ncpu1 50 10 15 400 20 3 2 0 5 0\n' >"$SEC_DASH_PROC_ROOT/stat"
    printf 'cpu 160 20 45 825 40 5 5 0 60 0\ncpu0 80 10 22 413 20 2 3 0 30 0\ncpu1 80 10 23 412 20 3 2 0 30 0\n' >"$TMP/stat-next"
    printf '0.10 0.20 0.30 1/100 500\n' >"$SEC_DASH_PROC_ROOT/loadavg"
    printf '90061.99 12345.00\n' >"$SEC_DASH_PROC_ROOT/uptime"
    cat >"$SEC_DASH_PROC_ROOT/meminfo" <<'MEM'
MemTotal:        8388608 kB
MemFree:         1048576 kB
MemAvailable:    6291456 kB
Buffers:          524288 kB
Cached:          1048576 kB
SReclaimable:     524288 kB
Shmem:            262144 kB
SwapTotal:       2097152 kB
SwapFree:        1572864 kB
MEM
    printf 'x86_pkg_temp\n' >"$SEC_DASH_SYS_ROOT/class/thermal/thermal_zone0/type"
    printf '45500\n' >"$SEC_DASH_SYS_ROOT/class/thermal/thermal_zone0/temp"
    printf 'coretemp\n' >"$SEC_DASH_SYS_ROOT/class/hwmon/hwmon0/name"
    printf 'Package id 0\n' >"$SEC_DASH_SYS_ROOT/class/hwmon/hwmon0/temp1_label"
    printf '49125\n' >"$SEC_DASH_SYS_ROOT/class/hwmon/hwmon0/temp1_input"
    printf 'nvme\n' >"$SEC_DASH_SYS_ROOT/class/hwmon/hwmon1/name"
    printf 'Composite\n' >"$SEC_DASH_SYS_ROOT/class/hwmon/hwmon1/temp1_label"
    printf '70000\n' >"$SEC_DASH_SYS_ROOT/class/hwmon/hwmon1/temp1_input"
    cat >"$TMP/df" <<'DF'
Filesystem 1024-blocks Used Available Capacity Mounted on
/dev/fixture 104857600 26214400 73400320 27% /
DF
    printf 'PRETTY_NAME="Fixture Linux 12"\n' >"$SEC_DASH_ETC_ROOT/os-release"
    DF_RC=0 UPDATE_STAT=1
}

fixture
dashboard_collect_metrics
eq "$DASH_CPU_MODEL" 'Fixture Server CPU' 'CPU model'
eq "$DASH_CPU_CORES" 2 'logical CPU count'
eq "$DASH_CPU_PERCENT" 75 'CPU busy sample must not double-count guest time'
eq "$DASH_LOAD" '0.10 / 0.20 / 0.30' 'load averages'
eq "$DASH_MEM_TOTAL_KIB" 8388608 'memory total'
eq "$DASH_MEM_USED_KIB" 2097152 'memory used excludes available cache'
eq "$DASH_MEM_PERCENT" 25 'memory percentage'
eq "$DASH_SWAP_USED_KIB" 524288 'Swap usage'
eq "$DASH_SWAP_PERCENT" 25 'Swap percentage'
eq "$DASH_UPTIME_SECONDS" 90061 'uptime seconds'
eq "$DASH_TEMP_MILLI" 49125 'CPU sensor preferred over hotter storage sensor'
eq "$DASH_TEMP_SOURCE" 'coretemp / Package id 0' 'temperature source'
eq "$DASH_DISK_USED_KIB" 26214400 'root filesystem used blocks'
eq "$DASH_DISK_TOTAL_KIB" 104857600 'root filesystem total blocks'
eq "$DASH_DISK_AVAILABLE_KIB" 73400320 'root filesystem available blocks'
eq "$DASH_DISK_PERCENT" 27 'df reserved-block percentage must be preserved'
echo 'PASS: CPU guest accounting, load, memory/Swap, uptime, CPU sensor preference and root capacity'

fixture
cat >"$SEC_DASH_PROC_ROOT/cpuinfo" <<'CPU'
Processor : AArch64 Fixture CPU
Hardware : Fixture Board
CPU
dashboard_collect_metrics
eq "$DASH_CPU_MODEL" 'AArch64 Fixture CPU' 'ARM processor model fallback'
eq "$DASH_CPU_CORES" 2 'CPU core count fallback from per-CPU stat rows'
printf 'cpu 100 20 30 800 40 5 5 0 10 0\n' >"$SEC_DASH_PROC_ROOT/stat"
printf 'cpu 100 20 30 800 140 5 5 0 10 0\n' >"$TMP/stat-next"
dashboard_collect_metrics
eq "$DASH_CPU_PERCENT" 0 'iowait increments count as idle, not CPU execution'
echo 'PASS: ARM CPU model/core fallback and iowait accounting'

fixture
sed -i '/^MemAvailable:/d' "$SEC_DASH_PROC_ROOT/meminfo"
dashboard_collect_metrics
eq "$DASH_MEM_USED_KIB" 5505024 'memory fallback includes buffers/cache/reclaimable and subtracts Shmem'
eq "$DASH_MEM_PERCENT" 66 'fallback memory percentage'
cat >"$SEC_DASH_PROC_ROOT/meminfo" <<'MEM'
MemTotal: 1000 kB
MemAvailable: 2000 kB
SwapTotal: 100 kB
SwapFree: 200 kB
MEM
dashboard_collect_metrics
eq "$DASH_MEM_USED_KIB" 0 'available memory clamped to total'
eq "$DASH_SWAP_USED_KIB" 0 'free Swap clamped to total'
cat >"$SEC_DASH_PROC_ROOT/meminfo" <<'MEM'
MemTotal: 1000 kB
MemFree: 0 kB
Shmem: 2000 kB
SwapTotal: 0 kB
SwapFree: 0 kB
MEM
dashboard_collect_metrics
eq "$DASH_MEM_USED_KIB" 1000 'negative fallback availability clamped to zero'
eq "$DASH_MEM_PERCENT" 100 'full memory usage'
eq "$DASH_SWAP_TOTAL_KIB" 0 'disabled Swap total'
eq "$DASH_SWAP_PERCENT" 0 'disabled Swap avoids division by zero'
printf 'MemTotal: 1000 kB\n' >"$SEC_DASH_PROC_ROOT/meminfo"
dashboard_collect_metrics
eq "$DASH_MEM_TOTAL_KIB" 1000 'known memory total remains visible'
eq "$DASH_MEM_USED_KIB" '' 'missing availability must not become zero usage'
eq "$DASH_MEM_PERCENT" '' 'unknown memory usage has no percentage'
printf 'MemTotal: 0 kB\nMemAvailable: 0 kB\nSwapTotal: x kB\n' >"$SEC_DASH_PROC_ROOT/meminfo"
dashboard_collect_metrics
eq "$DASH_MEM_PERCENT" '' 'zero memory total is unknown'
eq "$DASH_SWAP_PERCENT" '' 'invalid Swap counters are unknown'
echo 'PASS: legacy memory fallback, clamped availability, disabled Swap and unknown counters'

fixture
printf '1\n' >"$SEC_DASH_SYS_ROOT/class/hwmon/hwmon0/temp1_fault"
dashboard_collect_metrics
eq "$DASH_TEMP_MILLI" 45500 'faulted hwmon sensor skipped'
printf '0\n' >"$SEC_DASH_SYS_ROOT/class/hwmon/hwmon0/temp1_fault"
printf '0\n' >"$SEC_DASH_SYS_ROOT/class/hwmon/hwmon0/temp1_enable"
dashboard_collect_metrics
eq "$DASH_TEMP_MILLI" 45500 'disabled hwmon sensor skipped'
printf '1\n' >"$SEC_DASH_SYS_ROOT/class/hwmon/hwmon0/temp1_enable"
printf 'bad\n' >"$SEC_DASH_SYS_ROOT/class/hwmon/hwmon0/temp1_input"
printf '999999\n' >"$SEC_DASH_SYS_ROOT/class/thermal/thermal_zone0/temp"
dashboard_collect_metrics
eq "$DASH_TEMP_MILLI" 70000 'generic sensor still available with explicit source'
eq "$DASH_TEMP_SOURCE" 'nvme / Composite' 'generic temperature source must remain identifiable'
printf 'bad\n' >"$SEC_DASH_SYS_ROOT/class/hwmon/hwmon1/temp1_input"
dashboard_collect_metrics
eq "$DASH_TEMP_MILLI" '' 'invalid temperatures must not become 0 Celsius'
eq "$DASH_TEMP_SOURCE" '' 'invalid temperature source cleared'
printf -- '-05000\n' >"$SEC_DASH_SYS_ROOT/class/thermal/thermal_zone0/temp"
dashboard_collect_metrics
eq "$DASH_TEMP_MILLI" -5000 'negative temperatures parsed as decimal'
echo 'PASS: faulted/disabled sensor handling, explicit generic sources and unavailable temperatures'

fixture
UPDATE_STAT=0
dashboard_collect_metrics
eq "$DASH_CPU_PERCENT" '' 'unchanged CPU counters are unknown, not zero utilization'
printf 'cpu 0 0 0 0 0 0 0 0\n' >"$TMP/stat-next"
UPDATE_STAT=1
dashboard_collect_metrics
eq "$DASH_CPU_PERCENT" '' 'CPU counter reset must not report negative utilization'
printf 'cpu invalid 0 0 0\n' >"$SEC_DASH_PROC_ROOT/stat"
printf 'bad load averages\n' >"$SEC_DASH_PROC_ROOT/loadavg"
printf 'not-a-time\n' >"$SEC_DASH_PROC_ROOT/uptime"
DF_RC=1
dashboard_collect_metrics
eq "$DASH_CPU_PERCENT" '' 'invalid CPU counters are unknown'
eq "$DASH_LOAD" '' 'invalid load averages are unknown'
eq "$DASH_UPTIME_SECONDS" '' 'invalid uptime is unknown'
eq "$DASH_DISK_PERCENT" '' 'failed root capacity read is unknown'
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/full 1000 1001 -5 101%% /\n' >"$TMP/df"
DF_RC=0
dashboard_collect_metrics
eq "$DASH_DISK_PERCENT" 100 'full filesystem bar bounded to 100'
eq "$DASH_DISK_AVAILABLE_KIB" 0 'negative available blocks clamped to zero'
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/empty 0 0 0 0%% /\n' >"$TMP/df"
dashboard_collect_metrics
eq "$DASH_DISK_TOTAL_KIB" '' 'zero-size filesystem must not imply usable storage'
rm -rf -- "$SEC_DASH_PROC_ROOT" "$SEC_DASH_SYS_ROOT"
DF_RC=1
dashboard_collect_metrics
for field in DASH_CPU_MODEL DASH_CPU_CORES DASH_CPU_PERCENT DASH_LOAD DASH_MEM_PERCENT DASH_SWAP_PERCENT DASH_TEMP_MILLI DASH_UPTIME_SECONDS DASH_DISK_PERCENT; do
    eq "${!field}" '' "missing system files must clear $field"
done
echo 'PASS: counter resets, malformed/missing proc data, full filesystems and failed reads'

# Use the real renderer with fixture metrics. No terminal control escapes in pipes.
fixture
dashboard_collect_metrics
SEC_LOCAL_MODE=1
export NO_COLOR=1 TERM=xterm COLUMNS=80
FORCE_TEXT_MODE=1
detect_env
dashboard_render >"$TMP/dashboard-wide"
for expected in 'Linux Server Toolbox' CPU '0.10' '75%' '25%' '27%' 'Fixture Server CPU' '70.0 GiB'; do
    contains "$TMP/dashboard-wide" "$expected" "wide dashboard missing $expected"
done
if grep -q $'\033' "$TMP/dashboard-wide"; then fail 'NO_COLOR output contains terminal escapes'; fi
export COLUMNS=38
dashboard_render >"$TMP/dashboard-narrow"
for expected in CPU '0.10' '75%' '25%' '27%' '70.0 GiB'; do
    contains "$TMP/dashboard-narrow" "$expected" "narrow dashboard lost $expected"
done
if grep -q $'\033' "$TMP/dashboard-narrow"; then fail 'plain narrow output contains terminal escapes'; fi
python3 - "$TMP/dashboard-narrow" <<'PY'
import pathlib, sys, unicodedata
for number,line in enumerate(pathlib.Path(sys.argv[1]).read_text().splitlines(),1):
    width=sum(0 if unicodedata.combining(c) else 2 if unicodedata.east_asian_width(c) in ('W','F') else 1 for c in line)
    assert width<=38, (number,width,line)
PY
export COLUMNS=20
dashboard_render >"$TMP/dashboard-small"
contains "$TMP/dashboard-small" CPU 'very narrow layout lost CPU indicator'
if grep -q $'\033' "$TMP/dashboard-small"; then fail 'very narrow output contains terminal escapes'; fi
unset NO_COLOR
export COLUMNS=80 TERM=dumb
detect_env
dashboard_render >"$TMP/dashboard-dumb"
if grep -q $'\033' "$TMP/dashboard-dumb"; then fail 'TERM=dumb output contains terminal escapes'; fi
export TERM=xterm
detect_env
dashboard_render >"$TMP/dashboard-pipe"
if grep -q $'\033' "$TMP/dashboard-pipe"; then fail 'piped output contains terminal escapes'; fi
echo 'PASS: dashboard values survive wide/narrow layouts, NO_COLOR, dumb terminals and pipes'

fixture
rm -rf -- "$SEC_DASH_SYS_ROOT"
sed -i 's/^SwapTotal:.*/SwapTotal: 0 kB/; s/^SwapFree:.*/SwapFree: 0 kB/' "$SEC_DASH_PROC_ROOT/meminfo"
dashboard_collect_metrics
export COLUMNS=80 NO_COLOR=1
dashboard_render >"$TMP/dashboard-unavailable"
grep '温度' "$TMP/dashboard-unavailable" >"$TMP/temperature-line"
contains "$TMP/temperature-line" '不可用' 'missing sensor is not explained in dashboard'
if grep -Eq '0[.]0[[:space:]]*°?C' "$TMP/temperature-line"; then fail 'missing temperature reported as zero'; fi
grep 'Swap' "$TMP/dashboard-unavailable" >"$TMP/swap-line"
contains "$TMP/swap-line" '未启用' 'disabled Swap is not explained in dashboard'

# External metadata is data: no command execution or terminal escape injection.
printf 'PRETTY_NAME="Fixture $(touch %s)\033[2J\r OS"\n' "$TMP/metadata-executed" >"$SEC_DASH_ETC_ROOT/os-release"
DASH_CPU_MODEL=$'Fixture\033[31m CPU\r\b\a'
DASH_TEMP_MILLI=45000 DASH_TEMP_SOURCE=$'coretemp\033[2J / package\r'
dashboard_render >"$TMP/dashboard-metadata"
[ ! -e "$TMP/metadata-executed" ] || fail 'os-release metadata executed as shell code'
if grep -q $'[\033\r\b\a]' "$TMP/dashboard-metadata"; then fail 'raw system metadata escaped the dashboard'; fi
contains "$TMP/dashboard-metadata" '45.0' 'valid temperature disappeared while sanitizing metadata'
echo 'PASS: absent temperature and disabled Swap labels, metadata command/terminal escape protection'

bash -n "$ROOT/install.sh"
bash -n "${BASH_SOURCE[0]}"
echo 'All installer dashboard tests passed.'
