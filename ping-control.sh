#!/usr/bin/env bash
# <SEC_SCRIPT_MARKER_v2.3>
# 服务器禁 Ping 管理工具
# 特性：内核+防火墙双重屏蔽 | 默认手动翻转 | 自适应UI | 逻辑返回主菜单

set -u
export LC_ALL=C

# ---------- [关键修复] 信号捕获逻辑 ----------
# 捕获 Ctrl+C (SIGINT) 信号，确保其优雅退出并返回主控台菜单
trap 'exit 0' INT
# --------------------------------------------

# ---------- 统一自适应 UI 区 ----------
# 优先读取主控台变量，读不到则本地检测
if [ "${USE_EMOJI:-}" == "" ]; then
    if [[ "${LANG:-}" =~ "UTF-8" ]] || [[ "${LANG:-}" =~ "utf8" ]]; then
        USE_EMOJI="1"
    else
        USE_EMOJI="0"
    fi
fi

# 颜色定义
RED=$(printf '\033[31m'); GREEN=$(printf '\033[32m'); YELLOW=$(printf '\033[33m'); BLUE=$(printf '\033[34m'); 
GREY=$(printf '\033[90m'); CYAN=$(printf '\033[36m'); WHITE=$(printf '\033[37m'); RESET=$(printf '\033[0m')
BOLD=$(printf '\033[1m')

# 根据环境定义图标
if [ "$USE_EMOJI" == "1" ]; then
    I_FAIL="❌"; I_OK="✅"; I_WARN="⚠️ "; I_INFO="ℹ️ "; I_LOCK="🚫"; I_UNLOCK="🟢"
else
    I_OK="[  OK  ]"; I_WARN="[ WARN ]"; I_FAIL="[ FAIL ]"; I_INFO="[ INFO ]"; I_LOCK="[禁]"; I_UNLOCK="[放]"
fi
# ------------------------------------

# --- 变量与数据 ---
PING_SYSCTL_FILE="/etc/sysctl.d/99-disable-ping.conf"
declare -a TITLES PROS RISKS STATUS SELECTED
COUNT=0
MSG=""
FW_TYPE="none"

# --- 辅助工具 ---
ui_info() { echo -e "${CYAN}${I_INFO} $*${RESET}"; }
ui_ok()   { echo -e "${GREEN}${I_OK} $*${RESET}"; }
ui_warn() { echo -e "${YELLOW}${I_WARN} $*${RESET}"; }
ui_fail() { echo -e "${RED}${I_FAIL} $*${RESET}"; }
cmd_exists() { command -v "$1" >/dev/null 2>&1; }

# --- 1. 防火墙自动检测 ---
detect_firewall() {
    if cmd_exists firewall-cmd && firewall-cmd --state >/dev/null 2>&1; then FW_TYPE="firewalld"; return; fi
    if cmd_exists ufw && ufw status 2>/dev/null | grep -q "^Status: active$"; then FW_TYPE="ufw"; return; fi
    if cmd_exists nft && nft list ruleset >/dev/null 2>&1; then FW_TYPE="nftables"; return; fi
    if cmd_exists iptables && iptables -S >/dev/null 2>&1; then FW_TYPE="iptables"; return; fi
    FW_TYPE="none"
}

# --- 2. 注册项目与审计 ---
nft_rule_exists() {
    nft list chain inet sec_toolbox input 2>/dev/null | grep -q 'icmp type echo-request drop' &&
        nft list chain inet sec_toolbox input 2>/dev/null | grep -q 'icmpv6 type echo-request drop'
}

nft_rule_exists_v4() {
    nft list chain inet sec_toolbox input 2>/dev/null | grep -q 'icmp type echo-request drop'
}

NFT_PING_COMMENT='SEC_TOOLBOX_DISABLE_PING_V1'
IPTABLES_PING_COMMENT='SEC_TOOLBOX_DISABLE_PING_V1'
UFW_PING_MARKER='# DISABLE_PING'
UFW_PING_RULE='-A ufw-before-input -p icmp --icmp-type echo-request -j DROP'

ufw_ping_rule_exists() {
    [ -r "$UFW_RULES" ] || return 1
    awk -v rule="$UFW_PING_RULE" '
        $0 == rule { found=1 }
        END { exit !found }
    ' "$UFW_RULES"
}

iptables_ping_rule_exists() {
    iptables -C INPUT -p icmp --icmp-type echo-request -j DROP >/dev/null 2>&1
}

iptables_ping_owned_rule_exists() {
    iptables -C INPUT -p icmp --icmp-type echo-request -m comment --comment "$IPTABLES_PING_COMMENT" -j DROP >/dev/null 2>&1
}

apply_iptables_block() {
    if iptables_ping_owned_rule_exists || iptables_ping_rule_exists; then return 0; fi
    iptables -I INPUT -p icmp --icmp-type echo-request \
        -m comment --comment "$IPTABLES_PING_COMMENT" -j DROP
}

apply_iptables_allow() {
    while iptables -D INPUT -p icmp --icmp-type echo-request -m comment \
        --comment "$IPTABLES_PING_COMMENT" -j DROP 2>/dev/null; do :; done
    if iptables_ping_owned_rule_exists; then return 1; fi
    if iptables_ping_rule_exists; then
        ui_warn '发现未带本工具标记的 iptables Ping 规则，已保留；请在原规则管理工具中处理。'
    fi
    return 0
}

ensure_nft_chain() {
    nft list table inet sec_toolbox >/dev/null 2>&1 || nft add table inet sec_toolbox
    nft list chain inet sec_toolbox input >/dev/null 2>&1 || \
        nft add chain inet sec_toolbox input '{ type filter hook input priority 0; policy accept; }'
}

apply_nft_block() {
    ensure_nft_chain || return 1
    nft list chain inet sec_toolbox input 2>/dev/null | grep -q 'icmp type echo-request drop' || \
        nft add rule inet sec_toolbox input icmp type echo-request drop comment "$NFT_PING_COMMENT" 2>/dev/null || return 1
    nft list chain inet sec_toolbox input 2>/dev/null | grep -q 'icmpv6 type echo-request drop' || \
        nft add rule inet sec_toolbox input icmpv6 type echo-request drop comment "$NFT_PING_COMMENT" 2>/dev/null
}

apply_nft_allow() {
    local listing handle failed=0
    listing=$(nft -a list chain inet sec_toolbox input 2>/dev/null) || return 0
    while IFS= read -r handle; do
        [[ "$handle" =~ ^[0-9]{1,20}$ ]] || continue
        nft delete rule inet sec_toolbox input handle "$handle" 2>/dev/null || failed=1
    done < <(printf '%s\n' "$listing" | awk -v marker="comment \"$NFT_PING_COMMENT\"" '
        index($0, marker) && ($0 ~ /icmp type echo-request drop/ || $0 ~ /icmpv6 type echo-request drop/) {
            if (match($0, /# handle [0-9]+/)) {
                value=substr($0, RSTART+9, RLENGTH-9)
                print value
            }
        }
    ')
    [ "$failed" -eq 0 ] || return 1
    listing=$(nft -a list chain inet sec_toolbox input 2>/dev/null) || listing=''
    if printf '%s\n' "$listing" | awk -v marker="comment \"$NFT_PING_COMMENT\"" '
        /icmp type echo-request drop/ || /icmpv6 type echo-request drop/ {
            if (index($0, marker) == 0) unowned=1
        }
        END { exit !unowned }
    '; then
        ui_warn '发现未带本工具标记的 nftables Ping 规则，已保留；请在原规则管理工具中处理。'
    fi
    # The table and chain may be shared. Keep them even when they are empty.
    return 0
}

UFW_RULES="/etc/ufw/before.rules"
apply_ufw_ping() {
    local mode="$1" tmp backup
    [ -f "$UFW_RULES" ] && [ ! -L "$UFW_RULES" ] || return 1
    tmp=$(mktemp) || return 1
    backup=$(mktemp) || { rm -f "$tmp"; return 1; }
    cp -p "$UFW_RULES" "$backup" || { rm -f "$tmp" "$backup"; return 1; }
    # 只管理 IPv4 Echo；规则必须位于已有 ACCEPT 之前，且重复应用不重复插入。
    if ! awk -v mode="$mode" -v marker="$UFW_PING_MARKER" -v rule="$UFW_PING_RULE" '
        $0 == marker {
            saved_marker=$0
            if (getline > 0) {
                saved_rule=$0
                if (saved_rule == rule) {
                    if (mode == "block") { print saved_marker; print saved_rule; inserted=1 }
                    next
                }
                print saved_marker
                print saved_rule
                next
            }
            print saved_marker
            next
        }
        !inserted && /^-A ufw-before-input[[:space:]]/ && mode=="block" {
            print marker
            print rule
            inserted=1
        }
        { print }
        END { if (mode=="block" && !inserted) exit 1 }
    ' "$UFW_RULES" > "$tmp" || ! cat "$tmp" > "$UFW_RULES" || ! ufw reload >/dev/null 2>&1; then
        cp -p "$backup" "$UFW_RULES"
        ufw reload >/dev/null 2>&1 || true
        rm -f "$tmp" "$backup"
        return 1
    fi
    rm -f "$tmp" "$backup"
    if [ "$mode" = allow ] && ufw_ping_rule_exists; then
        ui_warn '发现未由本工具标记的 UFW Ping 规则，已保留；请在原规则管理工具中处理。'
    fi
}

add_item() {
    COUNT=$((COUNT+1))
    TITLES[$COUNT]="$1"
    PROS[$COUNT]="$2"
    RISKS[$COUNT]="$3"
    
    # 真实状态检测
    if "$4"; then STATUS[$COUNT]="BLOCKED"; else STATUS[$COUNT]="ALLOWED"; fi
    # 未翻转的项目保持现状，不能在重新审计后默认变成“放行”。
    if [ "${STATUS[$COUNT]}" = "BLOCKED" ]; then SELECTED[$COUNT]="TRUE"; else SELECTED[$COUNT]="FALSE"; fi
}

ping_kernel_blocked() { [ "$(sysctl -n net.ipv4.icmp_echo_ignore_all 2>/dev/null)" = 1 ]; }
ping_firewalld_blocked() { firewall-cmd --query-icmp-block=echo-request >/dev/null 2>&1; }

audit_all() {
    COUNT=0
    # [1] 内核层 Sysctl
    add_item "内核层禁 Ping (仅IPv4)" "底层屏蔽，极低资源占用" "无法屏蔽 IPv6" \
        ping_kernel_blocked

    # [2] 防火墙层
    local fw_cmd="false"
    case "$FW_TYPE" in
        firewalld) fw_cmd=ping_firewalld_blocked ;;
        ufw)       fw_cmd="ufw_ping_rule_exists" ;;
        iptables)  fw_cmd="iptables_ping_rule_exists" ;;
        nftables)  fw_cmd="nft_rule_exists_v4" ;;
    esac
    
    local fw_risk="属于防火墙规则变更，不代表无法探测"
    [[ "$FW_TYPE" != nftables && "$FW_TYPE" != iptables ]] || fw_risk="nftables/iptables 规则为运行时配置，重启后可能恢复；需写入系统持久化规则"
    add_item "防火墙禁 Ping" "阻断 Echo 请求；IPv6 支持取决于后端" "$fw_risk" "$fw_cmd"
}

# Keep the legacy single-line file compatible. Never remove a file that
# contains administrator settings, and never reload unrelated sysctls.
apply_ping_kernel() {
    local desired=$1 key=net.ipv4.icmp_echo_ignore_all previous tmp file=$PING_SYSCTL_FILE
    [ ! -L "$file" ] || return 1
    if [ -e "$file" ] && { [ ! -f "$file" ] ||
        ! printf '%s = 1\n' "$key" | cmp -s - "$file"; }; then
        ui_fail "$file 含其他设置，未修改。"
        return 1
    fi
    previous=$(sysctl -n "$key" 2>/dev/null) || return 1
    [[ "$previous" =~ ^[01]$ && "$desired" =~ ^[01]$ ]] || return 1
    if ! sysctl -w "$key=$desired" >/dev/null 2>&1 ||
       [ "$(sysctl -n "$key" 2>/dev/null)" != "$desired" ]; then
        sysctl -w "$key=$previous" >/dev/null 2>&1 || ui_fail '无法恢复原 Ping 状态。'
        return 1
    fi
    if [ "$desired" = 0 ]; then
        rm -f -- "$file" && return 0
    elif [ -e "$file" ]; then
        return 0
    elif tmp=$(mktemp "${file}.XXXXXX"); then
        if printf '%s = 1\n' "$key" > "$tmp" && chmod 644 "$tmp" && ln -- "$tmp" "$file"; then
            rm -f -- "$tmp"
            return 0
        fi
        rm -f -- "$tmp"
    fi
    sysctl -w "$key=$previous" >/dev/null 2>&1 || ui_fail '无法恢复原 Ping 状态。'
    return 1
}

# --- 3. 执行应用逻辑 ---
apply_action() {
    local id=$1
    local title="${TITLES[$id]}"
    case "${STATUS[$id]}:${SELECTED[$id]}" in BLOCKED:TRUE|ALLOWED:FALSE) return 0;; esac
    if [[ "$title" == *"防火墙"* && "$FW_TYPE" == none ]]; then
        if [ "${SELECTED[$id]}" = "TRUE" ]; then ui_fail "未找到可用防火墙。"; return 1; fi
        return 0
    fi

    if [ "${SELECTED[$id]}" == "TRUE" ]; then
        # === 执行禁止 (Block) ===
        echo -e "   ${CYAN}>> 执行: ${I_LOCK} 禁用 Ping ($title)...${RESET}"
        case "$title" in
            *"内核层"*)
                apply_ping_kernel 1 ;;
            *"防火墙"*)
                case "$FW_TYPE" in
                    firewalld) firewall-cmd --add-icmp-block=echo-request --permanent >/dev/null 2>&1 && firewall-cmd --reload >/dev/null 2>&1 ;;
                    ufw) apply_ufw_ping block ;;
                    nftables)
                        apply_nft_block
                        ;;
                    iptables) apply_iptables_block ;;
                esac ;;
        esac
    else
        # === 执行恢复 (Allow) ===
        echo -e "   ${CYAN}>> 执行: ${I_UNLOCK} 恢复 Ping ($title)...${RESET}"
        case "$title" in
            *"内核层"*) apply_ping_kernel 0 ;;
            *"防火墙"*)
                case "$FW_TYPE" in
                    firewalld) firewall-cmd --remove-icmp-block=echo-request --permanent >/dev/null 2>&1 && firewall-cmd --reload >/dev/null 2>&1 ;;
                    ufw) apply_ufw_ping allow ;;
                    nftables) apply_nft_allow ;;
                    iptables) apply_iptables_allow ;;
                esac ;;
        esac
    fi
}

# --- 4. 主循环界面 ---
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
[ "$(id -u)" -eq 0 ] || { ui_fail "请以 root 运行本脚本。"; exit 1; }
detect_firewall
audit_all

while true; do
    clear
    if [[ "$FW_TYPE" == nftables || "$FW_TYPE" == iptables ]]; then
        ui_warn '当前 nftables/iptables 规则仅修改运行态；重启后可能恢复，请将规则加入系统现有的持久化配置。'
    fi
    echo "${BLUE}================================================================================${RESET}"
    echo "${BOLD} ID  |  设置目标      |  当前真实状态${RESET}"
    echo "${BLUE}--------------------------------------------------------------------------------${RESET}"
    
    for ((i=1; i<=COUNT; i++)); do
        # 显示当前状态
        if [ "${STATUS[$i]}" == "BLOCKED" ]; then S_TXT="${GREEN}${I_LOCK} 已隐身${RESET}"; else S_TXT="${RED}${I_UNLOCK} 可探测${RESET}"; fi
        # 显示选择目标
        if [ "${SELECTED[$i]}" == "TRUE" ]; then 
            SEL_ICON="${GREEN}[ ON  ]${RESET}"; ACTION_TXT="将被禁止 (Block)"
        else 
            SEL_ICON="${GREY}[ OFF ]${RESET}"; ACTION_TXT="将被允许 (Allow)"
        fi
        
        printf "${GREY}%2d.${RESET}  %b  %b%s${RESET}\n" "$i" "$SEL_ICON" "$WHITE" "${TITLES[$i]}"
        printf "     ├─ 当前: %b   ${GREY}|${RESET} 优点: ${CYAN}%s${RESET}\n" "$S_TXT" "${PROS[$i]}"
        printf "     ├─ 目标: ${YELLOW}%s${RESET}\n" "$ACTION_TXT"
        printf "     └─ 风险: %s\n\n" "${RISKS[i]}"
    done
    
    echo "${BLUE}================================================================================${RESET}"
    [ -n "$MSG" ] && { echo -e "${YELLOW}${I_INFO} 状态更新: $MSG${RESET}"; MSG=""; }
    echo -e "含义: ${GREEN}[ ON ]${RESET}=我要禁用 | ${GREY}[ OFF ]${RESET}=我要放行"
    echo -e "指令: ${YELLOW}a${RESET}=全禁 | ${YELLOW}n${RESET}=全放 | ${RED}r${RESET}=应用更改 | ${CYAN}q${RESET}=返回主菜单"
    echo -ne "请输入编号翻转或指令: "
    
    if ! IFS= read -r RawInput; then
        clear 2>/dev/null || true
        exit 0
    fi
    input=$(echo "$RawInput" | tr ',' ' ' | xargs)

    case "$input" in
        a|A) for ((i=1; i<=COUNT; i++)); do SELECTED[$i]="TRUE"; done; MSG="已全部设为禁用状态" ;;
        n|N) for ((i=1; i<=COUNT; i++)); do SELECTED[$i]="FALSE"; done; MSG="已全部设为放行状态" ;;
        q|Q) clear; exit 0 ;; # 返回主控台
        r|R) 
            echo ""; ui_info "正在应用 ICMP 策略..."
            failed=0
            for ((i=1; i<=COUNT; i++)); do apply_action "$i" || failed=1; done
            if [ "$failed" -eq 0 ]; then ui_ok "操作完成。"; else ui_fail "部分策略应用失败，请检查权限和防火墙配置。"; fi
            audit_all # 刷新状态
            sleep 2 ;;
        *)
            for num in $input; do
                if [[ "$num" =~ ^[0-9]+$ ]] && [ "$num" -ge 1 ] && [ "$num" -le "$COUNT" ]; then
                    [ "${SELECTED[$num]}" == "TRUE" ] && SELECTED[$num]="FALSE" || SELECTED[$num]="TRUE"
                fi
            done ;;
    esac
done

fi
