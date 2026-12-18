#!/usr/bin/env bash
# <SEC_SCRIPT_MARKER_v2.3>
# SSH 密钥与登录策略中心
# 特性：ED25519密钥 | SSH端口 | 密码登录 | Root登录策略 | 配置备份 | sshd校验 | 失败回滚

set -u
export LC_ALL=C

trap 'exit 0' INT

# ---------- 统一自适应 UI 区 ----------
if [ "${USE_EMOJI:-}" == "" ]; then
    if [[ "${LANG:-}" =~ "UTF-8" ]] || [[ "${LANG:-}" =~ "utf8" ]]; then
        USE_EMOJI="1"
    else
        USE_EMOJI="0"
    fi
fi

RED=$(printf '\033[31m'); GREEN=$(printf '\033[32m'); YELLOW=$(printf '\033[33m'); BLUE=$(printf '\033[34m')
GREY=$(printf '\033[90m'); CYAN=$(printf '\033[36m'); WHITE=$(printf '\033[37m'); RESET=$(printf '\033[0m')
BOLD=$(printf '\033[1m')

if [ "$USE_EMOJI" == "1" ]; then
    I_OK="✅"; I_WARN="⚠️ "; I_FAIL="❌"; I_INFO="ℹ️ "; I_STOP="🛑"; I_KEY="🔐"; I_BACK="↩️ "
else
    I_OK="[  OK  ]"; I_WARN="[ WARN ]"; I_FAIL="[ FAIL ]"; I_INFO="[ INFO ]"; I_STOP="[ !!! ]"; I_KEY="[ KEY ]"; I_BACK="[BACK]"
fi

# --- 变量与路径 ---
KEY_DIR="/root"
KEY_PATH="${KEY_DIR}/id_ed25519"
AUTH_KEYS="/root/.ssh/authorized_keys"
SSHD_CONFIG="/etc/ssh/sshd_config"
SSHD_DROPIN_DIR="/etc/ssh/sshd_config.d"
SSHD_DROPIN_FILE="${SSHD_DROPIN_DIR}/99-sec-toolbox.conf"
BACKUP_ROOT="/root/sec_toolbox_backup"
MANAGED_BEGIN="# BEGIN SEC_TOOLBOX_SSH_POLICY"
MANAGED_END="# END SEC_TOOLBOX_SSH_POLICY"

# --- 辅助工具 ---
ui_info() { echo -e "${CYAN}${I_INFO} $*${RESET}"; }
ui_ok()   { echo -e "${GREEN}${I_OK} $*${RESET}"; }
ui_warn() { echo -e "${YELLOW}${I_WARN} $*${RESET}"; }
ui_fail() { echo -e "${RED}${I_FAIL} $*${RESET}"; }
ui_header() { echo -e "${BLUE}================================================================================${RESET}"; }
cmd_exists() { command -v "$1" >/dev/null 2>&1; }

SSH_POLICY_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd) || exit 1
# shellcheck source=lib/fail2ban.sh
if ! source "$SSH_POLICY_DIR/lib/fail2ban.sh" || ! declare -F fail2ban_sync_ssh_ports >/dev/null; then
    ui_fail "请从下载中心同时更新 ssh-policy.sh 和 lib/fail2ban.sh。"
    return 1 2>/dev/null || exit 1
fi

need_root() { [ "$(id -u)" -eq 0 ] || { ui_fail "请以 root 运行本脚本"; exit 1; }; }
need_sshd_config() {
    if [ ! -f "$SSHD_CONFIG" ]; then
        ui_fail "未找到 $SSHD_CONFIG，请先安装 openssh-server 后再运行。"
        exit 1
    fi
}

sshd_effective_config() {
    local bin
    bin=$(sshd_bin) || return 1
    # -T 展开 Include 和发行版默认值，优先用于状态显示；旧版 sshd
    # 不支持 -T 时由调用方回退到文本解析。
    "$bin" -T -f "$SSHD_CONFIG" 2>/dev/null
}

get_sshd_value() {
    local key="$1" value
    value=$(sshd_effective_config | awk -v k="$key" 'tolower($1) == tolower(k) { print $2; exit }')
    if [ -n "$value" ]; then
        printf '%s\n' "$value"
        return 0
    fi
    # 兼容极旧版本 sshd 或缺少可执行文件的环境。
    awk -v k="$key" '
        /^[[:space:]]*#/ || NF < 2 { next }
        tolower($1) == "match" { exit }
        tolower($1) == tolower(k) { print $2; exit }
    ' "$SSHD_CONFIG" 2>/dev/null
}

sshd_supports_option() {
    local option="$1"
    sshd_effective_config | awk -v k="$option" 'tolower($1) == tolower(k) { found=1; exit } END { exit !found }'
}

get_ssh_port() {
    fail2ban_ssh_ports 2>/dev/null || printf '%s\n' '未知'
}

get_sshd_listen_ports() {
    local config
    config=$(sshd_effective_config) || return 1
    fail2ban_config_ports "$config"
}

# A successful reload may precede bind(), or leave the daemon on the old
# port. Never accept the on-disk configuration as proof of a live change.
wait_ssh_listener() {
    local expected=$1 ports="" attempt
    for ((attempt=0; attempt<20; attempt++)); do
        ports=$(fail2ban_ss_ports) && [ "$ports" = "$expected" ] && return 0
        sleep 0.25
    done
    ui_fail "未验证到预期 SSH 监听端口 $expected（当前 ${ports:-未知}）。"
    return 1
}

port_is_in_use() {
    local port="$1"
    if cmd_exists ss; then
        ss -H -ltn 2>/dev/null | awk -v p=":$port" '$4 ~ p "$" { found=1 } END { exit !found }'
    elif cmd_exists netstat; then
        netstat -ltn 2>/dev/null | awk -v p=":$port" '$4 ~ p "$" { found=1 } END { exit !found }'
    else
        return 1
    fi
}

detect_ssh_service() {
    if cmd_exists systemctl; then
        local unit state
        for unit in sshd.service ssh.service; do
            state=$(systemctl show -p LoadState --value "$unit" 2>/dev/null || true)
            if [ "$state" = "loaded" ] || [ "$state" = "masked" ]; then
                echo "${unit%.service}"
                return
            fi
        done
    fi
    for unit in sshd ssh; do
        if cmd_exists service && service "$unit" status >/dev/null 2>&1; then
            echo "$unit"
            return
        fi
    done
    echo "sshd"
}

sshd_bin() {
    if [ -x /usr/sbin/sshd ]; then echo "/usr/sbin/sshd"; return 0; fi
    command -v sshd 2>/dev/null && return 0
    return 1
}

sshd_test() {
    local bin err
    bin=$(sshd_bin) || { ui_fail "未找到 sshd 命令，无法校验配置。"; return 1; }
    err=$(mktemp /tmp/sec_toolbox_sshd.XXXXXX) || return 1
    if ! "$bin" -t -f "$SSHD_CONFIG" 2>"$err"; then
        ui_fail "sshd 配置校验失败："
        sed 's/^/    /' "$err"
        rm -f "$err"
        return 1
    fi
    rm -f "$err"
    return 0
}

create_ssh_backup() {
    local reason="${1:-manual}" dir file
    for file in "$BACKUP_ROOT" "$SSHD_CONFIG" "$SSHD_DROPIN_FILE" "$AUTH_KEYS" "$KEY_PATH" "${KEY_PATH}.pub"; do
        if [ -L "$file" ] || { [ "$file" != "$BACKUP_ROOT" ] && [ -e "$file" ] && [ ! -f "$file" ]; }; then
            ui_fail "SSH 路径为符号链接或非普通文件，已停止: $file" >&2
            return 1
        fi
    done
    mkdir -p "$BACKUP_ROOT" || return 1
    chmod 700 "$BACKUP_ROOT" || return 1
    # 同一秒内的生成/部署也必须有独立快照，不能相互覆盖。
    dir=$(mktemp -d "${BACKUP_ROOT}/ssh_$(date +'%Y%m%d_%H%M%S_%N').XXXXXX") || return 1
    for file in "$SSHD_CONFIG" "$SSHD_DROPIN_FILE" "$AUTH_KEYS" "$KEY_PATH" "${KEY_PATH}.pub"; do
        if [ -e "$file" ]; then
            cp -a "$file" "$dir/$(basename "$file")" || {
                ui_fail "备份失败: $file" >&2
                rm -rf -- "$dir"
                return 1
            }
        fi
    done
    {
        echo "reason=$reason"
        echo "time=$(date +'%F %T')"
        echo "port=$(get_ssh_port)"
        echo "password_auth=$(get_sshd_value PasswordAuthentication)"
        echo "root_login=$(get_sshd_value PermitRootLogin)"
    } > "$dir/manifest.txt" || return 1
    echo "$dir"
}

restore_ssh_backup() {
    local dir="$1"
    [ -d "$dir" ] || { ui_fail "备份目录不存在: $dir"; return 1; }
    [ -f "$dir/sshd_config" ] || { ui_fail "备份缺少 sshd_config，拒绝恢复。"; return 1; }
    cp -a "$dir/sshd_config" "$SSHD_CONFIG" || return 1
    if [ -f "$dir/99-sec-toolbox.conf" ]; then
        mkdir -p "$SSHD_DROPIN_DIR" || return 1
        cp -a "$dir/99-sec-toolbox.conf" "$SSHD_DROPIN_FILE" || return 1
    else
        rm -f "$SSHD_DROPIN_FILE" || return 1
    fi
    if [ -f "$dir/authorized_keys" ]; then
        mkdir -p "$(dirname "$AUTH_KEYS")" || return 1
        cp -a "$dir/authorized_keys" "$AUTH_KEYS" || return 1
    else
        rm -f "$AUTH_KEYS" || return 1
    fi
    if [ -f "$dir/id_ed25519" ]; then
        cp -a "$dir/id_ed25519" "$KEY_PATH" || return 1
    else
        rm -f "$KEY_PATH" || return 1
    fi
    if [ -f "$dir/id_ed25519.pub" ]; then
        cp -a "$dir/id_ed25519.pub" "${KEY_PATH}.pub" || return 1
    else
        rm -f "${KEY_PATH}.pub" || return 1
    fi
    if sshd_test; then
        ui_ok "已恢复备份: $dir"
        return 0
    fi
    ui_fail "备份恢复后 sshd 仍校验失败，请手动检查: $dir"
    return 1
}

auto_rollback_on_failure() {
    local dir="$1"
    ui_warn "正在自动回滚 SSH 配置..."
    restore_ssh_backup "$dir"
}

reload_ssh_safe() {
    local service
    sshd_test || return 1
    service=$(detect_ssh_service)
    # 先尝试 reload; reload 失败时主动尝试 restart 以让 drop-in 立即生效
    if cmd_exists systemctl; then
        if systemctl reload "$service" >/dev/null 2>&1; then
            ui_ok "SSH 服务已重载 ($service)。"
            return 0
        fi
        if systemctl restart "$service" >/dev/null 2>&1; then
            ui_ok "SSH 服务已重启 ($service)，新策略已生效。"
            return 0
        fi
        ui_fail "SSH 服务 reload 与 restart 均失败，请手动执行 systemctl status ssh/sshd 排查。"
        return 1
    fi
    # 兼容无 systemctl 的系统
    if cmd_exists service; then
        if service "$service" reload >/dev/null 2>&1 || service "$service" restart >/dev/null 2>&1; then
            ui_ok "SSH 服务已重载或重启 ($service)。"
            return 0
        fi
        ui_fail "SSH 服务 reload 与 restart 均失败。"
        return 1
    fi
    return 1
}

ensure_managed_policy_persists() {
    # 当前托管策略直接写入主配置，不再依赖 drop-in 文件。
    # 不要因为 drop-in 不存在而从旧备份恢复，避免启动菜单时覆盖当前配置。
    if grep -Fqx "$MANAGED_BEGIN" "$SSHD_CONFIG" 2>/dev/null &&
       ! grep -Fqx "$MANAGED_END" "$SSHD_CONFIG" 2>/dev/null; then
        ui_warn "检测到不完整的 SSH 托管策略块，请使用回滚恢复。"
    fi
}

append_managed_block() {
    local backup_dir="$1"
    shift
    local -a policy=()
    local line old_key new_key key_lc found i has_port=0 requested_port=""
    for line in "$@"; do
        read -r new_key _ <<< "$line"
        if [ "${new_key,,}" = port ]; then
            has_port=1
            read -r _ requested_port <<< "$line"
        fi
    done
    # 必须先拒绝不完整或嵌套的标记，以防截断配置。
    awk -v begin="$MANAGED_BEGIN" -v end="$MANAGED_END" '
        $0 == begin { if (inside || seen++) bad=1; inside=1 }
        $0 == end { if (!inside) bad=1; inside=0 }
        END { exit (bad || inside) }
    ' "$SSHD_CONFIG" || { ui_fail "SSH 托管策略块损坏，请先恢复备份。"; return 1; }

    # 保留已有托管策略，只替换本次明确修改的项目。否则“改端口”后再
    # 部署密钥会把 Port 行一起删掉，sshd 随即回退到默认 22 端口。
    local previous
    previous=$(awk -v begin="$MANAGED_BEGIN" -v end="$MANAGED_END" \
        '$0 == begin { inside=1; next } $0 == end { inside=0; next } inside { print }' "$SSHD_CONFIG") || return 1
    if [ -f "$SSHD_DROPIN_FILE" ]; then
        local legacy
        legacy=$(cat -- "$SSHD_DROPIN_FILE") || return 1
        previous+=$'\n'"$legacy"
    fi
    while IFS= read -r line || [ -n "$line" ]; do
        [ -n "$line" ] || continue
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        read -r old_key _ <<< "${line/=/ }"
        [ -n "$old_key" ] || continue
        key_lc=${old_key,,}
        # 多个 Port 会同时生效。非端口操作必须全部保留，改端口时全部替换。
        if [ "$key_lc" = port ]; then
            if [ "$has_port" = 0 ]; then policy+=("$line"); fi
            continue
        fi
        case "$key_lc" in match|include)
            ui_fail "旧托管配置包含 $old_key，拒绝自动迁移。"; return 1 ;;
        esac
        found=0
        for i in "${!policy[@]}"; do
            read -r new_key _ <<< "${policy[$i]/=/ }"
            [ "${new_key,,}" = "$key_lc" ] && found=1
        done
        [ "$found" -eq 1 ] || policy+=("$line")
    done <<< "$previous"

    for line in "$@"; do
        read -r new_key _ <<< "$line"
        [ -n "$new_key" ] || continue
        key_lc=${new_key,,}
        found=0
        for i in "${!policy[@]}"; do
            read -r old_key _ <<< "${policy[$i]/=/ }"
            old_key=${old_key,,}
            if [ "$old_key" = "$key_lc" ]; then
                policy[$i]="$line"
                found=1
                break
            fi
        done
        [ "$found" -eq 1 ] || policy+=("$line")
    done

    # Build the complete replacement beside the original, preserving its
    # metadata. Never expose a truncated or temporarily port-less config.
    local tmpconf
    tmpconf=$(mktemp "${SSHD_CONFIG}.XXXXXX") || return 1
    if ! cp -p -- "$SSHD_CONFIG" "$tmpconf" ||
       ! printf '%s\n' "$MANAGED_BEGIN" "${policy[@]}" "$MANAGED_END" > "$tmpconf" ||
       ! awk -v begin="$MANAGED_BEGIN" -v end="$MANAGED_END" -v port="$has_port" '
            $0==begin { inside=1; next }
            $0==end { inside=0; next }
            inside { next }
            port && tolower($0) ~ /^[[:space:]]*port([[:space:]]|=)/ { next }
            { print }
        ' "$SSHD_CONFIG" >> "$tmpconf" ||
       ! mv -fT -- "$tmpconf" "$SSHD_CONFIG"; then
        rm -f -- "$tmpconf"
        ui_fail "无法更新 $SSHD_CONFIG。"
        return 1
    fi
    if ! rm -f -- "$SSHD_DROPIN_FILE"; then
        auto_rollback_on_failure "$backup_dir"
        return 1
    fi

    if ! sshd_test; then
        auto_rollback_on_failure "$backup_dir"
        return 1
    fi
    if [ "$has_port" -eq 1 ]; then
        local ports
        ports=$(get_sshd_listen_ports) || ports=""
        if [ "$ports" != "$requested_port" ]; then
            ui_fail "端口配置未唯一生效（检测到: $ports）。请检查 Include 和 ListenAddress；将尝试回滚。"
            auto_rollback_on_failure "$backup_dir"
            return 1
        fi
    fi
    return 0
}

# 配置校验成功不代表服务重载成功；后者失败时也要恢复磁盘与服务状态。
activate_ssh_policy() {
    local backup_dir="$1" expected="${2:-}"
    if reload_ssh_safe &&
       { [ -z "$expected" ] || wait_ssh_listener "$expected"; } &&
       fail2ban_sync_ssh_ports "$expected"; then
        return 0
    fi
    auto_rollback_on_failure "$backup_dir" || return 1
    reload_ssh_safe || ui_fail "旧配置已恢复，但服务仍无法启动；请通过控制台检查。"
    return 1
}

confirm_phrase() {
    local phrase="$1"
    local prompt="$2"
    echo -ne "${YELLOW}${prompt} 请输入 ${BOLD}${phrase}${RESET}${YELLOW}: ${RESET}"
    local input
    read -r input
    [ "$input" = "$phrase" ]
}

check_status() {
    PASS_VALUE=$(get_sshd_value PasswordAuthentication); PASS_VALUE=${PASS_VALUE:-default}
    PUB_VALUE=$(get_sshd_value PubkeyAuthentication); PUB_VALUE=${PUB_VALUE:-default}
    ROOT_VALUE=$(get_sshd_value PermitRootLogin); ROOT_VALUE=${ROOT_VALUE:-default}
    KBD_VALUE=$(get_sshd_value KbdInteractiveAuthentication); KBD_VALUE=${KBD_VALUE:-default}
    CHAL_VALUE=$(get_sshd_value ChallengeResponseAuthentication); CHAL_VALUE=${CHAL_VALUE:-default}
    PORT_VALUE=$(get_ssh_port)
    if [ -f "$KEY_PATH" ]; then KEY_STATUS="${YELLOW}已存在私钥${RESET}"; else KEY_STATUS="${GREY}无${RESET}"; fi
    if [ -s "$AUTH_KEYS" ]; then AUTH_STATUS="${GREEN}存在${RESET}"; else AUTH_STATUS="${YELLOW}无或为空${RESET}"; fi
}

show_status() {
    check_status
    ui_header
    echo -e "${BOLD} ${I_KEY} SSH 登录策略状态${RESET}"
    ui_header
    printf "  ├─ SSH端口: ${WHITE}%s${RESET}\n" "$PORT_VALUE"
    printf "  ├─ 密码登录 PasswordAuthentication: ${WHITE}%s${RESET}\n" "$PASS_VALUE"
    printf "  ├─ 键盘交互 KbdInteractiveAuthentication: ${WHITE}%s${RESET}\n" "$KBD_VALUE"
    printf "  ├─ ChallengeResponseAuthentication: ${WHITE}%s${RESET}\n" "$CHAL_VALUE"
    printf "  ├─ Root登录 PermitRootLogin: ${WHITE}%s${RESET}\n" "$ROOT_VALUE"
    printf "  ├─ 公钥认证 PubkeyAuthentication: ${WHITE}%s${RESET}\n" "$PUB_VALUE"
    printf "  ├─ authorized_keys: %b\n" "$AUTH_STATUS"
    printf "  └─ 本地私钥: %b\n" "$KEY_STATUS"
    ui_header
}

generate_key() {
    echo ""
    ui_info "生成高强度 ED25519 密钥..."
    local backup_dir
    backup_dir=$(create_ssh_backup "generate-key") || return 1
    if [ -f "$KEY_PATH" ]; then
        mv "$KEY_PATH" "$backup_dir/old_id_ed25519" || {
            ui_fail "无法备份旧私钥。"
            return 1
        }
        if [ -f "${KEY_PATH}.pub" ]; then
            mv "${KEY_PATH}.pub" "$backup_dir/old_id_ed25519.pub" || {
                mv "$backup_dir/old_id_ed25519" "$KEY_PATH" 2>/dev/null || true
                ui_fail "无法备份旧公钥。"
                return 1
            }
        fi
        ui_warn "检测到旧密钥，已备份至: $backup_dir"
    fi
    if ! ssh-keygen -t ed25519 -f "$KEY_PATH" -N "" -q >/dev/null 2>&1; then
        ui_fail "密钥生成失败，正在恢复旧密钥（如有）。"
        [ -f "$backup_dir/old_id_ed25519" ] && mv "$backup_dir/old_id_ed25519" "$KEY_PATH"
        [ -f "$backup_dir/old_id_ed25519.pub" ] && mv "$backup_dir/old_id_ed25519.pub" "${KEY_PATH}.pub"
        return 1
    fi
    chmod 600 "$KEY_PATH" && chmod 644 "${KEY_PATH}.pub" || return 1
    [ -f "${KEY_PATH}.pub" ] || { ui_fail "密钥生成失败"; return 1; }
    ui_ok "密钥生成成功"
}

install_pubkey() {
    echo ""
    ui_info "部署公钥到 authorized_keys..."
    local backup_dir pub
    backup_dir=$(create_ssh_backup "install-pubkey") || return 1
    [ -f "${KEY_PATH}.pub" ] || { ui_fail "未找到 ${KEY_PATH}.pub，请先生成密钥。"; return 1; }
    mkdir -p "$(dirname "$AUTH_KEYS")" || { ui_fail "无法创建密钥目录"; return 1; }
    chmod 700 "$(dirname "$AUTH_KEYS")" || return 1
    pub=$(cat "${KEY_PATH}.pub") || return 1
    if [[ "$pub" == *$'\n'* ]] || ! ssh-keygen -l -f "${KEY_PATH}.pub" >/dev/null 2>&1; then
        ui_fail "公钥无效，未修改 authorized_keys。"
        return 1
    fi
    # Enable/validate first so a malformed policy cannot leave a new key
    # authorized after a failed deployment.
    append_managed_block "$backup_dir" \
        "PubkeyAuthentication yes" \
        "PermitEmptyPasswords no" \
        "PermitUserEnvironment no" || return 1
    if ! append_authorized_key "$pub"; then
        auto_rollback_on_failure "$backup_dir"
        return 1
    fi
    activate_ssh_policy "$backup_dir" || return 1
    ui_ok "公钥部署完成，SSH 低风险策略已生效。"
}

append_authorized_key() {
    local pub=$1
    (umask 077; touch "$AUTH_KEYS") || { ui_fail "无法创建 $AUTH_KEYS"; return 1; }
    if ! grep -qxF -- "$pub" "$AUTH_KEYS"; then
        if [ -s "$AUTH_KEYS" ] && [ -n "$(tail -c 1 "$AUTH_KEYS")" ]; then
            printf '\n' >> "$AUTH_KEYS" || return 1
        fi
        printf '%s\n' "$pub" >> "$AUTH_KEYS" || { ui_fail "无法写入 $AUTH_KEYS"; return 1; }
    fi
    chmod 600 "$AUTH_KEYS"
}

show_private_key() {
    [ -f "$KEY_PATH" ] || { ui_warn "未找到私钥 $KEY_PATH"; return 1; }
    echo ""
    ui_info "请立即复制下方【绿字内容】保存为文件 (如 key.pem)"
    ui_header
    echo "${GREEN}"
    cat "$KEY_PATH"
    echo "${RESET}"
    ui_header
}

configure_ssh_port() {
    show_status
    echo -e "${RED}${BOLD}${I_STOP} 修改 SSH 端口可能导致无法连接，请先放行云安全组和防火墙。${RESET}"
    echo -ne "${YELLOW}请输入新的 SSH 端口 (1-65535，留空取消): ${RESET}"
    local port backup_dir
    read -r port || return 1
    [ -z "$port" ] && { ui_warn "已取消。"; return 0; }
    [[ "$port" =~ ^[0-9]+$ ]] || { ui_fail "端口必须是数字。"; return 1; }
    [ "${#port}" -le 5 ] || { ui_fail "端口范围必须是 1-65535。"; return 1; }
    port=$((10#$port))
    [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || { ui_fail "端口范围必须是 1-65535。"; return 1; }
    # socket activation 的监听端口由 systemd 管理，单改 sshd_config 不够。
    if cmd_exists systemctl && { systemctl is-active --quiet ssh.socket || systemctl is-active --quiet sshd.socket; }; then
        ui_fail "检测到 SSH socket activation，请先通过控制台调整 socket 监听配置；本次未修改。"
        return 1
    fi
    if ! cmd_exists ss; then
        ui_fail "请先安装 iproute2（RPM 系统为 iproute），以便验证 SSH 监听端口。"
        return 1
    fi
    local configured
    configured=$(get_sshd_listen_ports) || { ui_fail "无法读取当前 SSH 端口配置，未修改。"; return 1; }
    if [ "$configured" = "$port" ]; then
        if [ "$(fail2ban_ss_ports)" != "$port" ]; then
            ui_fail "配置已指定端口 $port，但当前监听不同，请检查后用 [r] 重载。"
            return 1
        fi
        ui_info "SSH 已监听端口 $port，正在核对 Fail2ban。"
        fail2ban_sync_ssh_ports "$port" || return 1
        return 0
    fi
    if ! fail2ban_ss_ports >/dev/null; then
        ui_fail "无法确认当前 sshd 监听状态，未修改。"
        return 1
    fi
    if port_is_in_use "$port"; then
        ui_fail "端口 $port 已被占用。"
        return 1
    fi
    confirm_phrase "CHANGE PORT" "我已确认新端口已在云安全组/防火墙放行，继续修改？" || { ui_warn "已取消。"; return 1; }
    backup_dir=$(create_ssh_backup "change-port") || return 1
    append_managed_block "$backup_dir" \
        "Port $port" \
        "PubkeyAuthentication yes" \
        "PermitEmptyPasswords no" \
        "PermitUserEnvironment no" || return 1
    activate_ssh_policy "$backup_dir" "$port" || return 1
    ui_ok "SSH 端口已设置为 $port。请新开窗口测试。"
}

configure_password_login() {
    show_status
    echo -e "${RED}${BOLD}${I_STOP} 禁用密码登录前，必须确认密钥登录已经在新窗口测试成功。${RESET}"
    echo "1. 禁用密码登录 [推荐但高风险]"
    echo "2. 启用密码登录"
    echo "0. 取消"
    echo -ne "${YELLOW}请选择: ${RESET}"
    local choice backup_dir
    read -r choice
    case "$choice" in
        1)
            [ -s "$AUTH_KEYS" ] || { ui_fail "authorized_keys 为空，禁止关闭密码登录。"; return 1; }
            confirm_phrase "I TESTED SSH LOGIN" "我已新开 SSH 窗口并确认密钥登录成功，继续？" || { ui_warn "已取消。"; return 1; }
            backup_dir=$(create_ssh_backup "disable-password-login") || return 1
            append_managed_block "$backup_dir" \
                "PubkeyAuthentication yes" \
                "PasswordAuthentication no" \
                "KbdInteractiveAuthentication no" \
                "ChallengeResponseAuthentication no" \
                "PermitEmptyPasswords no" || return 1
            activate_ssh_policy "$backup_dir" || return 1
            ui_ok "密码登录已禁用。"
            ;;
        2)
            backup_dir=$(create_ssh_backup "enable-password-login") || return 1
            append_managed_block "$backup_dir" "PasswordAuthentication yes" || return 1
            activate_ssh_policy "$backup_dir" || return 1
            ui_ok "PasswordAuthentication 已开启；Root/Match 等限制仍独立生效。"
            ;;
        *) ui_warn "已取消。" ;;
    esac
}

configure_root_login() {
    show_status
    echo -e "${RED}${BOLD}${I_STOP} Root 登录策略错误会导致无法登录。${RESET}"
    echo "1. prohibit-password：禁止 root 密码登录，允许 root 密钥登录 [推荐]"
    echo "2. no：完全禁止 root 登录 [高风险]"
    echo "3. yes：允许 root 登录"
    echo "0. 取消"
    echo -ne "${YELLOW}请选择: ${RESET}"
    local choice value backup_dir
    read -r choice
    case "$choice" in
        1) value="prohibit-password"; confirm_phrase "LIMIT ROOT" "确认限制 root 仅允许密钥登录？" || return 1 ;;
        2) value="no"; confirm_phrase "DISABLE ROOT" "我已确认存在可 sudo 的非 root 用户并已测试登录，继续？" || return 1 ;;
        3) value="yes"; confirm_phrase "ALLOW ROOT" "确认允许 root 登录？" || return 1 ;;
        *) ui_warn "已取消。"; return 0 ;;
    esac
    backup_dir=$(create_ssh_backup "root-login-policy") || return 1
    append_managed_block "$backup_dir" "PermitRootLogin $value" || return 1
    activate_ssh_policy "$backup_dir" || return 1
    ui_ok "Root 登录策略已设置为: $value"
}

apply_recommended_policy() {
    show_status
    echo -e "${YELLOW}推荐策略将设置：公钥认证、禁止空密码、禁止用户环境变量、每10分钟检测客户端是否响应。${RESET}"
    echo "不会自动改端口，不会自动禁止密码登录，不会完全禁止 root 登录。"
    confirm_phrase "APPLY POLICY" "确认应用推荐 SSH 基础策略？" || { ui_warn "已取消。"; return 1; }
    local backup_dir
    backup_dir=$(create_ssh_backup "recommended-policy") || return 1
    append_managed_block "$backup_dir" \
        "PubkeyAuthentication yes" \
        "PermitEmptyPasswords no" \
        "PermitUserEnvironment no" \
        "ClientAliveInterval 600" \
        "ClientAliveCountMax 2" || return 1
    activate_ssh_policy "$backup_dir" || return 1
    ui_ok "推荐 SSH 基础策略已应用。"
}

rollback_latest_backup() {
    local latest current expected=""
    latest=$(find "$BACKUP_ROOT" -maxdepth 1 -type d -name 'ssh_*' 2>/dev/null | sort | tail -n 1)
    [ -n "$latest" ] || { ui_warn "未找到 SSH 备份。"; return 0; }
    echo -e "${YELLOW}${I_BACK} 最近备份: $latest${RESET}"
    confirm_phrase "ROLLBACK SSH" "确认恢复最近一次 SSH 配置备份？" || { ui_warn "已取消。"; return 1; }
    current=$(create_ssh_backup "before-rollback") || return 1
    if ! restore_ssh_backup "$latest"; then
        auto_rollback_on_failure "$current"
        return 1
    fi
    if ! systemctl is-active --quiet ssh.socket 2>/dev/null &&
       ! systemctl is-active --quiet sshd.socket 2>/dev/null && cmd_exists ss; then
        expected=$(get_sshd_listen_ports) || { auto_rollback_on_failure "$current"; return 1; }
    fi
    activate_ssh_policy "$current" "$expected"
}

key_setup_flow() {
    echo -ne "${GREEN}按回车键开始生成/部署密钥 (Ctrl+C 退出)...${RESET}"
    read -r
    generate_key || return 1
    install_pubkey || return 1
    show_private_key
    ui_warn "私钥当前保留在 $KEY_PATH。确认可登录后可自行删除服务端私钥副本。"
}

main_menu() {
    while true; do
        clear
        ensure_managed_policy_persists
        show_status
        echo -e "${BOLD}SSH 登录策略中心${RESET}"
        echo " [1] 生成/部署 ED25519 密钥"
        echo " [2] 修改 SSH 端口"
        echo " [3] 密码登录策略"
        echo " [4] Root 登录策略"
        echo " [5] 应用推荐 SSH 基础策略"
        echo " [6] 回滚最近一次 SSH 配置备份"
        echo " [r] 重载 SSH 服务并同步托管的 Fail2ban"
        echo " [s] 仅按当前监听端口同步托管的 Fail2ban"
        echo " [q] 返回主控台"
        ui_header
        echo -ne "${CYAN}请选择操作: ${RESET}"
        local choice
        if ! IFS= read -r choice; then
            return 0
        fi
        case "$choice" in
            1) key_setup_flow ;;
            2) configure_ssh_port ;;
            3) configure_password_login ;;
            4) configure_root_login ;;
            5) apply_recommended_policy ;;
            6) rollback_latest_backup ;;
            r|R)
                if reload_ssh_safe; then
                    if ! systemctl is-active --quiet ssh.socket 2>/dev/null &&
                       ! systemctl is-active --quiet sshd.socket 2>/dev/null && cmd_exists ss; then
                        local expected
                        expected=$(get_sshd_listen_ports) && wait_ssh_listener "$expected" &&
                            fail2ban_sync_ssh_ports "$expected"
                    else
                        fail2ban_sync_ssh_ports
                    fi
                fi ;;
            s|S)
                if [ -e "$F2B_CONFIG_DIR/jail.d/$F2B_MANAGED_NAME" ]; then
                    fail2ban_sync_ssh_ports || ui_fail '同步失败，请检查 Fail2ban 配置与服务状态。'
                else ui_warn '未找到托管配置。如需启用，请在基础加固中选择 Fail2ban SSH 防护。'; fi ;;
            q|Q) clear; exit 0 ;;
            *) ui_warn "无效选择。" ;;
        esac
        echo -ne "\n${YELLOW}${I_INFO} 按任意键继续...${RESET}"
        read -n 1 -s -r || return 0
    done
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    clear
    need_root
    need_sshd_config
    sshd_test || ui_warn "当前 sshd_config 校验失败，请先修复配置或使用备份回滚。"
    main_menu
fi
