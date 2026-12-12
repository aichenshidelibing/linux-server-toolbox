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

fail2ban_is_protected() {
    local PATH="$PATH:/usr/sbin:/sbin"
    command -v fail2ban-client >/dev/null 2>&1 &&
        systemctl is-active --quiet fail2ban 2>/dev/null &&
        fail2ban-client status sshd >/dev/null 2>&1
}

fail2ban_ssh_ports() {
    local config ports socket listeners parsed socket_ports=""
    config=$(sshd -T -f "${SSHD_CONFIG:-/etc/ssh/sshd_config}" 2>/dev/null) || {
        ui_fail '无法校验 SSH 配置并确定端口；请先修复 sshd -T 的错误。' >&2; return 1;
    }
    ports=$(awk '$1=="port" {print $2}' <<< "$config")
    # Socket activation may listen on a different port than sshd_config.
    for socket in ssh.socket sshd.socket; do
        if systemctl is-active --quiet "$socket" 2>/dev/null; then
            listeners=$(systemctl show "$socket" --property=Listen --value 2>/dev/null) || return 1
            parsed=$(awk '{for(i=1;i<NF;i++) if($(i+1)=="(Stream)") {n=split($i,a,":"); print a[n]}}' <<< "$listeners")
            [ -n "$parsed" ] || { ui_fail "无法识别 $socket 的实际监听端口，未修改。" >&2; return 1; }
            socket_ports+="$parsed"$'\n'
        fi
    done
    [ -z "$socket_ports" ] || ports=${socket_ports%$'\n'}
    [ -n "$ports" ] || return 1
    awk '/^[0-9]+$/ && $0>=1 && $0<=65535 {next} {exit 1}' <<< "$ports" || return 1
    sort -nu <<< "$ports" | paste -sd, -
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

fail2ban_render_config() {
    local ports="$1"
    cat <<EOF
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
    fi
    [ "$F2B_BACKEND" != systemd ] || printf '%s\n' 'journalmatch = _SYSTEMD_UNIT=ssh.service + _SYSTEMD_UNIT=sshd.service + _COMM=sshd + _COMM=sshd-session'
    return 0
}

fail2ban_wait_ready() {
    local ports="$1" attempt matches actual_ports
    for attempt in {1..10}; do
        if fail2ban_is_protected; then
            actual_ports=$(fail2ban-client get sshd action "$F2B_ACTION" port 2>/dev/null) || actual_ports=""
            if [ "$actual_ports" = "$ports" ]; then
                if [ "$F2B_BACKEND" = systemd ]; then
                    matches=$(fail2ban-client get sshd journalmatch 2>/dev/null) || matches=""
                    [[ "$matches" == *'_COMM=sshd'* ]] && return 0
                else
                    matches=$(fail2ban-client get sshd logpath 2>/dev/null) || matches=""
                    [[ "$matches" == *"$F2B_LOGPATH"* ]] && return 0
                fi
            fi
        fi
        sleep 0.5
    done
    return 1
}

fail2ban_rollback() {
    local backup="$1" file_changed="$2" old_active="$3" old_enabled="$4" target failed=0
    target="$F2B_CONFIG_DIR/jail.d/$F2B_MANAGED_NAME"
    if [ "$file_changed" = 1 ]; then
        if [ -f "$backup/config" ]; then cp -p -- "$backup/config" "$target" || failed=1
        else rm -f -- "$target" || failed=1; fi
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
    local PATH="$PATH:/usr/sbin:/sbin" target backup="" tmp="" ports state lock_dir
    local old_active=0 old_enabled=0 file_changed=0 rollback_needed=0
    trap 'rm -f -- "$tmp"; if [ "$rollback_needed" = 1 ]; then fail2ban_rollback "$backup" "$file_changed" "$old_active" "$old_enabled"; fi' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    [ "$(id -u)" -eq 0 ] || { ui_fail '请以 root 安装 Fail2ban。'; return 1; }
    command -v systemctl >/dev/null 2>&1 && systemctl show-environment >/dev/null 2>&1 || {
        ui_fail 'Fail2ban 自动配置需要正在运行的 systemd；未修改。'; return 1;
    }
    command -v flock >/dev/null 2>&1 || { ui_fail '缺少 flock，请先安装 util-linux。'; return 1; }
    lock_dir=$(dirname "$F2B_LOCK_FILE")
    [ ! -L "$lock_dir" ] || { ui_fail 'Fail2ban 锁目录为符号链接，未修改。'; return 1; }
    mkdir -p -m 700 -- "$lock_dir" || return 1
    [ "$(stat -c %u "$lock_dir")" = 0 ] && [ "$(stat -c %a "$lock_dir")" = 700 ] || {
        ui_fail 'Fail2ban 锁目录必须为 root 所有且权限为 700。'; return 1;
    }
    [ ! -L "$F2B_LOCK_FILE" ] && { [ ! -e "$F2B_LOCK_FILE" ] || [ -f "$F2B_LOCK_FILE" ]; } || {
        ui_fail 'Fail2ban 锁文件类型不安全，未修改。'; return 1;
    }
    exec 9>"$F2B_LOCK_FILE" || return 1
    flock -n 9 || { ui_fail '已有 Fail2ban 配置任务运行，请稍后重试。'; return 1; }
    state=$(systemctl is-enabled fail2ban 2>/dev/null || true)
    case "$state" in masked*) ui_fail 'Fail2ban 已被管理员屏蔽，请先手动解除屏蔽。'; return 1;; esac
    systemctl is-active --quiet fail2ban 2>/dev/null && old_active=1
    systemctl is-enabled --quiet fail2ban 2>/dev/null && old_enabled=1
    ports=$(fail2ban_ssh_ports) || return 1
    target="$F2B_CONFIG_DIR/jail.d/$F2B_MANAGED_NAME"
    [ ! -L "$target" ] || { ui_fail 'Fail2ban 管理配置为符号链接，未修改。'; return 1; }
    if [ -e "$target" ] && { [ ! -f "$target" ] || ! grep -Fxq '# Managed by sec-toolbox Fail2ban SSH protection.' "$target"; }; then
        ui_fail "$target 已存在且并非本工具管理，未覆盖。"; return 1
    fi
    mkdir -p -- "$F2B_BACKUP_ROOT" || return 1
    chmod 700 -- "$F2B_BACKUP_ROOT" || return 1
    backup=$(mktemp -d "$F2B_BACKUP_ROOT/fail2ban_$(date +%Y%m%d_%H%M%S).XXXXXX") || return 1
    [ ! -e "$target" ] || cp -p -- "$target" "$backup/config" || return 1
    printf 'active=%s\nenabled=%s\nports=%s\n' "$old_active" "$old_enabled" "$ports" > "$backup/state" || return 1
    rollback_needed=1
    # Install explicit dependencies even on minimal --no-install-recommends images.
    smart_install fail2ban python3-systemd nftables || return 1
    command -v fail2ban-client >/dev/null 2>&1 || { ui_fail '安装后仍缺少 fail2ban-client。'; return 1; }
    fail2ban_select_backend && fail2ban_select_action || return 1
    mkdir -p -- "$F2B_CONFIG_DIR/jail.d" || return 1
    tmp=$(mktemp "$F2B_CONFIG_DIR/jail.d/.sec-toolbox.XXXXXX") || return 1
    fail2ban_render_config "$ports" > "$tmp" && chmod 644 "$tmp" || return 1
    file_changed=1
    mv -f -- "$tmp" "$target" || return 1
    if ! fail2ban-client -c "$F2B_CONFIG_DIR" -t > "$backup/validate.log" 2>&1; then
        ui_fail 'Fail2ban 配置校验失败，未应用；详细错误如下：'
        tail -n 12 "$backup/validate.log"
        return 1
    fi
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
