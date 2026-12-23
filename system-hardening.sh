#!/usr/bin/env bash
# <SEC_SCRIPT_MARKER_v2.3>
# Linux 基础安全加固

export LC_ALL=C
export DEBIAN_FRONTEND=noninteractive
export UCF_FORCE_CONFFOLD=1
JOURNAL_CONFIG=/etc/systemd/journald.conf

# =======================================================================
# [核心交互修复] 信号管理
# =======================================================================
# 1. 正常退出时的逻辑 (当脚本自然结束时)
finish_trap() {
    echo -e "\n\033[33m[系统提示] 脚本执行结束。按回车键继续...\033[0m"
    read -r
}
# 默认开启 EXIT 陷阱
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    trap finish_trap EXIT

# 2. [关键修复] 捕获 Ctrl+C (INT)
# 立即解除 EXIT 陷阱，防止二次暂停，直接退出当前脚本返回 install.sh
    trap 'trap - EXIT; echo -e "\n\033[33m[用户强制终止] 正在返回主菜单...\033[0m"; exit 0' INT
fi
# =======================================================================

# --- [UI 自适应] ---
[ "${USE_EMOJI:-}" == "" ] && { [[ "${LANG:-}" =~ "UTF-8" ]] && USE_EMOJI="1" || USE_EMOJI="0"; }
RED=$(printf '\033[31m'); GREEN=$(printf '\033[32m'); YELLOW=$(printf '\033[33m'); BLUE=$(printf '\033[34m'); 
CYAN=$(printf '\033[36m'); GREY=$(printf '\033[90m'); RESET=$(printf '\033[0m'); BOLD=$(printf '\033[1m')
I_OK=$([ "$USE_EMOJI" == "1" ] && echo "✅" || echo "[ OK ]"); I_FAIL=$([ "$USE_EMOJI" == "1" ] && echo "❌" || echo "[FAIL]")
I_INFO=$([ "$USE_EMOJI" == "1" ] && echo "ℹ️ " || echo "[INFO]"); I_WAIT=$([ "$USE_EMOJI" == "1" ] && echo "⏳" || echo "[WAIT]")
I_NET=$([ "$USE_EMOJI" == "1" ] && echo "🌐" || echo "[NET]"); I_WALL=$([ "$USE_EMOJI" == "1" ] && echo "🧱" || echo "[FW]")
I_FIX=$([ "$USE_EMOJI" == "1" ] && echo "🛠️ " || echo "[FIX]"); I_LIST=$([ "$USE_EMOJI" == "1" ] && echo "📋" || echo "[LIST]")

# --- 辅助工具 ---
ui_line() { echo -e "${GREY}--------------------------------------------------------------------------------${RESET}"; }

ui_info() { echo -e "${CYAN}${I_INFO} $*${RESET}"; }
ui_ok()   { echo -e "${GREEN}${I_OK} $*${RESET}"; }
ui_warn() { echo -e "${YELLOW}[!] $*${RESET}"; }
ui_fail() { echo -e "${RED}${I_FAIL} $*${RESET}"; }

show_spinner() {
    local pid=$1
    local delay=0.1
    local spinstr='|/-\'
    while kill -0 "$pid" 2>/dev/null; do
        local temp=${spinstr#?}
        printf " [%c]  " "$spinstr"
        local spinstr=$temp${spinstr%"$temp"}
        sleep $delay
        printf "\b\b\b\b\b\b"
    done
    printf "    \b\b\b\b"
}

check_space() { [ "$(df / | awk 'NR==2 {print $4}')" -lt 204800 ] && { ui_fail "磁盘不足 200MB，停止。"; return 1; }; return 0; }

# --- 系统与网络辅助 ---
APT_UPDATED=0; YUM_CACHED=0
SYSCTL_DROPIN="/etc/sysctl.d/99zz-sec-toolbox.conf"
SYSCTL_MARKER='# Managed by Linux Server Toolbox system-hardening.sh'

# --- [鹰眼] 网络侦测 (缺工具时降级为未检测) ---
NET_BANNER=""
init_network_insight() {
    echo -ne "${CYAN}${I_WAIT} 正在进行网络与防火墙态势感知 (约需 3 秒)...${RESET}"
    local fw_status="${GREEN}未检测到活动防火墙${RESET}"
    if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q "^Status: active$"; then fw_status="${YELLOW}UFW 运行中${RESET}"; fi
    if command -v firewall-cmd >/dev/null && firewall-cmd --state 2>/dev/null | grep -q "running"; then fw_status="${YELLOW}Firewalld 运行中${RESET}"; fi
    if command -v iptables >/dev/null && [ "$(iptables -L INPUT 2>/dev/null | wc -l)" -gt 10 ]; then fw_status="${YELLOW}Iptables 活跃${RESET}"; fi

    local icmp_status tcp_status dns_status
    if command -v ping >/dev/null 2>&1; then
        if ping -c 1 -W 1 223.5.5.5 >/dev/null 2>&1 || ping -c 1 -W 1 8.8.8.8 >/dev/null 2>&1; then icmp_status="${GREEN}ICMP${RESET}"; else icmp_status="${RED}ICMP(阻断)${RESET}"; fi
    else icmp_status="${GREY}ICMP(未检测: 缺少 ping)${RESET}"; fi

    if command -v curl >/dev/null 2>&1; then
        if curl -s --max-time 4 --connect-timeout 2 https://www.baidu.com >/dev/null 2>&1 || curl -s --max-time 4 --connect-timeout 2 https://www.google.com >/dev/null 2>&1; then tcp_status="${GREEN}TCP${RESET}"; else tcp_status="${RED}TCP(阻断)${RESET}"; fi
    elif command -v wget >/dev/null 2>&1; then
        if wget -q --tries=1 --max-redirect=0 --spider --timeout=2 https://www.baidu.com >/dev/null 2>&1 || wget -q --tries=1 --max-redirect=0 --spider --timeout=2 https://www.google.com >/dev/null 2>&1; then tcp_status="${GREEN}TCP${RESET}"; else tcp_status="${RED}TCP(阻断)${RESET}"; fi
    else tcp_status="${GREY}TCP(未检测: 缺少 curl/wget)${RESET}"; fi

    if command -v nslookup >/dev/null 2>&1; then
        if timeout 2 nslookup google.com 8.8.8.8 >/dev/null 2>&1 || timeout 2 nslookup baidu.com 223.5.5.5 >/dev/null 2>&1; then dns_status="${GREEN}DNS${RESET}"; else dns_status="${RED}DNS(阻断)${RESET}"; fi
    else dns_status="${GREY}DNS(未检测: 缺少 nslookup)${RESET}"; fi

    NET_BANNER="${BLUE}================================================================================${RESET}\n"
    NET_BANNER+="${I_WALL} 内部防火墙: [ $fw_status ]   ${I_NET} 出站: [ $icmp_status | $tcp_status | $dns_status ]\n"
    NET_BANNER+="${GREY}   (提示: 未检测不等于失败，可先安装基础工具后重新运行)${RESET}"
    echo -e "\r                                                               \r"
}

# --- 智能锁管理 ---
lock_busy() {
    local lock="$1"
    [ -f "$lock" ] || return 1
    if command -v fuser >/dev/null 2>&1; then fuser "$lock" >/dev/null 2>&1; else return 0; fi
}

handle_lock() {
    local locks=("/var/lib/dpkg/lock-frontend" "/var/lib/dpkg/lock" "/var/lib/apt/lists/lock")
    local locked="" lock
    for lock in "${locks[@]}"; do if lock_busy "$lock"; then locked="$lock"; break; fi; done
    [ -z "$locked" ] && return 0
    ui_warn "检测到包管理器锁: $locked"
    if ! command -v fuser >/dev/null 2>&1; then
        ui_warn "缺少 fuser(psmisc)，尝试自动安装..."
        if command -v apt-get >/dev/null 2>&1; then
            if apt-get install -y psmisc >/dev/null 2>&1; then
                ui_ok "psmisc 已安装。"
            else
                ui_warn "psmisc 安装失败（可能源未就绪或网络受限），已跳过等待；如仍失败请手动检查 apt/dpkg 进程。"
                command -v dpkg >/dev/null 2>&1 && dpkg --configure -a >/dev/null 2>&1
                return 0
            fi
        elif command -v dnf >/dev/null 2>&1; then
            dnf install -y psmisc >/dev/null 2>&1 || true
        elif command -v yum >/dev/null 2>&1; then
            yum install -y psmisc >/dev/null 2>&1 || true
        fi
    fi
    # 重新探测锁持有状态（若 psmisc 安装失败，fuser 仍不存在 → 假定未持有）
    locked=""
    for lock in "${locks[@]}"; do if lock_busy "$lock"; then locked="$lock"; break; fi; done
    [ -z "$locked" ] && { command -v dpkg >/dev/null 2>&1 && dpkg --configure -a >/dev/null 2>&1; return 0; }
    local count=0
    while lock_busy "$locked" && [ "$count" -lt 30 ]; do sleep 1; count=$((count+1)); done
    if lock_busy "$locked"; then ui_fail "包管理器仍被占用，请稍后重试或手动检查 apt/dpkg 进程。"; return 1; fi
    command -v dpkg >/dev/null 2>&1 && dpkg --configure -a >/dev/null 2>&1
    return 0
}

# --- 平台适配、APT 镜像测速与 BBR ---
MODULE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
for dependency in lib/platform.sh lib/apt.sh lib/bbr.sh lib/fail2ban.sh lib/apt-rewrite.awk; do
    [ -r "$MODULE_DIR/$dependency" ] || { ui_fail "缺少 $dependency，请从 install.sh 更新基础加固模块。"; return 1 2>/dev/null || exit 1; }
done
source "$MODULE_DIR/lib/platform.sh"
source "$MODULE_DIR/lib/apt.sh"
source "$MODULE_DIR/lib/bbr.sh"
source "$MODULE_DIR/lib/fail2ban.sh"

load_os_release() {
    load_platform_adapter "$MODULE_DIR"
}

# --- 安全环境预检 ---
heal_environment() {
    ui_info "正在执行环境预检..."
    load_os_release || return 1
    handle_lock || return 1
    if command -v dpkg >/dev/null 2>&1; then UCF_FORCE_CONFFOLD=1 dpkg --configure -a >/dev/null 2>&1 || return 1; fi
    ui_ok "环境准备就绪。"
}

map_package() {
    local pkg="$1"
    if command -v apt-get >/dev/null 2>&1; then
        case "$pkg" in fuser) echo psmisc;; ping) echo iputils-ping;; nslookup) echo dnsutils;; ss) echo iproute2;; netstat) echo net-tools;; *) echo "$pkg";; esac
    elif command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; then
        case "$pkg" in fuser) echo psmisc;; ping) echo iputils;; nslookup) echo bind-utils;; ss) echo iproute;; netstat) echo net-tools;; *) echo "$pkg";; esac
    else echo "$pkg"; fi
}

map_packages() {
    local out="" p mapped
    for p in "$@"; do mapped=$(map_package "$p"); case " $out " in *" $mapped "*) ;; *) out="$out $mapped";; esac; done
    echo "$out"
}

make_cache_once() {
    [ "$YUM_CACHED" -eq 1 ] && return 0
    command -v dnf >/dev/null 2>&1 && dnf makecache -y >/dev/null 2>&1 || true
    command -v yum >/dev/null 2>&1 && yum makecache -y >/dev/null 2>&1 || true
    YUM_CACHED=1
}

# --- 批量安装 ---
smart_install() {
    load_os_release || return 1
    handle_lock || return 1
    local mapped log pid
    local -a packages
    mapped=$(map_packages "$@") || return 1
    read -ra packages <<< "$mapped"
    ui_info "批量安装组件:$mapped ..."
    log=$(mktemp /tmp/sec_toolbox_install.XXXXXX) || return 1
    if command -v apt-get >/dev/null 2>&1; then
        apt_update_once || { rm -f "$log"; return 1; }
        ( UCF_FORCE_CONFFOLD=1 apt-get install -y "${packages[@]}" ) >/dev/null 2>"$log" &
    elif command -v dnf >/dev/null 2>&1; then
        make_cache_once; dnf install -y "${packages[@]}" >/dev/null 2>"$log" &
    elif command -v yum >/dev/null 2>&1; then
        make_cache_once; yum install -y "${packages[@]}" >/dev/null 2>"$log" &
    else ui_fail "未找到支持的包管理器。"; rm -f "$log"; return 1; fi
    pid=$!; show_spinner "$pid"
    if ! wait "$pid"; then
        if command -v apt-get >/dev/null 2>&1 && echo "$mapped" | grep -qw dnsutils; then
            ui_warn "dnsutils 安装失败，尝试 bind9-dnsutils 兼容包..."
            mapped=$(echo "$mapped" | sed 's/\bdnsutils\b/bind9-dnsutils/g')
            read -ra packages <<< "$mapped"
            ( UCF_FORCE_CONFFOLD=1 apt-get install -y "${packages[@]}" ) >/dev/null 2>"$log" &
            pid=$!; show_spinner "$pid"; wait "$pid" && { rm -f "$log"; return 0; }
        fi
        ui_fail "安装失败，日志:"
        tail -n 8 "$log" 2>/dev/null
        rm -f "$log"
        return 1
    fi
    rm -f "$log"
    return 0
}

# --- 数据定义 (安全精简版) ---
declare -a TITLES PROS RISKS STATUS SELECTED IS_RISKY
COUNT=0; MSG=""
SSHD_CONFIG="/etc/ssh/sshd_config"
has_sshd_config() { [ -f "$SSHD_CONFIG" ]; }

# --- BBR 能力探测 ---
init_bbr_variants() {
    local variants
    variants=$(available_bbr_variants)
    if [ -n "$variants" ]; then
        echo -e "${CYAN}${I_INFO} 当前内核可用 BBR: ${GREEN}$(printf '%s' "$variants" | tr '\n' ' ')${RESET}"
        return 0
    fi
    ui_warn "当前尚未注册 BBR；执行开启时将检测模块并准备必要工具。"
    return 1
}

# Pass the check as an argv list so paths and values are never parsed as shell code.
add_item() {
    COUNT=$((COUNT+1))
    TITLES[COUNT]=$1 PROS[COUNT]=$2 RISKS[COUNT]=$3 IS_RISKY[COUNT]=$4
    shift 4
    SELECTED[COUNT]=FALSE
    if "$@"; then
        STATUS[COUNT]=PASS
    else
        STATUS[COUNT]=FAIL
        if [ "${IS_RISKY[COUNT]}" != TRUE ]; then SELECTED[COUNT]=TRUE; fi
    fi
}

audit_bbr() {
    bbr_settings_healthy
}

refresh_bbr_audit_status() {
    local id
    for ((id=1; id<=COUNT; id++)); do
        [ "${TITLES[$id]}" = "开启 TCP BBR 加速" ] || continue
        if audit_bbr; then STATUS[$id]=PASS; else STATUS[$id]=FAIL; fi
        break
    done
}

audit_limits() {
    grep -Fxq '* soft nofile 65535' /etc/security/limits.conf &&
        grep -Fxq '* hard nofile 65535' /etc/security/limits.conf
}

audit_tools() {
    local tool
    for tool in curl wget vim git ping nslookup; do
        command -v "$tool" >/dev/null 2>&1 || return 1
    done
}

audit_mode() {
    if [ "${3:-}" = optional ] && [ ! -e "$1" ]; then return 0; fi
    [ -f "$1" ] && [ "$(stat -c %a -- "$1")" = "$2" ]
}

set_authorized_keys_mode() {
    local file=$1
    # Match the optional audit: a fresh server does not need a keys file.
    if [ ! -e "$file" ] && [ ! -L "$file" ]; then return 0; fi
    [ -f "$file" ] && [ ! -L "$file" ] || {
        ui_fail "authorized_keys 为符号链接或非普通文件，未修改: $file"
        return 1
    }
    chmod 600 -- "$file"
}

audit_sysctl() {
    [ "$(sysctl -n "$1" 2>/dev/null)" = "$2" ]
}

chrony_is_active() {
    systemctl is-active --quiet chronyd 2>/dev/null ||
        systemctl is-active --quiet chrony 2>/dev/null ||
        systemctl is-active --quiet systemd-timesyncd 2>/dev/null
}

sysctl_persist_set() {
    local key="$1" value="$2" dir tmp backup had_file=0 expected previous runtime_restored=1
    case "$key=$value" in
        net.ipv4.conf.all.accept_redirects=0|net.ipv4.tcp_syncookies=1|net.ipv4.conf.all.log_martians=1) ;;
        *) ui_fail "拒绝未允许的 sysctl 项: $key"; return 1 ;;
    esac
    dir=$(dirname -- "$SYSCTL_DROPIN")
    [ -d "$dir" ] || { ui_fail "sysctl 配置目录不存在: $dir"; return 1; }
    if [ -L "$SYSCTL_DROPIN" ] || { [ -e "$SYSCTL_DROPIN" ] && [ ! -f "$SYSCTL_DROPIN" ]; }; then
        ui_fail "拒绝覆盖非普通 sysctl 配置文件: $SYSCTL_DROPIN"; return 1
    fi
    previous=$(sysctl -n "$key" 2>/dev/null) || { ui_fail "无法读取当前 sysctl 值: $key"; return 1; }
    tmp=$(mktemp "$dir/.sec-toolbox-sysctl.XXXXXX") || return 1
    if [ -e "$SYSCTL_DROPIN" ]; then
        grep -qxF "$SYSCTL_MARKER" "$SYSCTL_DROPIN" || {
            rm -f -- "$tmp"
            ui_fail "现有文件不属于本工具，未覆盖: $SYSCTL_DROPIN"
            return 1
        }
        backup=$(mktemp "$dir/.sec-toolbox-sysctl-backup.XXXXXX") || { rm -f -- "$tmp"; return 1; }
        cp -p -- "$SYSCTL_DROPIN" "$backup" || { rm -f -- "$tmp" "$backup"; return 1; }
        had_file=1
        awk -v key="$key" -v replacement="$key = $value" '
            {
                active = $0
                sub(/[[:space:]]*#.*/, "", active)
                separator = index(active, "=")
                lhs = separator ? substr(active, 1, separator - 1) : ""
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", lhs)
                if (lhs == key) { if (!done++) print replacement; next }
            }
            { print }
            END { if (!done) print replacement }
        ' "$SYSCTL_DROPIN" >"$tmp" || { rm -f -- "$tmp" "$backup"; return 1; }
    else
        printf '%s\n%s = %s\n' "$SYSCTL_MARKER" "$key" "$value" >"$tmp" || { rm -f -- "$tmp"; return 1; }
    fi
    chmod 0644 "$tmp" && mv -f -- "$tmp" "$SYSCTL_DROPIN" || {
        rm -f -- "$tmp" "${backup:-}"
        return 1
    }
    if ! sysctl -w "$key=$value" >/dev/null 2>&1 ||
       ! expected=$(sysctl -n "$key" 2>/dev/null) || [ "$expected" != "$value" ]; then
        sysctl -w "$key=$previous" >/dev/null 2>&1 || runtime_restored=0
        if [ "$had_file" = 1 ]; then mv -f -- "$backup" "$SYSCTL_DROPIN" || ui_fail "配置回滚失败，请手动恢复 $backup"
        else rm -f -- "$SYSCTL_DROPIN"; fi
        ui_fail "sysctl $key=$value 未生效，持久配置已回滚。"
        [ "$runtime_restored" = 1 ] || ui_fail "运行时值 $key 未能恢复，请检查内核状态。"
        return 1
    fi
    [ "$had_file" = 0 ] || rm -f -- "$backup"
    ui_ok "$key=$value 已生效并写入 $SYSCTL_DROPIN"
}

# === [关键补全] 所有项目的优点和风险描述全部填满，无省略 ===
# Audit global settings after Include/default expansion. A literal grep of
# sshd_config could report a Match-only or overridden value as effective.
audit_ssh_setting() {
    awk -v key="$1" -v value="$2" '
        $1==key && (value=="banner" ? ($2!="" && $2!="none") : $2==value) { ok=1 }
        END { exit !ok }
    ' <<< "$ssh_config"
}

init_audit() {
    local ssh_config="" PATH="$PATH:/usr/sbin:/sbin"
    if has_sshd_config; then ssh_config=$(sshd -T -f "$SSHD_CONFIG" 2>/dev/null) || ssh_config=""; fi
    COUNT=0
    # 1. 基础优化
    if [ "${SEC_PLATFORM:-}" != rhel ]; then
        add_item "自动优化 APT 软件源" "清华/阿里/腾讯测速，签名验证" "修改 .list/.sources；安全更新保留官方源" TRUE false
    fi
    add_item "开启 TCP BBR 加速" "提升部分网络场景吞吐" "可能安装 procps/kmod 或当前内核官方模块包；不换内核" TRUE audit_bbr
    add_item "系统资源限制优化" "提升系统高并发处理能力" "无" FALSE audit_limits
    add_item "安装装机必备软件" "预装 curl/wget/vim/git/网络诊断工具" "占用少量磁盘空间" FALSE audit_tools

    # 2. SSH 安全（仅保留低锁死风险项；关闭密码/Root 登录请使用 ssh-policy.sh 手动确认流程）
    add_item "开启公钥认证支持" "允许使用密钥登录系统" "无" FALSE audit_ssh_setting pubkeyauthentication yes
    add_item "禁止 SSH 空密码" "防止远程直接入侵系统" "无" FALSE audit_ssh_setting permitemptypasswords no
    add_item "SSH 保活检测(10m)" "检测无响应的客户端" "不会断开正常响应的空闲连接" FALSE audit_ssh_setting clientaliveinterval 600
    add_item "SSH 登录 Banner" "显示合规性警告标语" "无" FALSE audit_ssh_setting banner banner
    add_item "禁止环境篡改" "防止通过环境变量提权" "无" FALSE audit_ssh_setting permituserenvironment no

    # 3. 权限与文件
    add_item "修正 /etc/passwd" "防止非法修改用户信息" "无" FALSE audit_mode /etc/passwd 644
    add_item "修正 /etc/shadow" "防止泄露密码哈希值" "无" FALSE audit_mode /etc/shadow 600
    add_item "修正 sshd_config" "保护 SSH 核心配置文件" "无" FALSE audit_mode "$SSHD_CONFIG" 600
    add_item "修正 authorized_keys" "保护公钥文件不被篡改" "无" FALSE audit_mode /root/.ssh/authorized_keys 600 optional

    # 4. 内核防御
    add_item "网络内核防欺骗" "防止 ICMP 重定向攻击" "无" FALSE audit_sysctl net.ipv4.conf.all.accept_redirects 0
    add_item "开启 SYN Cookie" "防御 DDoS 洪水攻击" "无" FALSE audit_sysctl net.ipv4.tcp_syncookies 1
    add_item "记录恶意数据包" "监控 Martian 来源包" "增加系统日志量" FALSE audit_sysctl net.ipv4.conf.all.log_martians 1

    # 5. 审计与更新
    add_item "时间同步(Chrony)" "确保日志时间准确可追溯" "无" FALSE chrony_is_active
    add_item "日志自动轮转(500M)" "防止日志爆满占死磁盘" "减少历史日志保留" FALSE grep -qx SystemMaxUse=500M "$JOURNAL_CONFIG"
    add_item "Fail2ban SSH 防护" "自动识别日志和 SSH 端口，封禁暴力破解 IP" "误输多次密码也会被封" TRUE fail2ban_is_protected
}

# 与 SSH 策略中心使用相同的合并/校验/回滚逻辑，不能把选项追加到
# 文件末尾（末尾可能属于 Match 块，也可能被前面的 Include 覆盖）。
apply_ssh_setting() (
    local config="$SSHD_CONFIG" library backup_dir
    library="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/ssh-policy.sh"
    [ -f "$library" ] || { ui_fail "缺少 ssh-policy.sh，请先下载 SSH 策略中心。"; return 1; }
    # shellcheck source=ssh-policy.sh
    source "$library" || return 1
    SSHD_CONFIG="$config"
    backup_dir=$(create_ssh_backup "basic-hardening") || return 1
    append_managed_block "$backup_dir" "$@" || return 1
    activate_ssh_policy "$backup_dir"
)

set_journal_limit() {
    local file=${1:-$JOURNAL_CONFIG} backup tmp
    [ -f "$file" ] && [ ! -L "$file" ] || return 1
    backup=$(mktemp "${file}.bak.XXXXXX") || return 1
    tmp=$(mktemp "${file}.XXXXXX") || { rm -f -- "$backup"; return 1; }
    if ! cp -p -- "$file" "$backup" || ! cp -p -- "$file" "$tmp" ||
       ! awk '
           /^[[:space:]]*\[/ { journal=($0 ~ /^[[:space:]]*\[Journal\][[:space:]]*$/) }
           journal && /^[[:space:]]*SystemMaxUse[[:space:]]*=/ { next }
           { print }
           journal && !written { print "SystemMaxUse=500M"; written=1 }
           END { if (!written) print "[Journal]\nSystemMaxUse=500M" }
       ' "$file" > "$tmp" || ! mv -fT -- "$tmp" "$file"; then
        rm -f -- "$backup" "$tmp"
        return 1
    fi
    if ! systemctl restart systemd-journald; then
        mv -fT -- "$backup" "$file" && systemctl restart systemd-journald ||
            ui_fail "恢复 journald 失败，请检查 $file。"
        return 1
    fi
    rm -f -- "$backup"
}

apply_fix() {
    local id=$1 limit; local title="${TITLES[$id]}"
    echo -e "   ${CYAN}${I_FIX} 加固中: $title ...${RESET}"

    case "$title" in
        "开启公钥认证支持"|"禁止 SSH 空密码"|"SSH 保活检测(10m)"|"SSH 登录 Banner"|"禁止环境篡改"|"修正 sshd_config")
            if ! has_sshd_config; then
                ui_warn "未找到 $SSHD_CONFIG，已跳过该 SSH 项。"
                return 0
            fi
            ;;
    esac

    case "$title" in
        "自动优化 APT 软件源") apply_apt_mirror_auto ;;
        "开启 TCP BBR 加速") enable_bbr_auto ;;
        "系统资源限制优化")
            for limit in soft hard; do
                grep -Fxq "* $limit nofile 65535" /etc/security/limits.conf ||
                    printf '\n* %s nofile 65535\n' "$limit" >> /etc/security/limits.conf || return 1
            done
            ui_ok "资源限制已优化。" ;;
        "安装装机必备软件") smart_install curl wget vim unzip htop git netstat fuser ping nslookup ss ca-certificates gnupg ;;
        "开启公钥认证支持") apply_ssh_setting "PubkeyAuthentication yes" ;;
        "禁止 SSH 空密码") apply_ssh_setting "PermitEmptyPasswords no" ;;
        
        "SSH 保活检测(10m)") apply_ssh_setting "ClientAliveInterval 600" ;;
        "SSH 登录 Banner")
            if [ ! -e /etc/ssh/banner_warn ] && [ ! -L /etc/ssh/banner_warn ]; then
                (set -o noclobber; echo "Restricted Access." > /etc/ssh/banner_warn) || return 1
            fi
            [ -f /etc/ssh/banner_warn ] && [ ! -L /etc/ssh/banner_warn ] &&
                apply_ssh_setting "Banner /etc/ssh/banner_warn" ;;
        "禁止环境篡改") apply_ssh_setting "PermitUserEnvironment no" ;;
        
        "修正 /etc/passwd") chmod 644 /etc/passwd ;;
        "修正 /etc/shadow") chmod 600 /etc/shadow ;;
        "修正 sshd_config") chmod 600 "$SSHD_CONFIG" ;;
        "修正 authorized_keys") set_authorized_keys_mode /root/.ssh/authorized_keys ;;
        "网络内核防欺骗") sysctl_persist_set net.ipv4.conf.all.accept_redirects 0 ;;
        "开启 SYN Cookie") sysctl_persist_set net.ipv4.tcp_syncookies 1 ;;
        "记录恶意数据包") sysctl_persist_set net.ipv4.conf.all.log_martians 1 ;;
        "时间同步(Chrony)") smart_install chrony && { systemctl enable --now chronyd >/dev/null 2>&1 || systemctl enable --now chrony >/dev/null 2>&1; } ;;
        "日志自动轮转(500M)") set_journal_limit "$JOURNAL_CONFIG" ;;
        "Fail2ban SSH 防护") install_fail2ban ;;
            
    esac
}

# --- 核心逻辑调整 ---
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
[ "$(id -u)" -eq 0 ] || { ui_fail "请以 root 运行本脚本。"; exit 1; }
load_platform_adapter "$MODULE_DIR" || exit 1
if [ "${SEC_LOCAL_MODE:-0}" != 1 ]; then init_network_insight; fi
init_audit
init_bbr_variants || true

while true; do
    clear
    echo -e "$NET_BANNER"
    echo "${BLUE}================================================================================${RESET}"
    echo "${BOLD} ID | 状态 | 名称${RESET}"
    echo "${BLUE}--------------------------------------------------------------------------------${RESET}"
    SUM_IDS=""; has_r="FALSE"
    for ((i=1; i<=COUNT; i++)); do
        if [ "${SELECTED[$i]}" == "TRUE" ]; then S_ICO="${GREEN}[ ON ]${RESET}"; else S_ICO="${GREY}[OFF ]${RESET}"; fi
        if [ "${STATUS[$i]}" == "PASS" ]; then R_ICO="${GREEN}${I_OK}${RESET}"; else R_ICO="${RED}${I_FAIL}${RESET}"; fi
        # [关键修复] 完整打印 PROS 和 RISKS，不再省略
        printf "${GREY}%2d.${RESET} %b %b %-25s ${GREY}[优点: %s] [风险: %s]${RESET}\n" "$i" "$S_ICO" "$R_ICO" "${TITLES[$i]}" "${PROS[$i]}" "${RISKS[$i]}"
        if [ "${SELECTED[$i]}" == "TRUE" ]; then SUM_IDS="${SUM_IDS}${i}, "; [ "${IS_RISKY[$i]}" == "TRUE" ] && has_r="TRUE"; fi
    done
    echo "${BLUE}================================================================================${RESET}"
    echo -e "${I_LIST} 待执行清单: ${GREEN}${SUM_IDS%, }${RESET}"
    [ -n "$MSG" ] && { echo -e "${YELLOW}${I_INFO} $MSG${RESET}"; MSG=""; }
    echo -ne "指令: a=全选 | r=开始修复 | b=BBR 检查/修复 | q=返回 | 输入编号 ID 翻转: "
    if ! read -r ri; then
        trap - EXIT
        exit 0
    fi
    case "$ri" in
        q|Q) 
            # [关键修复] 退出前解除 trap，不再暂停，直接返回主菜单
            trap - EXIT
            exit 0 
            ;; 
        a|A) for ((i=1; i<=COUNT; i++)); do SELECTED[$i]="TRUE"; done ;;
        b|B)
            bbr_settings_menu || true
            refresh_bbr_audit_status
            MSG="BBR 状态已更新。"
            ;;
        r|R) [ -z "$SUM_IDS" ] && { MSG="请先勾选！"; continue; }
            if [ "$has_r" == "TRUE" ]; then echo -ne "${RED}含风险项，确认继续? (yes/no): ${RESET}"; read -r c; [ "$c" != "yes" ] && continue; fi
            check_space || continue
            heal_environment || { MSG="环境准备失败，请稍后重试。"; continue; }
            # SSH settings already validate, reload and sync their own changes.
            # A second, unconditional reload could activate unrelated pending edits.
            failed=0
            for ((i=1; i<=COUNT; i++)); do
                [ "${SELECTED[i]}" = TRUE ] || continue
                if ! apply_fix "$i"; then
                    ui_fail "未完成: ${TITLES[i]}"
                    failed=1
                fi
            done
            trap - EXIT
            echo -ne "\n${YELLOW}流程执行完毕。按任意键返回主菜单...${RESET}"
            read -n 1 -s -r || true
            exit "$failed" ;;
        *) for n in $ri; do 
            if [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] && [ "$n" -le "$COUNT" ]; then
                n=$((10#$n))
                if [ "${SELECTED[$n]}" == "TRUE" ]; then SELECTED[$n]="FALSE"; else SELECTED[$n]="TRUE"; fi
            fi
        done ;;
    esac
done

fi
