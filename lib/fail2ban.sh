#!/usr/bin/env bash
# <SEC_SCRIPT_MARKER_v2.3>
# Use a scoped drop-in; never replace the administrator's jail.local.
F2B_CONFIG_DIR="${F2B_CONFIG_DIR:-/etc/fail2ban}"
F2B_BACKUP_ROOT="${F2B_BACKUP_ROOT:-/var/backups/sec-toolbox/fail2ban}"
F2B_LOCK_FILE="${F2B_LOCK_FILE:-/run/sec-toolbox/fail2ban.lock}"
F2B_PYTHON="${F2B_PYTHON:-/usr/bin/python3}"
F2B_AUTH_LOG="${F2B_AUTH_LOG:-/var/log/auth.log}"
F2B_SECURE_LOG="${F2B_SECURE_LOG:-/var/log/secure}"
F2B_MANAGED_NAME=zz-sec-toolbox-sshd.local

# Input is one port per line. Never discard a malformed listener silently.
fail2ban_normalize_ports() {
    local numbers
    numbers=$(awk '
        /^[0-9]+$/ && length($0)<=5 && $0+0>=1 && $0+0<=65535 { print $0+0; next }
        { exit 1 }
    ' <<< "$1") || return 1
    [ -n "$numbers" ] || return 1
    (set -o pipefail; sort -nu <<< "$numbers" | paste -sd, -)
}

# sshd -T expands Includes and defaults. An explicit ListenAddress port
# overrides Port, so prefer the expanded endpoints if available.
fail2ban_config_ports() {
    local numbers
    numbers=$(awk '
        tolower($1)=="port" { ports[++p]=$2 }
        tolower($1)=="listenaddress" {
            if ($2 !~ /:[0-9]+$/) exit 1
            sub(/^.*:/, "", $2); addresses[++a]=$2
        }
        END {
            if (a) { for (i=1;i<=a;i++) print addresses[i] }
            else { for (i=1;i<=p;i++) print ports[i] }
        }
    ' <<< "$1") || return 1
    fail2ban_normalize_ports "$numbers"
}

# Only consider TCP listeners owned by sshd, not clients, sshd-session
# (forwarded ports), established sessions or unrelated services.
fail2ban_ss_ports() {
    local listing ports
    listing=$(ss -H -ltnp 2>/dev/null) || return 1
    ports=$(awk '
        $1=="LISTEN" && /\("sshd",/ {
            if ($4 !~ /:[0-9]+$/) exit 1
            sub(/^.*:/, "", $4); print $4
        }
    ' <<< "$listing") || return 2
    [ -n "$ports" ] || return 1
    fail2ban_normalize_ports "$ports" || return 2
}

fail2ban_ssh_ports() {
    local PATH="$PATH:/usr/sbin:/sbin" config ports socket listeners parsed socket_ports=""
    for socket in ssh.socket sshd.socket; do
        if systemctl is-active --quiet "$socket" 2>/dev/null; then
            listeners=$(systemctl show "$socket" --property=Listen --value 2>/dev/null) || return 1
            parsed=$(awk '{
                for(i=1;i<NF;i++) if($(i+1)=="(Stream)") {
                    if ($i !~ /^([0-9.]+:|\[[^]]+\]:|\*:)?[0-9]+$/) exit 1
                    sub(/^.*:/, "", $i); print $i
                }
            }' <<< "$listeners") && [ -n "$parsed" ] || {
                ui_fail "无法识别 $socket 的实际监听端口，未修改。" >&2; return 1;
            }
            socket_ports+="$parsed"$'\n'
        fi
    done
    if [ -n "$socket_ports" ]; then
        fail2ban_normalize_ports "${socket_ports%$'\n'}" && return 0
    elif ports=$(fail2ban_ss_ports); then
        printf '%s\n' "$ports"
        return 0
    elif [ "$?" = 1 ]; then
        config=$(sshd -T -f "${SSHD_CONFIG:-/etc/ssh/sshd_config}" 2>/dev/null) &&
            fail2ban_config_ports "$config" && return 0
    fi
    ui_fail '无法确定有效 SSH 端口，请检查监听状态和 sshd -T 输出。' >&2
    return 1
}

fail2ban_jail_active() {
    command -v fail2ban-client >/dev/null 2>&1 &&
        systemctl is-active --quiet fail2ban 2>/dev/null &&
        fail2ban-client status sshd >/dev/null 2>&1
}

fail2ban_action_matches() {
    local action=$1 ports=$2 actual
    actual=$(fail2ban-client get sshd action "$action" port 2>/dev/null) || return 1
    actual=${actual// /}
    actual=$(fail2ban_normalize_ports "${actual//,/$'\n'}") || return 1
    [ "$actual" = "$ports" ]
}

fail2ban_is_protected() {
    local PATH="$PATH:/usr/sbin:/sbin" ports actions action
    local -a names
    fail2ban_jail_active || return 1
    ports=$(fail2ban_ssh_ports) || return 1
    actions=$(fail2ban-client get sshd actions 2>/dev/null) || return 1
    IFS=', ' read -ra names <<< "${actions##*$'\n'}"
    for action in "${names[@]}"; do
        case "$action" in
            nftables|iptables|nftables-multiport|iptables-multiport)
                fail2ban_action_matches "$action" "$ports" && return 0 ;;
        esac
    done
    return 1
}

fail2ban_select_backend() {
    # Upstream jail.conf: auto does not try systemd; journal needs python-systemd.
    # https://github.com/fail2ban/fail2ban/blob/1.1.0/config/jail.conf
    if command -v journalctl >/dev/null 2>&1 &&
        "$F2B_PYTHON" -c 'from systemd import journal; journal.Reader().close()' >/dev/null 2>&1 &&
        journalctl --no-pager -n 1 >/dev/null 2>&1; then
        F2B_BACKEND=systemd F2B_LOGPATH=""
    elif [ -r "$F2B_AUTH_LOG" ]; then
        F2B_BACKEND=polling F2B_LOGPATH=$F2B_AUTH_LOG
    elif [ -r "$F2B_SECURE_LOG" ]; then
        F2B_BACKEND=polling F2B_LOGPATH=$F2B_SECURE_LOG
    else
        ui_fail '既无法访问 systemd journal，也没有可读 SSH 认证日志；未启用空转的防护。'
        return 1
    fi
}

fail2ban_select_action() {
    if command -v nft >/dev/null 2>&1 && [ -r "$F2B_CONFIG_DIR/action.d/nftables-multiport.conf" ] &&
        nft list tables >/dev/null 2>&1; then
        F2B_ACTION=nftables-multiport
    elif command -v iptables >/dev/null 2>&1 && [ -r "$F2B_CONFIG_DIR/action.d/iptables-multiport.conf" ] &&
        iptables -w 5 -S >/dev/null 2>&1; then
        F2B_ACTION=iptables-multiport
    else
        ui_fail '没有可用的 nftables/iptables 封禁后端；请检查内核防火墙和容器 NET_ADMIN 权限。'
        return 1
    fi
}

fail2ban_check_port_count() {
    local -a numbers
    IFS=, read -ra numbers <<< "$2"
    if [ "$1" = iptables-multiport ] && [ "${#numbers[@]}" -gt 15 ]; then
        ui_fail '端口数量超出 iptables multiport 上限，请改用 nftables。'
        return 1
    fi
}

fail2ban_render_config() {
    local ports="$1"
    cat <<EOF || return 1
# Managed by sec-toolbox Fail2ban SSH protection.
# Other jails and jail.local are preserved.
[sshd]
enabled = true
filter = sshd
backend = $F2B_BACKEND
port = $ports
banaction = $F2B_ACTION
action = %(action_)s
bantime = 1h
findtime = 10m
maxretry = 5
EOF
    if [ "$F2B_BACKEND" != systemd ]; then
        printf 'logpath = %s\n' "$F2B_LOGPATH"
    else
        printf '%s\n' 'journalmatch = _SYSTEMD_UNIT=ssh.service + _SYSTEMD_UNIT=sshd.service + _COMM=sshd + _COMM=sshd-session'
    fi
}

fail2ban_wait_ready() {
    local ports="$1" attempt matches
    for ((attempt=0; attempt<10; attempt++)); do
        if fail2ban_jail_active && fail2ban_action_matches "$F2B_ACTION" "$ports"; then
            if [ "$F2B_BACKEND" = systemd ]; then
                matches=$(fail2ban-client get sshd journalmatch 2>/dev/null) || matches=""
                [[ "$matches" == *'_COMM=sshd'* ]] && return 0
            else
                matches=$(fail2ban-client get sshd logpath 2>/dev/null) || matches=""
                [[ "$matches" == *"$F2B_LOGPATH"* ]] && return 0
            fi
        fi
        sleep 0.5
    done
    return 1
}

fail2ban_lock() {
    local lock_dir
    command -v flock >/dev/null 2>&1 || { ui_fail '缺少 flock，请先安装 util-linux。'; return 1; }
    lock_dir=$(dirname "$F2B_LOCK_FILE")
    [ ! -L "$lock_dir" ] || { ui_fail 'Fail2ban 锁目录为符号链接，未修改。'; return 1; }
    (umask 077; mkdir -p -- "$lock_dir") || return 1
    [ "$(stat -c %u "$lock_dir")" = 0 ] && [ "$(stat -c %a "$lock_dir")" = 700 ] || {
        ui_fail 'Fail2ban 锁目录必须为 root 所有且权限为 700。'; return 1;
    }
    [ ! -L "$F2B_LOCK_FILE" ] && { [ ! -e "$F2B_LOCK_FILE" ] || [ -f "$F2B_LOCK_FILE" ]; } || {
        ui_fail 'Fail2ban 锁文件类型不安全，未修改。'; return 1;
    }
    exec 9>>"$F2B_LOCK_FILE" || return 1
    flock -n 9 || { ui_fail '已有 Fail2ban 配置任务运行，请稍后重试。'; return 1; }
}

fail2ban_check_target() {
    local target=$1
    if [ -L "$F2B_CONFIG_DIR/jail.d" ] || [ -L "$target" ] ||
       { [ -e "$target" ] && { [ ! -f "$target" ] || ! grep -Fxq '# Managed by sec-toolbox Fail2ban SSH protection.' "$target"; }; }; then
        ui_fail "$target 非工具托管的普通文件或使用了符号链接，未覆盖。"
        return 1
    fi
}

fail2ban_backup() {
    local target=$1 dir
    [ ! -L "$F2B_BACKUP_ROOT" ] || return 1
    mkdir -p -- "$F2B_BACKUP_ROOT" && chmod 700 -- "$F2B_BACKUP_ROOT" || return 1
    dir=$(mktemp -d "$F2B_BACKUP_ROOT/fail2ban_$(date +%Y%m%d_%H%M%S).XXXXXX") || return 1
    [ ! -e "$target" ] || cp -p -- "$target" "$dir/config" || return 1
    printf '%s\n' "$dir"
}

fail2ban_validate() {
    if ! fail2ban-client -c "$F2B_CONFIG_DIR" -t > "$1/validate.log" 2>&1; then
        ui_fail 'Fail2ban 配置校验失败，未应用；详细错误如下：'
        tail -n 12 "$1/validate.log"
        return 1
    fi
}

fail2ban_restore_file() {
    local target=$1 backup=$2 tmp
    if [ ! -f "$backup/config" ]; then rm -f -- "$target"; return; fi
    tmp=$(mktemp "$F2B_CONFIG_DIR/jail.d/.sec-toolbox-restore.XXXXXX") || return 1
    cp -p -- "$backup/config" "$tmp" && mv -fT -- "$tmp" "$target" && return 0
    rm -f -- "$tmp"
    return 1
}

# Called after SSH reload. Keep jail policy and service enablement intact.
# Never install packages, start a stopped service or claim an unmanaged jail.
fail2ban_sync_ssh_ports() (
    local PATH="$PATH:/usr/sbin:/sbin" target="$F2B_CONFIG_DIR/jail.d/$F2B_MANAGED_NAME"
    local ports tmp="" backup="" changed=0 reloaded=0 active=0 action
    [ -e "$target" ] || [ -L "$target" ] || {
        if fail2ban_jail_active; then ui_warn '现有 SSH jail 非本工具托管，请自行核对 Fail2ban 端口。'; fi
        return 0
    }
    [ "$(id -u)" = 0 ] || { ui_fail '需要 root 权限同步 Fail2ban。'; return 1; }
    fail2ban_lock || return 1
    fail2ban_check_target "$target" || return 1
    ports=$(fail2ban_ssh_ports) || return 1
    if [ -n "${1:-}" ] && [ "$ports" != "$1" ]; then
        ui_fail "SSH 监听端口 $ports 与预期 $1 不符，未修改 Fail2ban。"
        return 1
    fi
    systemctl show-environment >/dev/null 2>&1 || return 1
    systemctl is-active --quiet fail2ban 2>/dev/null && active=1
    action=$(awk '$1=="banaction" && $2=="=" {print $3}' "$target") || return 1
    case "$action" in
        nftables-multiport|iptables-multiport) ;;
        *) ui_fail '托管的 Fail2ban 封禁动作已被修改，无法自动验证。'; return 1 ;;
    esac
    fail2ban_check_port_count "$action" "$ports" || return 1
    trap '
        rm -f -- "$tmp"
        if [ "$changed" = 1 ]; then
            fail2ban_restore_file "$target" "$backup" || ui_fail "恢复 Fail2ban 失败，请检查 $backup"
        fi
        if [ "$reloaded" = 1 ]; then
            fail2ban-client reload --restart sshd >/dev/null || ui_fail "无法重新加载原 SSH jail，请检查 $backup"
        fi
    ' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM HUP
    tmp=$(mktemp "$F2B_CONFIG_DIR/jail.d/.sec-toolbox.XXXXXX") || return 1
    awk -v ports="$ports" '
        /^[[:space:]]*\[/ { sshd=($0 ~ /^[[:space:]]*\[sshd\][[:space:]]*$/) }
        sshd && /^[[:space:]]*port[[:space:]]*=/ { ++count; print "port = " ports; next }
        { print }
        END { if (count!=1) exit 1 }
    ' "$target" > "$tmp" || { ui_fail '托管 SSH jail 格式异常，未修改。'; return 1; }
    if cmp -s "$target" "$tmp"; then
        [ "$active" = 1 ] || { ui_warn 'Fail2ban 未运行，未启动服务。'; return 0; }
        if fail2ban_jail_active && fail2ban_action_matches "$action" "$ports"; then
            ui_info "Fail2ban 已覆盖 SSH 端口 $ports。"
            return 0
        fi
    fi
    backup=$(fail2ban_backup "$target") || return 1
    chmod --reference="$target" "$tmp" || return 1
    changed=1
    mv -fT -- "$tmp" "$target" || return 1
    fail2ban_validate "$backup" || return 1
    if [ "$active" = 1 ]; then
        reloaded=1
        if ! fail2ban-client reload --restart sshd >/dev/null ||
           ! fail2ban_jail_active || ! fail2ban_action_matches "$action" "$ports"; then
            ui_fail "Fail2ban SSH jail 未能同步到端口 $ports，正在恢复。"
            return 1
        fi
        ui_ok "Fail2ban 已同步并验证 SSH 端口 $ports。"
    else
        ui_warn "Fail2ban 未运行，已将配置同步到端口 $ports，未启动服务。"
    fi
    changed=0 reloaded=0
)

fail2ban_rollback() {
    local backup="$1" file_changed="$2" old_active="$3" old_enabled="$4" target failed=0
    target="$F2B_CONFIG_DIR/jail.d/$F2B_MANAGED_NAME"
    if [ "$file_changed" = 1 ]; then
        fail2ban_restore_file "$target" "$backup" || failed=1
    fi
    if [ "$old_active" = 1 ]; then
        systemctl restart fail2ban >/dev/null 2>&1 || failed=1
    else
        systemctl stop fail2ban >/dev/null 2>&1 || true
        systemctl is-active --quiet fail2ban 2>/dev/null && failed=1
    fi
    if [ "$old_enabled" = 1 ]; then
        systemctl enable fail2ban >/dev/null 2>&1 || failed=1
    else
        systemctl disable fail2ban >/dev/null 2>&1 || true
        systemctl is-enabled --quiet fail2ban 2>/dev/null && failed=1
    fi
    [ "$failed" = 0 ] || { ui_fail "Fail2ban 回滚不完整，请检查 $backup 和服务状态。"; return 1; }
    ui_warn "已恢复原 Fail2ban 配置和服务状态；安装的软件包保留。备份: $backup"
}

install_fail2ban() (
    local PATH="$PATH:/usr/sbin:/sbin" target backup="" tmp="" ports state
    local old_active=0 old_enabled=0 file_changed=0 rollback_needed=0
    trap 'rm -f -- "$tmp"; if [ "$rollback_needed" = 1 ]; then fail2ban_rollback "$backup" "$file_changed" "$old_active" "$old_enabled"; fi' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM HUP
    [ "$(id -u)" -eq 0 ] || { ui_fail '请以 root 安装 Fail2ban。'; return 1; }
    command -v systemctl >/dev/null 2>&1 && systemctl show-environment >/dev/null 2>&1 || {
        ui_fail 'Fail2ban 自动配置需要正在运行的 systemd；未修改。'; return 1;
    }
    fail2ban_lock || return 1
    state=$(systemctl is-enabled fail2ban 2>/dev/null || true)
    case "$state" in masked*) ui_fail 'Fail2ban 已被管理员屏蔽，请先手动解除屏蔽。'; return 1;; esac
    systemctl is-active --quiet fail2ban 2>/dev/null && old_active=1
    systemctl is-enabled --quiet fail2ban 2>/dev/null && old_enabled=1
    ports=$(fail2ban_ssh_ports) || return 1
    target="$F2B_CONFIG_DIR/jail.d/$F2B_MANAGED_NAME"
    fail2ban_check_target "$target" || return 1
    backup=$(fail2ban_backup "$target") || return 1
    printf 'active=%s\nenabled=%s\nports=%s\n' "$old_active" "$old_enabled" "$ports" > "$backup/state" || return 1
    rollback_needed=1
    # Install explicit dependencies even on minimal --no-install-recommends images.
    smart_install fail2ban python3-systemd nftables || return 1
    command -v fail2ban-client >/dev/null 2>&1 || { ui_fail '安装后仍缺少 fail2ban-client。'; return 1; }
    fail2ban_select_backend && fail2ban_select_action || return 1
    fail2ban_check_port_count "$F2B_ACTION" "$ports" || return 1
    mkdir -p -- "$F2B_CONFIG_DIR/jail.d" || return 1
    tmp=$(mktemp "$F2B_CONFIG_DIR/jail.d/.sec-toolbox.XXXXXX") || return 1
    if [ "$(fail2ban_ssh_ports)" != "$ports" ]; then
        ui_fail '安装期间 SSH 端口发生变化，请重新执行。'
        return 1
    fi
    fail2ban_render_config "$ports" > "$tmp" && chmod 644 "$tmp" || return 1
    fail2ban_check_target "$target" || return 1
    file_changed=1
    mv -fT -- "$tmp" "$target" || return 1
    fail2ban_validate "$backup" || return 1
    # --now alone does not reload an already running daemon.
    if ! systemctl restart fail2ban || ! fail2ban_wait_ready "$ports" || ! systemctl enable fail2ban; then
        ui_fail 'Fail2ban 服务或 SSH 防护验证失败；检查是否有后加载的 jail 配置覆盖了本工具设置。'
        journalctl -u fail2ban --no-pager -n 15 2>/dev/null || true
        return 1
    fi
    rollback_needed=0
    ui_ok "Fail2ban SSH 防护已启用：端口 $ports，日志 $F2B_BACKEND，封禁 $F2B_ACTION。"
    ui_info "配置: $target；备份: $backup"
)
