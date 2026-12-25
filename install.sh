#!/usr/bin/env bash
# <SEC_SCRIPT_MARKER_v2.3>
# SEC_TOOLBOX_VERSION=4.8.0
# install.sh - Linux 服务器工具箱主控台
# 特性：资源仪表盘 | 版本自检 | 本地模式 | BBR 多版本 | 网络加速中心

export LC_ALL=C
# 子脚本与下载目标始终相对于主控台，而不是调用者的当前目录。
SCRIPT_FILE=$(readlink -f -- "${BASH_SOURCE[0]}") || exit 1
SCRIPT_DIR=$(cd -- "$(dirname -- "$SCRIPT_FILE")" && pwd) || exit 1
SCRIPT_FILE="$SCRIPT_DIR/$(basename -- "$SCRIPT_FILE")"
cd -- "$SCRIPT_DIR" || exit 1

# --- [手动修正位] 如果标题或状态依然显示方块乱码，请将 0 改为 1 ---
FORCE_TEXT_MODE=0

# --- 启动参数解析 ---
# 支持: --local / -l / --bendi  启用本地模式（不发起任何网络请求）
SEC_LOCAL_MODE=0
for arg in "$@"; do
    case "$arg" in
        --local|-l|--bendi) SEC_LOCAL_MODE=1 ;;
        *) ;;
    esac
done
export SEC_LOCAL_MODE

# --- 配置 ---
GITHUB_BASE="https://raw.githubusercontent.com/aichenshidelibing/linux-server-toolbox/main"
TAG_MARKER="<SEC_SCRIPT_MARKER_v2.3>"
SEC_TOOLBOX_VERSION="${SEC_TOOLBOX_VERSION:-4.8.0}"
SEC_TOOLBOX_VERSION_URL="${SEC_TOOLBOX_VERSION_URL:-$GITHUB_BASE/install.sh}"
SEC_UPDATE_CHECK="${SEC_UPDATE_CHECK:-1}"

# --- [核心] 智能环境检测与配色 ---
detect_env() {
    # 1. Emoji 检测
    if [ "$FORCE_TEXT_MODE" == "1" ]; then export USE_EMOJI="0"; else
        [[ "${LANG:-}" =~ "UTF-8" ]] || [[ "${LANG:-}" =~ "utf8" ]] && export USE_EMOJI="1" || export USE_EMOJI="0"
        [[ "${TERM:-}" == "linux" ]] || [[ "${TERM:-}" == "vt100" ]] && export USE_EMOJI="0"
    fi

    # 2. 颜色定义 [已修复 GREY 缺失问题]
    RED=$(printf '\033[31m'); GREEN=$(printf '\033[32m'); YELLOW=$(printf '\033[33m'); BLUE=$(printf '\033[34m'); 
    CYAN=$(printf '\033[36m'); WHITE=$(printf '\033[37m'); GREY=$(printf '\033[90m');
    RESET=$(printf '\033[0m'); BOLD=$(printf '\033[1m')
    if [ ! -t 1 ] || [ -n "${NO_COLOR:-}" ] || [ "${TERM:-dumb}" = dumb ]; then
        RED='' GREEN='' YELLOW='' BLUE='' CYAN='' WHITE='' GREY='' RESET='' BOLD=''
    fi

    # 3. 图标定义
    if [ "$USE_EMOJI" == "1" ]; then
        # 单一图标集，兼容 SSH 和 VNC 客户端
        I_OK="✓"; I_WARN="!"; I_FAIL="✗"; I_INFO="»"
        I_DL="↓"; I_CHECK="?"
    else
        I_OK="[OK]"; I_WARN="[!]"; I_FAIL="[X]"; I_INFO="[i]"
        I_DL="[DL]"; I_CHECK="[CK]"
    fi
}
detect_env

# --- 辅助 UI 工具 ---
ui_header() { echo -e "${BLUE}################################################################################${RESET}"; }
ui_line()   { echo -e "${GREY}--------------------------------------------------------------------------------${RESET}"; }
ui_ok()     { echo -e "${GREEN}${I_OK} $*${RESET}"; }
ui_fail()   { echo -e "${RED}${I_FAIL} $*${RESET}"; }
cmd_exists() { command -v "$1" >/dev/null 2>&1; }

# --- 顶部仪表盘：单文件、只读、本地采集 ---
# Read-only dashboard metrics. Unknown values stay empty, never a fake zero.
# Roots are overridable for offline fixtures; no extra module or package is required.
dashboard_uint() {
    [[ "${1:-}" =~ ^[0-9]{1,15}$ ]] || return 1
    DASH_METRIC_NUMBER=$((10#$1))
}
dashboard_cpu_counters() {
    local path="${SEC_DASH_PROC_ROOT:-/proc}/stat" i value total=0 idle=0
    local -a counters=()
    [ -r "$path" ] || return 1
    IFS=' ' read -r -a counters <"$path" || true
    [ "${counters[0]:-}" = cpu ] && [ "${#counters[@]}" -ge 5 ] || return 1
    # guest and guest_nice already belong to user/nice: count only the first 8 fields.
    for i in 1 2 3 4 5 6 7 8; do
        dashboard_uint "${counters[i]:-0}" || return 1
        value=$DASH_METRIC_NUMBER
        total=$((total+value))
        if [ "$i" = 4 ] || [ "$i" = 5 ]; then idle=$((idle+value)); fi
    done
    DASH_CPU_TOTAL_TICKS=$total DASH_CPU_IDLE_TICKS=$idle
    return 0
}
dashboard_collect_cpu() {
    local root="${SEC_DASH_PROC_ROOT:-/proc}" key value fallback='' cores=0
    local before_total before_idle elapsed idle busy load1='' load5='' load15='' rest
    if [ -r "$root/cpuinfo" ]; then
        while IFS=: read -r key value; do
            key=${key//[[:space:]]/}
            value=${value#"${value%%[![:space:]]*}"}
            value=${value%"${value##*[![:space:]]}"}
            case "${key,,}" in
                processor)
                    if [[ "$value" =~ ^[0-9]+$ ]]; then cores=$((cores+1))
                    elif [ -z "$fallback" ]; then fallback=$value; fi ;;
                modelname) [ -n "$DASH_CPU_MODEL" ] || DASH_CPU_MODEL=$value ;;
                hardware|cpu) [ -n "$fallback" ] || fallback=$value ;;
            esac
        done <"$root/cpuinfo"
    fi
    [ -n "$DASH_CPU_MODEL" ] || DASH_CPU_MODEL=$fallback
    if [ "$cores" = 0 ] && [ -r "$root/stat" ]; then
        while IFS=' ' read -r key rest; do
            [[ "$key" =~ ^cpu[0-9]+$ ]] && cores=$((cores+1))
        done <"$root/stat"
    fi
    if [ "$cores" -gt 0 ]; then DASH_CPU_CORES=$cores; fi
    if [ -r "$root/loadavg" ]; then
        IFS=' ' read -r load1 load5 load15 rest <"$root/loadavg" || true
        if [[ "$load1" =~ ^[0-9]{1,9}([.][0-9]{1,4})?$ &&
              "$load5" =~ ^[0-9]{1,9}([.][0-9]{1,4})?$ &&
              "$load15" =~ ^[0-9]{1,9}([.][0-9]{1,4})?$ ]]; then
            DASH_LOAD="$load1 / $load5 / $load15"
        fi
    fi
    if dashboard_cpu_counters; then
        before_total=$DASH_CPU_TOTAL_TICKS before_idle=$DASH_CPU_IDLE_TICKS
        sleep 0.12 2>/dev/null || true
        if dashboard_cpu_counters && [ "$DASH_CPU_TOTAL_TICKS" -gt "$before_total" ] &&
           [ "$DASH_CPU_IDLE_TICKS" -ge "$before_idle" ]; then
            elapsed=$((DASH_CPU_TOTAL_TICKS-before_total))
            idle=$((DASH_CPU_IDLE_TICKS-before_idle))
            if [ "$idle" -le "$elapsed" ]; then
                busy=$((elapsed-idle))
                DASH_CPU_PERCENT=$(((busy*100+elapsed/2)/elapsed))
            fi
        fi
    fi
    return 0
}
dashboard_collect_memory() {
    local path="${SEC_DASH_PROC_ROOT:-/proc}/meminfo" key value unit rest available
    local total='' mem_available='' mem_free='' buffers=0 cached=0 reclaimable=0 shmem=0
    local swap_total='' swap_free=''
    [ -r "$path" ] || return 0
    while read -r key value unit rest; do
        [ "${unit:-}" = kB ] && dashboard_uint "${value:-}" || continue
        case "$key" in
            MemTotal:) total=$DASH_METRIC_NUMBER ;;
            MemAvailable:) mem_available=$DASH_METRIC_NUMBER ;;
            MemFree:) mem_free=$DASH_METRIC_NUMBER ;;
            Buffers:) buffers=$DASH_METRIC_NUMBER ;;
            Cached:) cached=$DASH_METRIC_NUMBER ;;
            SReclaimable:) reclaimable=$DASH_METRIC_NUMBER ;;
            Shmem:) shmem=$DASH_METRIC_NUMBER ;;
            SwapTotal:) swap_total=$DASH_METRIC_NUMBER ;;
            SwapFree:) swap_free=$DASH_METRIC_NUMBER ;;
        esac
    done <"$path"
    if [ -n "$total" ] && [ "$total" -gt 0 ]; then
        DASH_MEM_TOTAL_KIB=$total
        if [ -n "$mem_available" ]; then available=$mem_available
        elif [ -n "$mem_free" ]; then available=$((mem_free+buffers+cached+reclaimable-shmem))
        else available=''; fi
        if [ -n "$available" ]; then
            [ "$available" -ge 0 ] || available=0
            [ "$available" -le "$total" ] || available=$total
            DASH_MEM_USED_KIB=$((total-available))
            DASH_MEM_PERCENT=$(((DASH_MEM_USED_KIB*100+total/2)/total))
        fi
    fi
    if [ -n "$swap_total" ]; then
        DASH_SWAP_TOTAL_KIB=$swap_total
        if [ "$swap_total" = 0 ]; then
            DASH_SWAP_USED_KIB=0 DASH_SWAP_PERCENT=0
        elif [ -n "$swap_free" ]; then
            [ "$swap_free" -le "$swap_total" ] || swap_free=$swap_total
            DASH_SWAP_USED_KIB=$((swap_total-swap_free))
            DASH_SWAP_PERCENT=$(((DASH_SWAP_USED_KIB*100+swap_total/2)/swap_total))
        fi
    fi
    return 0
}
dashboard_temperature_read() {
    local raw='' digits value
    [ -r "$1" ] || return 1
    IFS= read -r raw <"$1" || [ -n "$raw" ] || return 1
    [[ "$raw" =~ ^-?[0-9]{1,6}$ ]] || return 1
    digits=${raw#-}; value=$((10#$digits))
    if [[ "$raw" = -* ]]; then value=$((-value)); fi
    [ "$value" -ge -100000 ] && [ "$value" -le 250000 ] || return 1
    DASH_SENSOR_VALUE=$value
}
dashboard_collect_temperature() {
    local root="${SEC_DASH_SYS_ROOT:-/sys}" node input sensor label source fault
    local best_cpu='' cpu_source='' best_any='' any_source=''
    for node in "$root"/class/thermal/thermal_zone* "$root"/class/hwmon/hwmon*; do
        [ -d "$node" ] || continue
        sensor=''
        if [ -r "$node/type" ]; then IFS= read -r sensor <"$node/type" || true
        elif [ -r "$node/name" ]; then IFS= read -r sensor <"$node/name" || true; fi
        [ -n "$sensor" ] || sensor=${node##*/}
        for input in "$node/temp" "$node"/temp[0-9]*_input; do
            [ -r "$input" ] || continue
            if [[ "$input" = *_input ]]; then
                if [ -r "${input%_input}_enable" ]; then
                    fault=''
                    IFS= read -r fault <"${input%_input}_enable" || true
                    [ "$fault" = 1 ] || continue
                fi
                fault=''
                if [ -r "${input%_input}_fault" ]; then
                    IFS= read -r fault <"${input%_input}_fault" || true
                    [ "$fault" = 0 ] || continue
                fi
            fi
            dashboard_temperature_read "$input" || continue
            label=''
            if [[ "$input" = *_input ]] && [ -r "${input%_input}_label" ]; then
                IFS= read -r label <"${input%_input}_label" || true
            fi
            source=$sensor; [ -z "$label" ] || source="$sensor / $label"
            if [ -z "$best_any" ] || [ "$DASH_SENSOR_VALUE" -gt "$best_any" ]; then
                best_any=$DASH_SENSOR_VALUE any_source=$source
            fi
            if [[ "${source,,}" =~ (cpu|pkg_temp|coretemp|k10temp|k8temp|zenpower|package|soc) ]]; then
                if [ -z "$best_cpu" ] || [ "$DASH_SENSOR_VALUE" -gt "$best_cpu" ]; then
                    best_cpu=$DASH_SENSOR_VALUE cpu_source=$source
                fi
            fi
        done
    done
    if [ -n "$best_cpu" ]; then DASH_TEMP_MILLI=$best_cpu DASH_TEMP_SOURCE=$cpu_source
    elif [ -n "$best_any" ]; then DASH_TEMP_MILLI=$best_any DASH_TEMP_SOURCE=$any_source; fi
    return 0
}
dashboard_collect_disk() {
    local listing filesystem total used available percent mountpoint rest
    command -v df >/dev/null 2>&1 || return 0
    # -l excludes network filesystems; query only / instead of probing every mount.
    if command -v timeout >/dev/null 2>&1; then
        listing=$(LC_ALL=C timeout --kill-after=1s 2s df -Pk -l / 2>/dev/null) || return 0
    else
        listing=$(LC_ALL=C df -Pk -l / 2>/dev/null) || return 0
    fi
    while read -r filesystem total used available percent mountpoint rest; do
        [ -n "$filesystem" ] && [ "${mountpoint:-}" = / ] && [ -z "${rest:-}" ] || continue
        dashboard_uint "${total:-}" || continue
        total=$DASH_METRIC_NUMBER; [ "$total" -gt 0 ] || continue
        dashboard_uint "${used:-}" || continue
        used=$DASH_METRIC_NUMBER
        # A full filesystem may report negative available blocks.
        if [[ "${available:-}" =~ ^-[0-9]{1,15}$ ]]; then available=0; fi
        dashboard_uint "${available:-}" || continue
        available=$DASH_METRIC_NUMBER
        [[ "${percent:-}" =~ ^[0-9]{1,5}%$ ]] || continue
        dashboard_uint "${percent%%%}" || continue
        percent=$DASH_METRIC_NUMBER
        [ "$percent" -le 100 ] || percent=100
        DASH_DISK_TOTAL_KIB=$total DASH_DISK_USED_KIB=$used DASH_DISK_AVAILABLE_KIB=$available DASH_DISK_PERCENT=$percent
        break
    done <<< "$listing"
    return 0
}
dashboard_collect_metrics() {
    DASH_CPU_MODEL='' DASH_CPU_CORES='' DASH_CPU_PERCENT='' DASH_LOAD=''
    DASH_MEM_USED_KIB='' DASH_MEM_TOTAL_KIB='' DASH_MEM_PERCENT=''
    DASH_SWAP_USED_KIB='' DASH_SWAP_TOTAL_KIB='' DASH_SWAP_PERCENT=''
    DASH_UPTIME_SECONDS='' DASH_TEMP_MILLI='' DASH_TEMP_SOURCE=''
    DASH_DISK_USED_KIB='' DASH_DISK_TOTAL_KIB='' DASH_DISK_AVAILABLE_KIB='' DASH_DISK_PERCENT=''
    local uptime_value='' rest
    dashboard_collect_cpu
    dashboard_collect_memory
    dashboard_collect_temperature
    dashboard_collect_disk
    if [ -r "${SEC_DASH_PROC_ROOT:-/proc}/uptime" ]; then
        IFS=' ' read -r uptime_value rest <"${SEC_DASH_PROC_ROOT:-/proc}/uptime" || true
        if [[ "$uptime_value" =~ ^[0-9]{1,15}([.][0-9]+)?$ ]] && dashboard_uint "${uptime_value%%.*}"; then
            DASH_UPTIME_SECONDS=$DASH_METRIC_NUMBER
        fi
    fi
    return 0
}

dashboard_width() {
    local columns=${COLUMNS:-}
    if ! [[ "$columns" =~ ^[0-9]{1,3}$ ]] || ((10#$columns < 20)); then
        columns=80
        if [ -t 1 ] && command -v tput >/dev/null 2>&1; then columns=$(tput cols 2>/dev/null) || columns=80; fi
    fi
    [[ "$columns" =~ ^[0-9]{1,3}$ ]] || columns=80
    DASH_WIDTH=$((10#$columns))
    ((DASH_WIDTH >= 20)) || DASH_WIDTH=20
    ((DASH_WIDTH <= 100)) || DASH_WIDTH=100
    return 0
}
dashboard_text_locale() {
    [ -z "${DASH_TEXT_LOCALE:-}" ] || return 0
    DASH_TEXT_LOCALE=$(locale -a 2>/dev/null | awk 'tolower($0) ~ /^c\.utf-?8$/ {print; exit}')
    DASH_TEXT_LOCALE=${DASH_TEXT_LOCALE:-C}
}
dashboard_cell() {
    # Fit display cells rather than bytes; CJK labels occupy two terminal columns.
    local text=$1 limit=$2 char code size i used=0 result='' clean
    local LC_ALL=${DASH_TEXT_LOCALE:-C}
    clean=$(printf '%s' "$text" | LC_ALL=C tr -d '[:cntrl:]')
    for ((i=0;i<${#clean};i++)); do
        char=${clean:i:1}; printf -v code '%d' "'$char"; size=1
        if ((code >= 0x1100 && (code <= 0x115f || code == 0x2329 || code == 0x232a ||
             (code >= 0x2e80 && code <= 0xa4cf && code != 0x303f) ||
             (code >= 0xac00 && code <= 0xd7a3) || (code >= 0xf900 && code <= 0xfaff) ||
             (code >= 0xfe10 && code <= 0xfe19) || (code >= 0xfe30 && code <= 0xfe6f) ||
             (code >= 0xff00 && code <= 0xff60) || (code >= 0xffe0 && code <= 0xffe6) ||
             (code >= 0x1f300 && code <= 0x1faff) || (code >= 0x20000 && code <= 0x3fffd)))); then size=2; fi
        if (( (code >= 0x300 && code <= 0x36f) || (code >= 0xfe00 && code <= 0xfe0f) || code == 0x200d )); then size=0; fi
        if ((used+size>limit)); then break; fi
        result+=$char; used=$((used+size))
    done
    printf -v DASH_CELL '%s%*s' "$result" "$((limit-used))" ''
}
dashboard_rule() {
    local edge=+ fill
    printf -v fill '%*s' "$((DASH_WIDTH-2))" ''
    fill=${fill// /-}
    printf '%s%s%s%s%s\n' "$CYAN" "$edge" "$fill" "$edge" "$RESET"
}
dashboard_row() {
    local left=$1 right=${2:-} color=${3:-$WHITE} right_color=${4:-${3:-$WHITE}} a b span=$((DASH_WIDTH-4)) half
    if [ -n "$right" ] && ((DASH_WIDTH>=70)); then
        half=$(((span-3)/2))
        dashboard_cell "$left" "$half"; a=$DASH_CELL
        dashboard_cell "$right" "$((span-half-3))"; b=$DASH_CELL
        printf '%s| %s%s%s | %s%s %s|%s\n' "$CYAN" "$color" "$a" "$GREY" "$right_color" "$b" "$CYAN" "$RESET"
    else
        dashboard_cell "$left" "$span"
        printf '%s| %s%s %s|%s\n' "$CYAN" "$color" "$DASH_CELL" "$CYAN" "$RESET"
        if [ -n "$right" ]; then dashboard_row "$right" '' "$right_color"; fi
    fi
}
dashboard_size() {
    local value=${1:-} scaled unit=KiB
    if ! dashboard_uint "$value"; then DASH_SIZE='不可用'; return 0; fi
    value=$DASH_METRIC_NUMBER
    if ((value>=1073741824)); then scaled=$(((value*10+536870912)/1073741824)); unit=TiB
    elif ((value>=1048576)); then scaled=$(((value*10+524288)/1048576)); unit=GiB
    elif ((value>=1024)); then scaled=$(((value*10+512)/1024)); unit=MiB
    else DASH_SIZE="$value KiB"; return 0; fi
    DASH_SIZE="$((scaled/10)).$((scaled%10)) $unit"
}
dashboard_usage() {
    local label=$1 percent=${2:-} cells=10 filled empty
    DASH_USAGE="$label  不可用"
    [[ "$percent" =~ ^[0-9]{1,3}$ ]] && ((10#$percent<=100)) || return 0
    if ((DASH_WIDTH<40)); then cells=5; fi
    filled=$(((10#$percent*cells+50)/100)); empty=$((cells-filled))
    local on off
    printf -v on '%*s' "$filled" ''; on=${on// /#}
    printf -v off '%*s' "$empty" ''; off=${off// /-}
    printf -v DASH_USAGE '%s [%s%s] %s%%' "$label" "$on" "$off" "$percent"
}
dashboard_capacity() {
    local used=$1 total=$2 first
    dashboard_size "$used"; first=$DASH_SIZE
    dashboard_size "$total"; DASH_CAPACITY="$first / $DASH_SIZE"
}
dashboard_usage_color() {
    DASH_USAGE_COLOR=$GREY
    [[ "${1:-}" =~ ^[0-9]{1,3}$ ]] || return 0
    if ((10#$1>=90)); then DASH_USAGE_COLOR=$RED
    elif ((10#$1>=75)); then DASH_USAGE_COLOR=$YELLOW
    else DASH_USAGE_COLOR=$GREEN; fi
}
dashboard_collect_identity() {
    local key value root=${SEC_DASH_ETC_ROOT:-/etc} rest
    DASH_OS_NAME='' DASH_HOST='' DASH_IP='' DASH_KERNEL='' DASH_USER='' DASH_TIME=''
    if [ -r "$root/os-release" ]; then
        while IFS='=' read -r key value; do
            [ "$key" = PRETTY_NAME ] || continue
            if [[ "$value" = \"*\" || "$value" = \'*\' ]]; then value=${value:1:${#value}-2}; fi
            DASH_OS_NAME=$value; break
        done <"$root/os-release"
    fi
    DASH_HOST=$(hostname 2>/dev/null) || true
    value=$(hostname -I 2>/dev/null) || value=''
    read -r DASH_IP rest <<<"$value" || true
    DASH_KERNEL=$(uname -r 2>/dev/null) || true
    DASH_USER=$(id -un 2>/dev/null) || true
    DASH_TIME=$(date '+%m-%d %H:%M:%S' 2>/dev/null) || true
}
dashboard_render() {
    local mode='在线模式' cpu mem disk swap mem_size disk_size swap_size up='不可用' temp='不可用' n magnitude sign=''
    local cpu_color mem_color disk_color swap_color
    dashboard_width; dashboard_text_locale
    dashboard_collect_identity
    [ "$SEC_LOCAL_MODE" != 1 ] || mode='本地模式'
    dashboard_rule
    if ((DASH_WIDTH>=58)); then dashboard_row "Linux Server Toolbox v$SEC_TOOLBOX_VERSION" "$mode" "$BOLD$CYAN"
    else dashboard_row 'Linux Server Toolbox' '' "$BOLD$CYAN"; dashboard_row "v$SEC_TOOLBOX_VERSION | $mode"; fi
    dashboard_rule
    dashboard_row "系统  ${DASH_OS_NAME:-不可用}" "内核  ${DASH_KERNEL:-不可用}"
    dashboard_row "主机  ${DASH_HOST:-不可用}" "IP    ${DASH_IP:-不可用}"
    dashboard_row "CPU   ${DASH_CPU_MODEL:-不可用}"
    dashboard_rule
    dashboard_usage CPU "${DASH_CPU_PERCENT:-}"; cpu=$DASH_USAGE
    dashboard_usage 内存 "${DASH_MEM_PERCENT:-}"; mem=$DASH_USAGE
    dashboard_usage '磁盘 /' "${DASH_DISK_PERCENT:-}"; disk=$DASH_USAGE
    dashboard_usage Swap "${DASH_SWAP_PERCENT:-}"; swap=$DASH_USAGE
    dashboard_usage_color "${DASH_CPU_PERCENT:-}"; cpu_color=$DASH_USAGE_COLOR
    dashboard_usage_color "${DASH_MEM_PERCENT:-}"; mem_color=$DASH_USAGE_COLOR
    dashboard_usage_color "${DASH_DISK_PERCENT:-}"; disk_color=$DASH_USAGE_COLOR
    dashboard_usage_color "${DASH_SWAP_PERCENT:-}"; swap_color=$DASH_USAGE_COLOR
    dashboard_capacity "${DASH_MEM_USED_KIB:-}" "${DASH_MEM_TOTAL_KIB:-}"; mem_size=$DASH_CAPACITY
    dashboard_capacity "${DASH_DISK_USED_KIB:-}" "${DASH_DISK_TOTAL_KIB:-}"; disk_size=$DASH_CAPACITY
    dashboard_capacity "${DASH_SWAP_USED_KIB:-}" "${DASH_SWAP_TOTAL_KIB:-}"; swap_size=$DASH_CAPACITY
    if [ "${DASH_SWAP_TOTAL_KIB:-}" = 0 ]; then swap='Swap  未启用'; swap_size='未配置交换空间'; fi
    dashboard_row "$cpu" "$mem" "$cpu_color" "$mem_color"
    dashboard_row "逻辑核数  ${DASH_CPU_CORES:-不可用}" "$mem_size" "$GREY"
    dashboard_row "$disk" "$swap" "$disk_color" "$swap_color"
    dashboard_row "$disk_size" "$swap_size" "$GREY"
    if [ -n "${DASH_DISK_AVAILABLE_KIB:-}" ]; then
        dashboard_size "$DASH_DISK_AVAILABLE_KIB"
        dashboard_row "根分区可用  $DASH_SIZE" '' "$GREY"
    fi
    dashboard_row "负载  ${DASH_LOAD:-不可用}  (1/5/15 min)"
    if [[ "${DASH_TEMP_MILLI:-}" =~ ^-?[0-9]{1,6}$ ]]; then
        n=$DASH_TEMP_MILLI; magnitude=${n#-}; magnitude=$((10#$magnitude))
        [[ "$n" != -* ]] || sign='-'
        magnitude=$(((magnitude+50)/100))
        temp="$sign$((magnitude/10)).$((magnitude%10)) °C | ${DASH_TEMP_SOURCE:-硬件传感器}"
    fi
    dashboard_row "温度  $temp"
    if dashboard_uint "${DASH_UPTIME_SECONDS:-}"; then
        n=$DASH_METRIC_NUMBER
        up="$((n/86400))天 $((n/3600%24))时 $((n/60%60))分"
    fi
    dashboard_row "运行  $up" "$DASH_TIME | ${DASH_USER:-未知用户}" "$GREY"
    dashboard_rule
    dashboard_row '[r] 刷新状态  [10] 详细检查' '' "$GREY"
    dashboard_rule
}
show_dashboard() {
    if [ -t 1 ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-dumb}" != dumb ]; then printf '\033[H\033[2J'; fi
    dashboard_collect_metrics
    dashboard_render
}

# --- 核心函数：下载 ---
download_script() {
    local name="$1"
    case "$name" in
        install.sh|system-hardening.sh|ssh-policy.sh|ping-control.sh|network-acceleration.sh|miscellaneous.sh|dns-manager.sh|local-server.sh|lib/docker.sh|lib/swap.sh|lib/certificate.sh|lib/platform.sh|lib/apt.sh|lib/bbr.sh|lib/fail2ban.sh|lib/apt-rewrite.awk|platforms/debian.sh|platforms/ubuntu.sh|platforms/rhel.sh) ;;
        *) ui_fail "无效组件路径: $name"; return 1 ;;
    esac
    local url="${GITHUB_BASE}/${name}" mirror
    if [ -L "$name" ] || [ -L "$(dirname -- "$name")" ] || { [ -e "$name" ] && [ ! -f "$name" ]; }; then
        ui_fail "组件路径含符号链接或不是普通文件: $name"
        return 1
    fi
    local mirror_file="${SEC_GITHUB_ACCEL_FILE:-/etc/sec-toolbox/github-mirrors}"
    # 网络加速模块保存的首选源在下一次下载时生效；按数据读取，绝不 source 配置。
    if [ -f "$mirror_file" ] && [ ! -L "$mirror_file" ]; then
        while IFS= read -r mirror || [ -n "$mirror" ]; do
            [[ "$mirror" =~ ^https://[a-zA-Z0-9.-]+(:[0-9]{1,5})?(/[a-zA-Z0-9./:_-]*)?$ ]] || continue
            url="${mirror%/}/aichenshidelibing/linux-server-toolbox/main/${name}"
            break
        done < "$mirror_file"
    fi

    if [ "$SEC_LOCAL_MODE" = 1 ]; then
        if [ -f "$name" ] && validate_component "$name" "$name"; then
            echo -e "${GREY}[本地] 已就绪 $name${RESET}"
            return 0
        fi
        echo -e "${RED}失败 (本地组件 $name 缺失或校验失败)${RESET}"
        return 1
    fi

    local tmp ok=0
    mkdir -p -- "$(dirname "$name")" || return 1
    tmp=$(mktemp "$(dirname "$name")/.$(basename "$name").XXXXXX") || return 1
    echo -ne "${CYAN}${I_DL} 正在获取 ${name}... ${RESET}"
    if cmd_exists wget; then
        wget -q --https-only --max-redirect=0 --timeout=15 --tries=2 -O "$tmp" "$url" && ok=1
    elif cmd_exists curl; then
        curl -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 10 --max-time 60 -o "$tmp" "$url" && ok=1
    fi
    # 下载失败/HTML 错误页不能覆盖已有可用脚本；标记和语法检查不是签名验证。
    if [ "$ok" -eq 1 ] && [ -s "$tmp" ] &&
       sed -i 's/\r$//' "$tmp" && grep -Fxq "# $TAG_MARKER" "$tmp" && validate_component "$name" "$tmp"; then
        if chmod 0700 "$tmp" && mv -fT -- "$tmp" "$name"; then
            echo -e "${GREEN}成功${RESET}"
            return 0
        fi
    fi
    rm -f -- "$tmp"
    echo -e "${RED}失败 (下载或校验失败，原文件未替换)${RESET}"
    return 1
}

# 公共逻辑只维护一份，平台适配文件仅下载当前发行版对应的一份。
validate_component() {
    if [[ "$1" == *.awk ]]; then
        awk -f "$2" /dev/null >/dev/null
    else
        bash -n "$2"
    fi
}
ensure_platform() {
    [ ! -L lib ] && [ ! -L lib/platform.sh ] || return 1
    if [ ! -f lib/platform.sh ]; then download_script lib/platform.sh || return 1; fi
    source ./lib/platform.sh
    detect_platform || return 1
}
download_module() {
    local name="$1" part
    if [ "$name" = ssh-policy.sh ]; then
        download_script lib/fail2ban.sh || return 1
    fi
    if [ "$name" = miscellaneous.sh ]; then
        for part in lib/platform.sh lib/docker.sh lib/swap.sh lib/certificate.sh; do
            download_script "$part" || return 1
        done
    fi
    if [ "$name" = system-hardening.sh ]; then
        download_script lib/platform.sh || return 1
        source ./lib/platform.sh
        detect_platform || return 1
        for part in lib/apt.sh lib/bbr.sh lib/fail2ban.sh lib/apt-rewrite.awk "platforms/$SEC_PLATFORM.sh" ssh-policy.sh; do
            download_script "$part" || return 1
        done
    fi
    download_script "$name"
}

# --- 启动预检查：检查远端是否有更新版本（可跳过） ---
check_update() {
    [ "$SEC_LOCAL_MODE" = 1 ] && return 0
    [ "$SEC_UPDATE_CHECK" != 1 ] && return 0
    local remote_ver="" tmp upd
    tmp=$(mktemp 2>/dev/null) || return 1
    if cmd_exists curl; then
        curl -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 3 --max-time 8 -o "$tmp" "$SEC_TOOLBOX_VERSION_URL" >/dev/null 2>&1
    elif cmd_exists wget; then
        wget -q --https-only --max-redirect=0 -O "$tmp" --timeout=5 --tries=1 "$SEC_TOOLBOX_VERSION_URL" >/dev/null 2>&1
    fi
    if [ -s "$tmp" ]; then
        remote_ver=$(grep -E '^# SEC_TOOLBOX_VERSION=' "$tmp" 2>/dev/null | head -1 | cut -d= -f2 | tr -d '[:space:]')
    fi
    rm -f -- "$tmp" 2>/dev/null
    [[ "$remote_ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 0
    [ "$remote_ver" != "$SEC_TOOLBOX_VERSION" ] || return 0
    [ "$(printf '%s\n' "$SEC_TOOLBOX_VERSION" "$remote_ver" | sort -V | tail -n1)" = "$remote_ver" ] || return 0
    echo -e "${YELLOW}${I_WARN} 远端版本: $remote_ver (本地: $SEC_TOOLBOX_VERSION)${RESET}"
    echo -ne "${CYAN}是否进入 [9] 下载中心更新? (y/N/s=永久跳过本次会话): ${RESET}"
    read -r upd
    case "$upd" in
        y|Y|yes|YES) menu_download; return 0 ;;
        s|S|skip)   SEC_UPDATE_CHECK=0; return 0 ;;
        *)          return 0 ;;
    esac
}

# --- 本地自检：语法与基础完整性 ---
self_check() {
    local scripts="install.sh system-hardening.sh ssh-policy.sh ping-control.sh network-acceleration.sh miscellaneous.sh dns-manager.sh local-server.sh lib/docker.sh lib/swap.sh lib/certificate.sh lib/platform.sh lib/apt.sh lib/apt-rewrite.awk lib/bbr.sh lib/fail2ban.sh platforms/${SEC_PLATFORM:-unknown}.sh"
    local failed=0 err script
    err=$(mktemp) || return 1

    echo ""
    echo -e "${BOLD}${I_CHECK} 本地自检 / 语法检查${RESET}"
    ui_line
    for script in $scripts; do
        if [ ! -f "$script" ]; then
            echo -e "${YELLOW}${I_WARN} $script 不存在，跳过。${RESET}"
            continue
        fi

        echo -ne "${CYAN}检查 $script ... ${RESET}"
        if validate_component "$script" "$script" 2>"$err"; then
            echo -e "${GREEN}通过${RESET}"
        else
            echo -e "${RED}失败${RESET}"
            sed 's/^/    /' "$err"
            failed=1
        fi
    done
    rm -f "$err"
    ui_line

    if [ "$failed" -eq 0 ]; then
        ui_ok "自检完成，未发现 Bash / AWK 语法错误。"
    else
        ui_fail "发现语法错误，请先修复后再运行加固功能。"
    fi
    echo -ne "${YELLOW}${I_INFO} 按任意键返回主菜单...${RESET}"
    read -n 1 -s -r
}

# --- 子菜单：下载管理 ---
menu_download() {
    while true; do
        show_dashboard
        echo -e "${BOLD}下载/更新中心${RESET}"
        ui_line
        echo " [1] 下载 system-hardening.sh (全能管家/修复)"
        echo " [2] 下载 ssh-policy.sh (SSH密钥配置)"
        echo " [3] 下载 ping-control.sh (网络隐身/禁Ping)"
        ui_line
        echo " [4] 拉取 network-acceleration.sh (WARP + GitHub加速源自动配置 - 按需)"
        echo " [5] 下载 miscellaneous.sh (杂项：Docker / Swap / 证书 - 按需)"
        echo " [6] 下载 dns-manager.sh (多源判定并配置 DNS - 按需)"
        echo " [7] 下载 local-server.sh (本地服务器：巡检 / 网络 / 硬件 / 服务 / 日志)"
        echo " [8] 更新 install.sh (主控台)"
        echo " [a] 一键更新所有脚本 (All)"
        echo " [q] 返回主菜单"
        ui_line
        echo -ne "${CYAN}请输入选择: ${RESET}"
        read -r dl_choice || return 0

        case "$dl_choice" in
            1) download_module "system-hardening.sh"; sleep 1 ;;
            2) download_module "ssh-policy.sh"; sleep 1 ;;
            3) download_module "ping-control.sh"; sleep 1 ;;
            4) download_script "network-acceleration.sh"; sleep 1 ;;
            5) download_module "miscellaneous.sh"; sleep 1 ;;
            6) download_script "dns-manager.sh"; sleep 1 ;;
            7) download_module "local-server.sh"; sleep 1 ;;
            8) download_script "install.sh"; sleep 1 ;;
            a|A) local failed=0
                for s in system-hardening.sh ssh-policy.sh ping-control.sh network-acceleration.sh miscellaneous.sh dns-manager.sh local-server.sh; do download_module "$s" || failed=1; done
                download_script install.sh || failed=1
                if [ "$failed" -eq 0 ]; then ui_ok "同步完成。"; else ui_fail "部分脚本下载失败，已保留原文件。"; fi
                sleep 1; return ;;
            q|Q) return ;;
        esac
    done
}

# --- 核心功能：清理脚本 ---
cleanup_scripts() {
    echo ""
    echo -e "${YELLOW}${I_WARN} 即将通过特征码扫描并清理本工具箱的所有子脚本...${RESET}"
    local current_script="$SCRIPT_FILE" candidate
    local files=()
    local f

    for f in *.sh lib/*.sh lib/*.awk platforms/*.sh; do
        [ -e "$f" ] || continue
        candidate=$(readlink -f -- "$SCRIPT_DIR/$f") || continue
        [ "$candidate" = "$current_script" ] && continue
        [ -f "$f" ] && [ ! -L "$f" ] && [ ! -L "$(dirname -- "$f")" ] || continue
        grep -Fxq -- "# $TAG_MARKER" "$f" 2>/dev/null && files+=("$f")
    done

    if [ "${#files[@]}" -gt 0 ]; then
        printf "%s发现待删文件:%s\n" "$WHITE" "$RESET"
        printf "  ${YELLOW}%s${RESET}\n" "${files[@]}"
        read -rp "确认清理？(yes/no): " c
        if [ "$c" == "yes" ]; then
            if rm -f -- "${files[@]}"; then ui_ok "清理完成。"; else ui_fail "部分文件清理失败。"; fi
        else
            echo "已取消。"
        fi
    else
        echo "未发现可清理脚本。"
    fi
    sleep 1.5
}

# --- 主菜单循环 ---
main_menu() {
    while true; do
        show_dashboard
        st() { [ -f "$1" ] && echo "${GREEN}已就绪${RESET}" || echo "${GREY}未下载${RESET}"; }
        
        echo -e "${BOLD}工具列表${RESET}"
        ui_line
        printf " [1] %-30s [状态: %s]\n" "基础管家 (system-hardening.sh)" "$(st system-hardening.sh)"
        echo -e "     ${GREY}└─ APT源优化 / 基础工具 / SSH低风险项 / 权限与日志修复${RESET}"
        printf " [2] %-30s [状态: %s]\n" "SSH策略中心 (ssh-policy.sh)" "$(st ssh-policy.sh)"
        echo -e "     ${GREY}└─ 密钥部署 / 改端口 / 密码登录 / Root登录策略 / 回滚${RESET}"
        printf " [3] %-30s [状态: %s]\n" "网络隐身 (ping-control.sh)" "$(st ping-control.sh)"
        echo -e "     ${GREY}└─ 开启或关闭禁 Ping / 隐藏服务器存活状态${RESET}"
        [ -f "network-acceleration.sh" ] && { printf " [4] %-30s [状态: %s]\n" "出口与加速源 (network-acceleration.sh)" "$(st network-acceleration.sh)"; echo -e "     ${GREY}└─ WARP 安装 / GitHub 镜像源自动配置${RESET}"; }
        ui_line
        printf " [5] %-30s [状态: %s]\n" "杂项 (miscellaneous.sh)" "$(st miscellaneous.sh)"
        echo -e "     ${GREY}└─ Docker 安装源自动兜底 / 可信镜像配置 / Swap / 证书申请与续期${RESET}"
        printf " [6] %-30s [状态: %s]\n" "智能 DNS (dns-manager.sh)" "$(st dns-manager.sh)"
        echo -e "     ${GREY}└─ 多地理源投票判定，检查托管方式后配置适用 DNS${RESET}"
        echo " [7] 本地自检 (检查脚本语法)"
        echo " [8] 智能清理 (清理所有工具脚本)"
        echo " [9] 下载中心 (单独下载或批量更新)"
        printf " [10] %-30s [状态: %s]\n" "本地服务器 (local-server.sh)" "$(st local-server.sh)"
        echo -e "     ${GREY}└─ 一键巡检、进程和目录排行、网卡速率、IP / DNS、服务与日志${RESET}"
        echo " [q] 退出主控台"
        ui_line
        echo -ne "${CYAN}请选择操作编号: ${RESET}"
        read -r CHOICE || return 0

        case "$CHOICE" in
            [1-6]|10)
                local S
                case "$CHOICE" in
                    1) S=system-hardening.sh ;;
                    2) S=ssh-policy.sh ;;
                    3) S=ping-control.sh ;;
                    4) S=network-acceleration.sh ;;
                    5) S=miscellaneous.sh ;;
                    6) S=dns-manager.sh ;;
                    10) S=local-server.sh ;;
                esac
                if [ -f "$S" ]; then bash ./"$S"
                else ui_fail "$S 缺失，请先选 9 进入下载中心。"; sleep 2; fi ;;
            7) self_check ;;
            8) cleanup_scripts ;;
            9) menu_download ;;
            r|R) ;;
            q|Q) echo -e "${CYAN}感谢使用，再见。${RESET}"; exit 0 ;;
        esac
    done
}

# --- 前置检查 ---
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
[ "$(id -u)" -eq 0 ] || { echo -e "${RED}${I_FAIL} 错误: 请使用 root 权限运行。${RESET}"; exit 1; }

# 先识别明确支持的发行版，再下载对应组件。
ensure_platform || exit 1
printf "检测到: %s %s (%s)，适配: %s\n" "$SEC_OS_ID" "$SEC_OS_VERSION" "$SEC_ARCH" "$SEC_PLATFORM"

# 启动预检查：检测远端版本
[ "$SEC_LOCAL_MODE" = 1 ] || check_update

# 基础加固与 SSH 策略默认自动下载；其他模块按需获取。
NEED_INIT=0
for core in system-hardening.sh ssh-policy.sh lib/apt.sh lib/bbr.sh lib/fail2ban.sh lib/apt-rewrite.awk "platforms/$SEC_PLATFORM.sh"; do
    [ ! -f "$core" ] && NEED_INIT=1
done

if [ "$NEED_INIT" = 1 ] && [ "$SEC_LOCAL_MODE" != 1 ]; then
    show_dashboard
    echo -e "${YELLOW}${I_WARN} 检测到核心组件缺失，正在进行初始化下载...${RESET}"
    download_module "system-hardening.sh" || exit 1
    sleep 1
fi

if [ "$NEED_INIT" = 1 ] && [ "$SEC_LOCAL_MODE" = 1 ]; then
    ui_fail "本地模式组件不完整，请使用完整项目或联网下载当前系统组件。"
    exit 1
fi
main_menu

fi
