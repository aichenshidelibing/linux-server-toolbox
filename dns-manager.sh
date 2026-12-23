#!/usr/bin/env bash
# <SEC_SCRIPT_MARKER_v2.3>
# DNS manager: conservative region detection and systemd-resolved configuration.
# It never overwrites /etc/resolv.conf and fails closed when ownership is unclear.

DNS_DROPIN="${DNS_DROPIN:-/etc/systemd/resolved.conf.d/99-sec-toolbox-dns.conf}"
DNS_BACKUP_ROOT="${DNS_BACKUP_ROOT:-/var/backups/sec-toolbox/dns}"
DNS_RESOLVED_CONF="${DNS_RESOLVED_CONF:-/etc/systemd/resolved.conf}"
DNS_RESOLVED_CONF_DIR="${DNS_RESOLVED_CONF_DIR:-/etc/systemd/resolved.conf.d}"
DNS_RESOLV_CONF="${DNS_RESOLV_CONF:-/etc/resolv.conf}"
DNS_CLOUD_CONFIG_ROOT="${DNS_CLOUD_CONFIG_ROOT:-/etc/cloud}"
DNS_CLOUD_RUNTIME_CONFIG="${DNS_CLOUD_RUNTIME_CONFIG:-/run/cloud-init/network-config.json}"
DNS_CLOUD_INSTANCE_CONFIG="${DNS_CLOUD_INSTANCE_CONFIG:-/var/lib/cloud/instance/network-config.json}"
DNS_NM_CONFIG_ROOT="${DNS_NM_CONFIG_ROOT:-/etc/NetworkManager}"
DNS_RESOLVED_RUNTIME_DIR="${DNS_RESOLVED_RUNTIME_DIR:-/run/systemd/resolve}"
DNS_GEO_TIMEOUT="${DNS_GEO_TIMEOUT:-5}"
DNS_QUERY_TIMEOUT="${DNS_QUERY_TIMEOUT:-5}"
DNS_LOCK_FILE="${DNS_LOCK_FILE:-/run/lock/sec-toolbox-dns.lock}"

ui_info() { printf '[INFO] %s\n' "$*"; }
ui_ok() { printf '[ OK ] %s\n' "$*"; }
ui_warn() { printf '[WARN] %s\n' "$*"; }
ui_fail() { printf '[FAIL] %s\n' "$*" >&2; }

dns_trim_code() {
    # Keep only a two-letter ISO country code.  APIs are expected to return a
    # code, never a free-form location string.
    printf '%s' "$1" | tr -d '\r[:space:]' | tr '[:lower:]' '[:upper:]' |
        sed -nE 's/^([A-Z]{2})$/\1/p'
}

dns_geo_ipapi() {
    local body
    if command -v curl >/dev/null 2>&1; then
        body=$(curl -fsSL --proto '=https' --proto-redir '=https' --connect-timeout "$DNS_GEO_TIMEOUT" --max-time "$DNS_GEO_TIMEOUT" \
            https://ipapi.co/country/ 2>/dev/null) || return 1
    elif command -v wget >/dev/null 2>&1; then
        body=$(wget --https-only --max-redirect=0 -qO- --timeout="$DNS_GEO_TIMEOUT" --tries=1 https://ipapi.co/country/ 2>/dev/null) || return 1
    else
        return 1
    fi
    dns_trim_code "$body"
}

dns_geo_countryis() {
    local body
    if command -v curl >/dev/null 2>&1; then
        body=$(curl -fsSL --proto '=https' --proto-redir '=https' --connect-timeout "$DNS_GEO_TIMEOUT" --max-time "$DNS_GEO_TIMEOUT" \
            https://api.country.is/ 2>/dev/null) || return 1
    elif command -v wget >/dev/null 2>&1; then
        body=$(wget --https-only --max-redirect=0 -qO- --timeout="$DNS_GEO_TIMEOUT" --tries=1 https://api.country.is/ 2>/dev/null) || return 1
    else
        return 1
    fi
    local code
    code=$(printf '%s' "$body" | grep -oE '"country"[[:space:]]*:[[:space:]]*"[A-Za-z]{2}"' | head -n1 | sed -E 's/.*"([A-Za-z]{2})"/\1/')
    dns_trim_code "$code"
}

dns_geo_ipwho() {
    local body code
    if command -v curl >/dev/null 2>&1; then
        body=$(curl -fsSL --proto '=https' --proto-redir '=https' --connect-timeout "$DNS_GEO_TIMEOUT" --max-time "$DNS_GEO_TIMEOUT" \
            https://ipwho.is/ 2>/dev/null) || return 1
    elif command -v wget >/dev/null 2>&1; then
        body=$(wget --https-only --max-redirect=0 -qO- --timeout="$DNS_GEO_TIMEOUT" --tries=1 https://ipwho.is/ 2>/dev/null) || return 1
    else
        return 1
    fi
    printf '%s' "$body" | grep -qE '"success"[[:space:]]*:[[:space:]]*true' || return 1
    code=$(printf '%s' "$body" | grep -oE '"country_code"[[:space:]]*:[[:space:]]*"[A-Za-z]{2}"' | head -n1 | sed -E 's/.*"([A-Za-z]{2})"/\1/')
    dns_trim_code "$code"
}

dns_region_for_code() {
    case "$1" in
        CN) printf 'cn\n' ;;
        *) printf 'global\n' ;;
    esac
}

# At least two valid providers must agree.  A failed provider is tolerated
# only when the other two independently agree; a 1:1 conflict fails closed.
detect_dns_region() {
    local result code region cn=0 global=0
    DNS_GEO_RESULTS=()
    for result in ipapi countryis ipwho; do
        code=""
        case "$result" in
            ipapi) code=$(dns_geo_ipapi 2>/dev/null || true) ;;
            countryis) code=$(dns_geo_countryis 2>/dev/null || true) ;;
            ipwho) code=$(dns_geo_ipwho 2>/dev/null || true) ;;
        esac
        code=$(dns_trim_code "$code")
        if [ -n "$code" ]; then
            region=$(dns_region_for_code "$code")
            DNS_GEO_RESULTS+=("$result:$code:$region")
            if [ "$region" = cn ]; then cn=$((cn + 1)); else global=$((global + 1)); fi
        else
            DNS_GEO_RESULTS+=("$result:failed")
        fi
    done
    if [ "$cn" -ge 2 ] && [ "$cn" -gt "$global" ]; then
        DNS_REGION=cn
        return 0
    fi
    if [ "$global" -ge 2 ] && [ "$global" -gt "$cn" ]; then
        DNS_REGION=global
        return 0
    fi
    # Two valid equal votes (CN/global) or fewer than two valid votes are
    # intentionally rejected; never guess from a single endpoint.
    DNS_REGION=""
    return 1
}

dns_candidates_for_region() {
    case "$1" in
        cn)
            DNS_PRIMARY='223.5.5.5 119.29.29.29'
            DNS_FALLBACK='180.76.76.76'
            DNS_IPV6_PRIMARY='2400:3200::1 2400:3200:baba::1'
            DNS_IPV6_FALLBACK='2400:da00::6666'
            ;;
        global)
            DNS_PRIMARY='1.1.1.1 8.8.8.8'
            DNS_FALLBACK='9.9.9.9'
            DNS_IPV6_PRIMARY='2606:4700:4700::1111 2001:4860:4860::8888'
            DNS_IPV6_FALLBACK='2620:fe::fe'
            ;;
        *) return 1 ;;
    esac
}

dns_systemd_resolved_active() {
    command -v resolvectl >/dev/null 2>&1 || return 1
    command -v systemctl >/dev/null 2>&1 || return 1
    systemctl is-active --quiet systemd-resolved
}

dns_resolv_conf_owned() {
    [ -L "$DNS_RESOLV_CONF" ] || return 1
    local target
    target=$(readlink -f "$DNS_RESOLV_CONF" 2>/dev/null) || return 1
    case "$target" in
        "$DNS_RESOLVED_RUNTIME_DIR/stub-resolv.conf"|"$DNS_RESOLVED_RUNTIME_DIR/resolv.conf") return 0 ;;
        *) return 1 ;;
    esac
}

dns_cloud_init_active() {
    command -v systemctl >/dev/null 2>&1 || return 1
    local unit service_manages=0 status
    for unit in cloud-init-local.service cloud-init.service cloud-config.service cloud-final.service; do
        if systemctl is-active --quiet "$unit" 2>/dev/null ||
           systemctl is-enabled --quiet "$unit" 2>/dev/null; then
            service_manages=1
            break
        fi
    done
    [ "$service_manages" -eq 1 ] || return 1
    status=$(/usr/bin/python3 - "$DNS_CLOUD_CONFIG_ROOT" "$DNS_CLOUD_RUNTIME_CONFIG" "$DNS_CLOUD_INSTANCE_CONFIG" <<'PY'
import glob, json, os, sys
root, runtime, instance = sys.argv[1:]
try:
    import yaml
    if os.path.islink(root) or (os.path.lexists(root) and not os.path.isdir(root)): raise ValueError()
    files=[]
    base=os.path.join(root,'cloud.cfg')
    if os.path.lexists(base): files.append(base)
    drop=os.path.join(root,'cloud.cfg.d')
    if os.path.islink(drop) or (os.path.lexists(drop) and not os.path.isdir(drop)): raise ValueError()
    files.extend(sorted(glob.glob(os.path.join(drop,'*.cfg'))))
    class UniqueLoader(yaml.SafeLoader): pass
    def mapping(loader,node,deep=False):
        result={}
        for k,v in node.value:
            key=loader.construct_object(k,deep=deep)
            if key in result: raise ValueError()
            result[key]=loader.construct_object(v,deep=deep)
        return result
    UniqueLoader.add_constructor(yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG,mapping)
    managed=False
    for path in files:
        if os.path.islink(path) or not os.path.isfile(path) or os.path.getsize(path)>1024*1024: raise ValueError()
        with open(path,encoding='utf-8') as stream: data=yaml.load(stream,Loader=UniqueLoader)
        if data is None: continue
        if not isinstance(data,dict): raise ValueError()
        if 'manage_resolv_conf' in data:
            if type(data['manage_resolv_conf']) is not bool: raise ValueError()
            managed=managed or data['manage_resolv_conf']
        network=data.get('network')
        if network not in (None,{}) and network != {'config':'disabled'}: managed=True
    for path in (runtime,instance):
        if not os.path.lexists(path): continue
        if os.path.islink(path) or not os.path.isfile(path) or os.path.getsize(path)>1024*1024: raise ValueError()
        with open(path,encoding='utf-8') as stream: data=json.load(stream)
        if data not in (None,{}) and data != {'config':'disabled'}: managed=True
    print('managed' if managed else 'unmanaged')
except Exception:
    print('unknown')
PY
    ) || return 0
    [ "$status" = managed ] || [ "$status" = unknown ]
}

# Return one active non-loopback connection UUID. UUIDs are used instead of
# names because connection names may contain colons and shell metacharacters.
dns_nm_active_connection() {
    local uuid type dev count=0 listing
    DNS_NM_UUID="" DNS_NM_DEVICE=""
    command -v nmcli >/dev/null 2>&1 || return 1
    listing=$(nmcli -t -f UUID,TYPE,DEVICE connection show --active 2>/dev/null) || return 1
    while IFS=: read -r uuid type dev; do
        [ -n "$uuid" ] || continue
        [ -n "$dev" ] || continue
        case "$type" in
            802-3-ethernet|802-11-wireless|bond|bridge|vlan)
                count=$((count + 1))
                DNS_NM_UUID="$uuid"
                DNS_NM_DEVICE="$dev"
                ;;
        esac
    done <<< "$listing"
    [ "$count" -eq 1 ] && return 0
    DNS_NM_UUID=""
    DNS_NM_DEVICE=""
    return 1
}

dns_conflict_in_file() {
    local file="$1"
    [ -f "$file" ] || return 1
    grep -qE '^[[:space:]]*(DNS|FallbackDNS|Domains)[[:space:]]*=[[:space:]]*[^[:space:]]' "$file"
}

dns_resolved_conflicts() {
    local file dir
    dns_conflict_in_file "$DNS_RESOLVED_CONF" && return 0
    for dir in /usr/lib/systemd/resolved.conf.d /run/systemd/resolved.conf.d "$DNS_RESOLVED_CONF_DIR"; do
        for file in "$dir"/*.conf; do
            [ -f "$file" ] || continue
            [ "$file" = "$DNS_DROPIN" ] && continue
            dns_conflict_in_file "$file" && return 0
        done
    done
    return 1
}

dns_ownership_check() {
    [ "$(id -u)" -eq 0 ] || { ui_fail 'DNS 配置需要 root。'; return 1; }
    dns_systemd_resolved_active || { ui_fail 'systemd-resolved 未运行，拒绝接管 DNS。'; return 1; }
    dns_resolv_conf_owned || { ui_fail '/etc/resolv.conf 非 systemd-resolved 托管链接，拒绝修改。'; return 1; }
    if dns_cloud_init_active; then
        ui_fail '检测到 cloud-init 管理 DNS，拒绝修改。'
        return 1
    fi
    # NetworkManager is handled by apply_dns_region_nm only after this common
    # resolver ownership check. Other managers remain fail-closed.
    if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet NetworkManager 2>/dev/null; then
        dns_nm_active_connection || { ui_fail 'NetworkManager 正在运行，但 active 连接无法唯一识别，拒绝修改。'; return 1; }
    fi
    if dns_resolved_conflicts; then
        ui_fail '检测到已有 resolved.conf DNS 配置冲突，请先人工处理。'
        return 1
    fi
}

dns_nm_read() {
    local uuid="$1" field="$2" value
    # Terse mode escapes IPv6 colons unless explicitly disabled. Never
    # accept a partial snapshot when nmcli failed or returned several rows.
    value=$(nmcli --escape no -g "$field" connection show uuid "$uuid" 2>/dev/null) || return 1
    [[ "$value" != *$'\n'* && "$value" != *$'\r'* ]] || return 1
    case "$field" in *.ignore-auto-dns) [[ "$value" = yes || "$value" = no ]] || return 1;; esac
    [ "$value" != '--' ] || value=""
    printf '%s\n' "$value"
}

dns_nm_modify() {
    local uuid="$1"
    local dns4=${DNS_PRIMARY// /,} dns6=${DNS_IPV6_PRIMARY// /,}
    nmcli connection modify uuid "$uuid" \
        ipv4.ignore-auto-dns yes ipv4.dns "$dns4" \
        ipv6.ignore-auto-dns yes ipv6.dns "$dns6"
}

dns_nm_restore() {
    local uuid="$1" old4="$2" old4ignore="$3" old6="$4" old6ignore="$5"
    nmcli connection modify uuid "$uuid" \
        ipv4.ignore-auto-dns "$old4ignore" ipv4.dns "$old4" \
        ipv6.ignore-auto-dns "$old6ignore" ipv6.dns "$old6" >/dev/null 2>&1
}

dns_nm_reactivate() {
    nmcli device reapply "$DNS_NM_DEVICE" >/dev/null 2>&1 ||
        nmcli connection up uuid "$DNS_NM_UUID" ifname "$DNS_NM_DEVICE" >/dev/null 2>&1
}

dns_nm_save_backup() {
    local uuid="$1" old4="$2" old4ignore="$3" old6="$4" old6ignore="$5" stamp backup_dir
    [ ! -L "$DNS_BACKUP_ROOT" ] || return 1
    mkdir -p -- "$DNS_BACKUP_ROOT" || return 1
    chmod 0700 "$DNS_BACKUP_ROOT" || return 1
    stamp=$(date -u +%Y%m%dT%H%M%SZ) || return 1
    backup_dir=$(mktemp -d "$DNS_BACKUP_ROOT/${stamp}.nm.XXXXXX") || return 1
    ( umask 077; printf 'uuid=%s\nipv4.dns=%s\nipv4.ignore-auto-dns=%s\nipv6.dns=%s\nipv6.ignore-auto-dns=%s\n' \
        "$uuid" "$old4" "$old4ignore" "$old6" "$old6ignore" > "$backup_dir/connection-values" ) || return 1
    DNS_NM_BACKUP_DIR="$backup_dir"
}

dns_with_lock() (
    command -v flock >/dev/null 2>&1 || { ui_fail '缺少 flock，无法安全配置 DNS。'; return 1; }
    [ ! -L "$DNS_LOCK_FILE" ] && { [ ! -e "$DNS_LOCK_FILE" ] || [ -f "$DNS_LOCK_FILE" ]; } || {
        ui_fail 'DNS 配置锁路径不安全，已停止。'; return 1
    }
    exec 8>"$DNS_LOCK_FILE" || return 1
    flock -n 8 || { ui_warn '已有 DNS 配置正在运行，请稍后重试。'; return 1; }
    "$@"
)

apply_dns_region_nm() { dns_with_lock dns_apply_region_nm "$@"; }

# The caller holds DNS_LOCK_FILE across snapshot, mutation, validation and rollback.
dns_apply_region_nm() (
    local region="$1" old4 old4ignore old6 old6ignore dns_exit_status
    dns_candidates_for_region "$region" || return 1
    dns_ownership_check || return 1
    dns_nm_active_connection || { ui_fail '没有可安全修改的 active NetworkManager 连接。'; return 1; }
    old4=$(dns_nm_read "$DNS_NM_UUID" ipv4.dns) || return 1
    old4ignore=$(dns_nm_read "$DNS_NM_UUID" ipv4.ignore-auto-dns) || return 1
    old6=$(dns_nm_read "$DNS_NM_UUID" ipv6.dns) || return 1
    old6ignore=$(dns_nm_read "$DNS_NM_UUID" ipv6.ignore-auto-dns) || return 1
    dns_nm_save_backup "$DNS_NM_UUID" "$old4" "$old4ignore" "$old6" "$old6ignore" || return 1
    # Keep recovery inside this worker: the lock stays held through EXIT, and
    # an interrupted mutation must restore the same profile snapshot.
    trap 'dns_exit_status=$?; trap - EXIT; trap "" HUP INT TERM
        dns_nm_restore "$DNS_NM_UUID" "$old4" "$old4ignore" "$old6" "$old6ignore" >/dev/null 2>&1 ||
            ui_fail "NetworkManager DNS 回滚失败，请检查 $DNS_NM_BACKUP_DIR。"
        dns_nm_reactivate >/dev/null 2>&1 || ui_fail "恢复后的连接未能重新激活，请检查 $DNS_NM_BACKUP_DIR。"
        exit "$dns_exit_status"' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    if ! dns_nm_modify "$DNS_NM_UUID" || ! dns_nm_reactivate || ! dns_runtime_has_candidates || ! dns_query_ok; then
        ui_warn 'NetworkManager DNS 验证失败，正在恢复原配置。'
        return 1
    fi
    trap - EXIT HUP INT TERM
    ui_ok "DNS 已通过 NetworkManager 配置为 ${region} 候选并验证成功，原配置备份保存在 $DNS_NM_BACKUP_DIR。"
)

dns_link_dns_conflict() {
    # A global route-only root domain (~.) should outrank ordinary per-link
    # default-route DNS, including DHCP-provided servers. Refuse only when a
    # link already has its own ~. route, which would make both server sets
    # equally specific. More specific split-DNS domains remain available.
    local listing
    listing=$(LC_ALL=C resolvectl status 2>/dev/null) && [ -n "$listing" ] || return 0
    awk '
        /^Link [0-9]+ / { in_link = 1; next }
        /^[^[:space:]]/ { in_link = 0 }
        in_link && /^[[:space:]]*DNS Domain:/ {
            sub(/^[[:space:]]*DNS Domain:[[:space:]]*/, "", $0)
            count = split($0, domains, /[[:space:]]+/)
            for (i = 1; i <= count; i++) if (domains[i] == "~.") found = 1
        }
        END { exit !found }
    ' <<< "$listing"
}

dns_atomic_write() {
    local file="$1" tmp
    mkdir -p -- "$(dirname -- "$file")" || return 1
    tmp=$(mktemp "${file}.XXXXXX") || return 1
    cat > "$tmp" <<EOF || { rm -f -- "$tmp"; return 1; }
# Managed by Security Toolbox dns-manager.sh
[Resolve]
DNS=$DNS_PRIMARY $DNS_IPV6_PRIMARY
FallbackDNS=$DNS_FALLBACK $DNS_IPV6_FALLBACK
Domains=~.
EOF
    chmod 0644 "$tmp" || { rm -f "$tmp"; return 1; }
    mv -f -- "$tmp" "$file" || { rm -f "$tmp"; return 1; }
}

dns_reload() {
    systemctl reload systemd-resolved >/dev/null 2>&1 || systemctl restart systemd-resolved >/dev/null 2>&1
}

dns_query_ok() {
    # A successful cached answer can hide a broken upstream path. Clear the
    # local resolved cache first, with a bound on every resolver operation.
    timeout "$DNS_QUERY_TIMEOUT" resolvectl flush-caches >/dev/null 2>&1 &&
        timeout "$DNS_QUERY_TIMEOUT" resolvectl query example.com >/dev/null 2>&1 &&
        timeout "$DNS_QUERY_TIMEOUT" resolvectl query debian.org >/dev/null 2>&1
}

dns_runtime_has_candidates() {
    local current output
    if [ -n "${DNS_NM_DEVICE:-}" ]; then
        output=$(resolvectl dns "$DNS_NM_DEVICE" 2>/dev/null) || return 1
    else
        output=$(LC_ALL=C resolvectl dns 2>/dev/null) || return 1
        output=$(awk '/^Global:/ {print}' <<< "$output")
    fi
    for current in $DNS_PRIMARY; do
        awk -v ip="$current" '{for(i=1;i<=NF;i++) if($i==ip) ok=1} END {exit !ok}' <<< "$output" || return 1
    done
}

dns_restore_backup() {
    local state="$1" backup_dir="$2" tmp
    if [ "$state" = present ]; then
        tmp=$(mktemp "${DNS_DROPIN}.restore.XXXXXX") || return 1
        cp -a -- "$backup_dir/owned-dropin.conf" "$tmp" || { rm -f -- "$tmp"; return 1; }
        mv -f -- "$tmp" "$DNS_DROPIN" || { rm -f -- "$tmp"; return 1; }
    else
        rm -f -- "$DNS_DROPIN" || return 1
    fi
    dns_reload
}

apply_dns_region() { dns_with_lock dns_apply_region "$@"; }

dns_apply_region() (
    local region="$1" state=absent backup_dir="" stamp dns_exit_status
    dns_candidates_for_region "$region" || return 1
    dns_ownership_check || return 1
    if dns_nm_active_connection; then
        dns_apply_region_nm "$region"
        return $?
    fi
    if [ -L "$DNS_DROPIN" ] || [ -L "$DNS_RESOLVED_CONF_DIR" ]; then
        ui_fail 'DNS drop-in 是符号链接，拒绝覆盖。'
        return 1
    fi
    if [ -e "$DNS_DROPIN" ]; then
        [ -f "$DNS_DROPIN" ] || { ui_fail 'DNS drop-in 不是普通文件，拒绝覆盖。'; return 1; }
        grep -qFx '# Managed by Security Toolbox dns-manager.sh' "$DNS_DROPIN" || {
            ui_fail 'DNS drop-in 已存在但不属于本工具，拒绝覆盖。'
            return 1
        }
        state=present
    fi
    if dns_link_dns_conflict; then
        ui_fail '检测到网卡级 DNS 配置，拒绝覆盖网络管理器提供的解析器。'
        return 1
    fi
    [ ! -L "$DNS_BACKUP_ROOT" ] || return 1
    mkdir -p -- "$DNS_BACKUP_ROOT" || return 1
    chmod 0700 "$DNS_BACKUP_ROOT" || return 1
    stamp=$(date -u +%Y%m%dT%H%M%SZ) || return 1
    backup_dir=$(mktemp -d "$DNS_BACKUP_ROOT/${stamp}.XXXXXX") || return 1
    if [ "$state" = present ]; then
        cp -a -- "$DNS_DROPIN" "$backup_dir/owned-dropin.conf" || return 1
    else
        : > "$backup_dir/owned-dropin.absent" || return 1
    fi
    trap 'dns_exit_status=$?; trap - EXIT; trap "" HUP INT TERM
        dns_restore_backup "$state" "$backup_dir" >/dev/null 2>&1 || ui_fail "DNS 回滚失败，请从 $backup_dir 恢复备份。"
        exit "$dns_exit_status"' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    if ! dns_atomic_write "$DNS_DROPIN" || ! dns_reload || ! dns_runtime_has_candidates || ! dns_query_ok; then
        ui_warn 'DNS 新配置验证失败，正在回滚。'
        return 1
    fi
    trap - EXIT HUP INT TERM
    ui_ok "DNS 已配置为 ${region} 候选并验证成功，变更前备份保存在 $backup_dir。"
)

auto_configure_dns() {
    if ! detect_dns_region; then
        ui_fail 'DNS 地理判定票数不足或冲突，保持当前配置。'
        return 1
    fi
    ui_info "DNS 地理判定结果: ${DNS_REGION}"
    apply_dns_region "$DNS_REGION"
}

dns_user_disclosure() {
    ui_warn '自动判定会向 ipapi.co、country.is、ipwho.is 发送本机出口 IP，用于取得国家代码。'
    ui_warn '只有至少两个服务给出一致结果时才会继续；结果不足或冲突时保持当前 DNS。'
}

dns_manager_main() {
    [ "$(id -u)" -eq 0 ] || { ui_fail '请以 root 运行。'; return 1; }
    dns_user_disclosure
    if [ "${DNS_ASSUME_YES:-0}" != 1 ]; then
        local answer
        read -r -p '继续自动判定并配置 DNS？[y/N] ' answer || return 1
        case "$answer" in y|Y|yes|YES) ;; *) ui_info '已取消，当前 DNS 未改变。'; return 0 ;; esac
    fi
    auto_configure_dns
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then dns_manager_main; fi
