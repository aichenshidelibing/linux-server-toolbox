#!/usr/bin/env bash
# <SEC_SCRIPT_MARKER_v2.3>
# ACME certificate issuance for server hosts.
# Only HTTP-01 standalone mode is offered: port 80 must be free and reachable.

CERT_ACME_HOME=${CERT_ACME_HOME:-/var/lib/sec-toolbox/acme}
CERT_ROOT=${CERT_ROOT:-/etc/ssl/sec-toolbox/certs}
CERT_SERVICE=${CERT_SERVICE:-sec-toolbox-acme-renew.service}
CERT_TIMER=${CERT_TIMER:-sec-toolbox-acme-renew.timer}
CERT_SYSTEMD_DIR=${CERT_SYSTEMD_DIR:-/etc/systemd/system}
CERT_LOCK=${CERT_LOCK:-/var/lock/sec-toolbox-certificate.lock}
CERT_LITESSL_DIRECTORY=${CERT_LITESSL_DIRECTORY:-https://acme.litessl.com/acme/v2/directory}
CERT_ACME_VERSION=3.1.7

certificate_require_commands() {
    local command_name
    for command_name in curl getent ss flock python3 hostname ip awk sort sed grep tr stat mktemp bash openssl sha256sum; do
        command -v "$command_name" >/dev/null 2>&1 || {
            ui_fail "缺少 $command_name，无法安全申请证书。"
            return 1
        }
    done
}

certificate_validate_domain() {
    local domain=$1
    [ -n "$domain" ] || return 1
    [ "${#domain}" -le 253 ] || return 1
    [[ "$domain" == *.* ]] || return 1
    [[ ! "$domain" =~ ^[0-9]+(\.[0-9]+){3}$ ]] || return 1
    [[ "$domain" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || return 1
    [[ "$domain" != *..* ]] || return 1
    local label
    local -a labels
    IFS=. read -ra labels <<< "$domain"
    for label in "${labels[@]}"; do
        [ "${#label}" -le 63 ] || return 1
        [[ "$label" != -* && "$label" != *- ]] || return 1
    done
}

certificate_domain_path() {
    local domain=$1
    printf '%s/%s\n' "$CERT_ROOT" "$domain"
}

certificate_port80_free() {
    local listeners
    listeners=$(ss -H -ltn 'sport = :80' 2>/dev/null) || {
        ui_fail '无法查询 TCP 80 监听状态，已停止。'
        return 1
    }
    if [ -n "$listeners" ]; then
        ui_fail 'TCP 80 已被监听；standalone HTTP-01 不会停止或覆盖现有 Web 服务。'
        printf '%s\n' "$listeners" >&2
        return 1
    fi
    return 0
}

certificate_resolved_ips() {
    local domain=$1
    {
        getent ahostsv4 "$domain" 2>/dev/null | awk '{print $1}'
        getent ahostsv6 "$domain" 2>/dev/null | awk '{print $1}'
    } | sort -u
}

certificate_local_ips() {
    {
        hostname -I 2>/dev/null | tr ' ' '\n'
        ip -o -4 addr show scope global 2>/dev/null | awk '{sub(/\/.*/,"",$4); print $4}'
        ip -o -6 addr show scope global 2>/dev/null | awk '{sub(/\/.*/,"",$4); print $4}'
    } | sed '/^$/d' | sort -u
}

certificate_public_ips() {
    local endpoint value
    for endpoint in https://api.ipify.org https://ifconfig.me/ip https://icanhazip.com; do
        value=$(curl --noproxy '*' -4fsSL --proto '=https' --proto-redir '=https' --connect-timeout 3 --max-time 8 "$endpoint" 2>/dev/null | tr -d '[:space:]' || true)
        [[ "$value" =~ ^[0-9.]+$ ]] && printf '%s\n' "$value"
    done
    for endpoint in https://api64.ipify.org https://ifconfig.me/ip; do
        value=$(curl --noproxy '*' -6fsSL --proto '=https' --proto-redir '=https' --connect-timeout 3 --max-time 8 "$endpoint" 2>/dev/null | tr -d '[:space:]' || true)
        [[ "$value" == *:* ]] && printf '%s\n' "$value"
    done
}

certificate_is_public_ip() {
    python3 -c 'import ipaddress,sys; a=ipaddress.ip_address(sys.argv[1]); sys.exit(0 if a.is_global else 1)' "$1" >/dev/null 2>&1
}

certificate_preflight() {
    local domain=$1 resolved local_ips public_ips match=0 ip
    certificate_port80_free || return 1
    resolved=$(certificate_resolved_ips "$domain")
    [ -n "$resolved" ] || { ui_fail "域名 $domain 没有可解析的 A/AAAA 记录。"; return 1; }
    local_ips=$(certificate_local_ips)
    public_ips=
    while IFS= read -r ip; do
        [ -n "$ip" ] || continue
        certificate_is_public_ip "$ip" || { ui_fail "域名解析到非公网地址 $ip。"; return 1; }
        if grep -Fqx "$ip" <<< "$local_ips"; then
            match=1
        else
            [ -n "$public_ips" ] || public_ips=$(certificate_public_ips)
            if grep -Fqx "$ip" <<< "$public_ips"; then
                match=1
            else
                ui_fail "域名解析地址 $ip 未匹配本机地址或出口公网 IP；请检查所有 A/AAAA 记录、NAT 或 CDN 代理。"
                return 1
            fi
        fi
    done <<< "$resolved"
    if [ "$match" -eq 0 ]; then
        ui_fail "域名 $domain 的 DNS 结果未匹配本机地址或出口公网 IP。请先修正 A/AAAA、NAT 或代理设置。"
        return 1
    fi
    ui_warn "已确认 DNS 指向本机/出口公网地址且 TCP 80 当前空闲；云安全组、防火墙和 NAT 仍必须放行 TCP 80。"
    ui_warn 'standalone 模式会临时占用 TCP 80，申请期间不会停止已有服务。'
}

certificate_valid_secret() {
    local value=$1
    [ "${#value}" -ge 4 ] && [ "${#value}" -le 512 ] && [[ "$value" != *[[:space:]]* ]]
}

certificate_install_acme() {
    local work script version_line
    [ ! -L "$CERT_ACME_HOME" ] && [ ! -L "$CERT_ACME_HOME/acme.sh" ] || return 1
    if [ -e "$CERT_ACME_HOME" ]; then
        [ -d "$CERT_ACME_HOME" ] && [ -x "$CERT_ACME_HOME/acme.sh" ] || {
            ui_fail "ACME 目录已存在但不是本工具可复用的安装，为防止覆盖已停止：$CERT_ACME_HOME"
            return 1
        }
        [ "$(stat -c '%u:%a' "$CERT_ACME_HOME" 2>/dev/null)" = "0:700" ] || {
            ui_fail "ACME 目录权限或所有者不安全，拒绝复用：$CERT_ACME_HOME"
            return 1
        }
        return 0
    fi
    work=$(mktemp -d) || return 1
    script="$work/acme.sh"
    if ! curl -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 8 --max-time 90 \
        -o "$script" "https://raw.githubusercontent.com/acmesh-official/acme.sh/$CERT_ACME_VERSION/acme.sh"; then
        rm -rf -- "$work"
        ui_fail '无法下载 acme.sh 官方脚本。'
        return 1
    fi
    version_line=$(grep -m1 -E '^VER=' "$script" 2>/dev/null || true)
    case "$version_line" in
        "VER=$CERT_ACME_VERSION"|"VER='$CERT_ACME_VERSION'"|"VER=\"$CERT_ACME_VERSION\"") ;;
        *) rm -rf -- "$work"; ui_fail 'acme.sh 版本校验失败。'; return 1 ;;
    esac
    chmod 700 "$script" || { rm -rf -- "$work"; return 1; }
    mkdir -p -- "$(dirname -- "$CERT_ACME_HOME")" || { rm -rf -- "$work"; return 1; }
    mkdir -m 700 "$CERT_ACME_HOME" || { rm -rf -- "$work"; return 1; }
    # The upstream installer copies ./acme.sh from its working directory.
    if ! (cd -- "$work" && bash ./acme.sh --install --home "$CERT_ACME_HOME" --no-cron --no-profile); then
        rm -rf -- "$CERT_ACME_HOME" "$work"
        ui_fail 'acme.sh 安装失败，未保留部分目录。'
        return 1
    fi
    rm -rf -- "$work"
    [ -x "$CERT_ACME_HOME/acme.sh" ] || { ui_fail 'acme.sh 安装结果不完整。'; return 1; }
    chmod -R go-rwx "$CERT_ACME_HOME"
}

certificate_acme_args() {
    CERT_ACME_ARGS=(--home "$CERT_ACME_HOME" --config-home "$CERT_ACME_HOME")
    CERT_ACME_REG_ARGS=()
    case "$CERT_CA" in
        letsencrypt) CERT_ACME_ARGS+=(--server letsencrypt);;
        litessl)
            CERT_ACME_ARGS+=(--server "$CERT_LITESSL_DIRECTORY")
            CERT_ACME_REG_ARGS+=(--eab-kid "$CERT_EAB_KID" --eab-hmac-key "$CERT_EAB_HMAC")
            ;;
        *) return 1;;
    esac
}

certificate_domain_units() {
    local digest
    certificate_validate_domain "$1" || return 1
    digest=$(printf '%s' "$1" | sha256sum) || return 1
    digest=${digest%% *}
    [[ "$digest" =~ ^[a-f0-9]{64}$ ]] || return 1
    CERT_SERVICE="${CERT_SERVICE%.service}-$digest.service"
    CERT_TIMER="${CERT_TIMER%.timer}-$digest.timer"
}

certificate_no_legacy_units() {
    local unit
    for unit in "$1" "$2"; do
        [ ! -e "$CERT_SYSTEMD_DIR/$unit" ] && [ ! -L "$CERT_SYSTEMD_DIR/$unit" ] || {
            ui_fail '检测到旧版全局续期任务，请先核对并迁移为逐域名续期，避免影响未选择续期的证书。'
            return 1
        }
    done
}

certificate_write_systemd_units() {
    local domain=$1 flock_bin
    certificate_validate_domain "$domain" || return 1
    flock_bin=$(command -v flock) || return 1
    local service_path="$CERT_SYSTEMD_DIR/$CERT_SERVICE" timer_path="$CERT_SYSTEMD_DIR/$CERT_TIMER" acme="$CERT_ACME_HOME/acme.sh"
    local tmp_service tmp_timer made_service=0 made_timer=0
    mkdir -p "$CERT_SYSTEMD_DIR" || return 1
    [ ! -e "$service_path" ] && [ ! -L "$service_path" ] && [ ! -e "$timer_path" ] && [ ! -L "$timer_path" ] || { ui_fail '续期服务或定时器已存在，为防止覆盖已停止。'; return 1; }
    tmp_service=$(mktemp "$CERT_SYSTEMD_DIR/.sec-toolbox-acme-service.XXXXXX") || return 1
    tmp_timer=$(mktemp "$CERT_SYSTEMD_DIR/.sec-toolbox-acme-timer.XXXXXX") || { rm -f -- "$tmp_service"; return 1; }
    cat > "$tmp_service" <<UNIT || { rm -f -- "$tmp_service" "$tmp_timer"; return 1; }
[Unit]
Description=Security Toolbox ACME certificate renewal
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
TimeoutStartSec=1h
SuccessExitStatus=2
ExecStart=$flock_bin -w 300 $CERT_LOCK $acme --renew --ecc -d $domain --home $CERT_ACME_HOME --config-home $CERT_ACME_HOME
UNIT
    cat > "$tmp_timer" <<UNIT || { rm -f -- "$tmp_service" "$tmp_timer"; return 1; }
[Unit]
Description=Security Toolbox ACME certificate renewal timer

[Timer]
OnCalendar=*-*-* 03,15:00:00
Unit=$CERT_SERVICE
RandomizedDelaySec=30m
Persistent=true

[Install]
WantedBy=timers.target
UNIT
    chmod 644 "$tmp_service" "$tmp_timer" || { rm -f -- "$tmp_service" "$tmp_timer"; return 1; }
    if ln -- "$tmp_service" "$service_path"; then made_service=1; else
        rm -f -- "$tmp_service" "$tmp_timer"
        ui_fail '续期 service unit 已存在或无法创建，未覆盖。'
        return 1
    fi
    if ln -- "$tmp_timer" "$timer_path"; then made_timer=1; else
        [ "$service_path" -ef "$tmp_service" ] && rm -f -- "$service_path"
        rm -f -- "$tmp_service" "$tmp_timer"
        ui_fail '自动续期 unit 创建失败，发现并发修改或文件系统错误。'
        return 1
    fi
    if ! systemctl daemon-reload || ! systemctl enable --now "$CERT_TIMER"; then
        systemctl disable --now "$CERT_TIMER" >/dev/null 2>&1 || true
        [ "$made_service" -eq 1 ] && [ "$service_path" -ef "$tmp_service" ] && rm -f -- "$service_path"
        [ "$made_timer" -eq 1 ] && [ "$timer_path" -ef "$tmp_timer" ] && rm -f -- "$timer_path"
        rm -f -- "$tmp_service" "$tmp_timer"
        systemctl daemon-reload >/dev/null 2>&1 || true
        ui_fail 'systemd 自动续期启用失败；已移除本次创建的 unit。证书仍已签发。'
        return 1
    fi
    rm -f -- "$tmp_service" "$tmp_timer"
}

certificate_issue() (
    local domain auto ca_choice cert_dir lock
    local CERT_SERVICE=$CERT_SERVICE CERT_TIMER=$CERT_TIMER
    local legacy_service=$CERT_SERVICE legacy_timer=$CERT_TIMER
    [ "$(id -u)" -eq 0 ] || { ui_fail '请以 root 运行证书申请。'; return 1; }
    [ "${SEC_LOCAL_MODE:-0}" != 1 ] || { ui_fail '本地模式不进行证书申请或外部下载。'; return 1; }
    certificate_require_commands || return 1
    read -rp '请输入证书域名（不支持通配符，例：example.com）: ' domain || return 1
    domain=${domain%.}
    domain=${domain,,}
    certificate_validate_domain "$domain" || { ui_fail '域名格式无效；仅支持单个标准 DNS 名称。'; return 1; }
    cert_dir=$(certificate_domain_path "$domain")
    [ ! -e "$cert_dir" ] && [ ! -L "$cert_dir" ] || { ui_fail "证书目录已存在，为防止覆盖：$cert_dir"; return 1; }
    # Old global --cron units also renew certificates whose users opted out.
    # Leave existing renewal running, but require review before adding domains.
    certificate_no_legacy_units "$legacy_service" "$legacy_timer" || return 1
    certificate_domain_units "$domain" || return 1
    printf " [1] Let's Encrypt（推荐，公开免费 ACME）\n [2] LiteSSL（需要 EAB KID/HMAC）\n"
    read -rp '请选择 CA [1/2]: ' ca_choice || return 1
    case "$ca_choice" in
        1) CERT_CA=letsencrypt;;
        2) CERT_CA=litessl;;
        *) ui_warn '已取消。'; return 1;;
    esac
    CERT_EAB_KID='' CERT_EAB_HMAC=''
    if [ "$CERT_CA" = litessl ]; then
        read -rp 'LiteSSL EAB KID（不会显示在日志中）: ' CERT_EAB_KID || return 1
        read -rsp 'LiteSSL EAB HMAC（输入不回显）: ' CERT_EAB_HMAC || return 1
        printf '\n'
        certificate_valid_secret "$CERT_EAB_KID" && certificate_valid_secret "$CERT_EAB_HMAC" || { ui_fail 'EAB KID/HMAC 格式无效。'; unset CERT_EAB_KID CERT_EAB_HMAC; return 1; }
    fi
    read -rp '申请后是否启用 systemd 自动续期？[y/N]: ' auto || return 1
    case "$auto" in y|Y|yes|YES) CERT_AUTO=1;; *) CERT_AUTO=0;; esac
    if [ "$CERT_AUTO" -eq 1 ]; then
        ui_warn 'standalone 自动续期需要续期时 TCP 80 仍空闲；本工具不会停止 Web 服务，也不会自动重载你的应用。'
    fi
    certificate_preflight "$domain" || { unset CERT_EAB_KID CERT_EAB_HMAC; return 1; }
    if [ "$CERT_AUTO" -eq 1 ]; then
        command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ] || { ui_fail '自动续期需要正常运行的 systemd。'; return 1; }
        [ ! -e "$CERT_SYSTEMD_DIR/$CERT_SERVICE" ] && [ ! -L "$CERT_SYSTEMD_DIR/$CERT_SERVICE" ] &&
            [ ! -e "$CERT_SYSTEMD_DIR/$CERT_TIMER" ] && [ ! -L "$CERT_SYSTEMD_DIR/$CERT_TIMER" ] || { ui_fail '自动续期服务或定时器已存在，为防止覆盖已停止。'; return 1; }
    fi
    mkdir -p -- "$(dirname -- "$CERT_LOCK")" || return 1
    lock=$CERT_LOCK
    if [ -L "$lock" ] || { [ -e "$lock" ] && [ ! -f "$lock" ]; }; then
        ui_fail '证书锁文件类型异常，未修改。'
        return 1
    fi
    exec 8>>"$lock" || return 1
    flock -n 8 || { ui_fail '另一个证书操作正在进行。'; return 1; }
    certificate_no_legacy_units "$legacy_service" "$legacy_timer" || return 1
    [ ! -L "$CERT_ROOT" ] && [ ! -e "$cert_dir" ] && [ ! -L "$cert_dir" ] || return 1
    certificate_install_acme || return 1
    certificate_acme_args || return 1
    ui_info '开始通过 standalone HTTP-01 申请；请确保云防火墙和 NAT 已放行 TCP 80。'
    if [ "$CERT_CA" = litessl ]; then
        # Register EAB once. acme.sh stores the account binding in its private
        # config home, so issue/install/renew commands no longer carry the key.
        "$CERT_ACME_HOME/acme.sh" "${CERT_ACME_ARGS[@]}" "${CERT_ACME_REG_ARGS[@]}" --register-account || {
            unset CERT_EAB_KID CERT_EAB_HMAC CERT_ACME_REG_ARGS
            ui_fail 'LiteSSL 账户注册失败。'
            return 1
        }
        unset CERT_EAB_KID CERT_EAB_HMAC CERT_ACME_REG_ARGS
    fi
    "$CERT_ACME_HOME/acme.sh" "${CERT_ACME_ARGS[@]}" --issue --standalone --keylength ec-256 -d "$domain" || { ui_fail '证书申请失败；未创建目标证书目录。'; return 1; }
    mkdir -p -- "$CERT_ROOT" || return 1
    mkdir -m 700 "$cert_dir" || return 1
    if ! "$CERT_ACME_HOME/acme.sh" "${CERT_ACME_ARGS[@]}" --install-cert --ecc -d "$domain" \
        --key-file "$cert_dir/privkey.pem" --fullchain-file "$cert_dir/fullchain.pem" \
        --cert-file "$cert_dir/cert.pem" --ca-file "$cert_dir/chain.pem" --reloadcmd /bin/true; then
        rm -rf -- "$cert_dir"
        ui_fail '证书复制失败，目标目录已清理。'
        return 1
    fi
    for file in "$cert_dir/privkey.pem" "$cert_dir/fullchain.pem" "$cert_dir/cert.pem" "$cert_dir/chain.pem"; do
        [ -s "$file" ] || { rm -rf -- "$cert_dir"; ui_fail '证书文件不完整，目标目录已清理。'; return 1; }
    done
    if ! chmod 700 "$cert_dir" || ! chmod 644 "$cert_dir/fullchain.pem" "$cert_dir/cert.pem" "$cert_dir/chain.pem" || ! chmod 600 "$cert_dir/privkey.pem"; then
        chmod 700 "$cert_dir" 2>/dev/null || true
        chmod 600 "$cert_dir/privkey.pem" 2>/dev/null || true
        ui_fail '证书文件权限配置失败；目录保持仅 root 可访问，请检查文件权限。'
        return 1
    fi
    if [ "$CERT_AUTO" -eq 1 ]; then
        certificate_write_systemd_units "$domain" || return 1
        ui_ok "证书已申请并启用 $CERT_TIMER 自动续期。"
    else
        ui_ok '证书已申请；未启用自动续期。'
    fi
    ui_info "证书文件：$cert_dir/fullchain.pem；私钥：$cert_dir/privkey.pem"
    unset CERT_EAB_KID CERT_EAB_HMAC
)
