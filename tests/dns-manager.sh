#!/usr/bin/env bash
# Offline tests for dns-manager.sh. No package, service, network, or live DNS changes.
set -euo pipefail
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf -- "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
eq() { [ "$1" = "$2" ] || fail "$3: got [$1], expected [$2]"; }
contains() { grep -Fq -- "$2" "$1" || fail "$3: missing [$2]"; }
source "$ROOT/dns-manager.sh"
DNS_LOCK_FILE="$TMP/dns.lock"
ui_info() { :; }; ui_ok() { :; }; ui_warn() { :; }; ui_fail() { :; }
id() { echo 0; }

(
    dns_apply_region() {
        if (exec 8>&-; flock -n "$DNS_LOCK_FILE" -c true); then fail 'DNS mutation ran without the transaction lock'; fi
        : >"$TMP/dns-mutated"
    }
    dns_apply_region_nm() { : >"$TMP/dns-mutated"; }
    exec 9>"$DNS_LOCK_FILE"
    flock -n 9 || fail 'could not hold DNS test lock'
    if apply_dns_region global; then fail 'concurrent resolved DNS transaction accepted'; fi
    if apply_dns_region_nm global; then fail 'concurrent NM DNS transaction accepted'; fi
    [ ! -e "$TMP/dns-mutated" ] || fail 'locked DNS transaction reached mutation'
    exec 9>&-
    apply_dns_region global || fail 'released DNS lock was not reusable'
    [ -e "$TMP/dns-mutated" ] || fail 'unlocked DNS transaction did not run'
    dns_apply_region_nm() { return 1; }
    if apply_dns_region_nm global; then fail 'DNS worker failure was hidden'; fi
    apply_dns_region global || fail 'failed DNS worker retained the lock'
    rm -f -- "$TMP/dns-mutated" "$DNS_LOCK_FILE"
    printf 'administrator lock target\n' >"$TMP/dns-lock-target"
    ln -s "$TMP/dns-lock-target" "$DNS_LOCK_FILE"
    if apply_dns_region global; then fail 'DNS lock symlink accepted'; fi
    eq "$(cat "$TMP/dns-lock-target")" 'administrator lock target' 'DNS lock symlink target changed'
    rm -f -- "$DNS_LOCK_FILE"
)
echo 'PASS: real DNS transaction lock rejects concurrent entry points and unsafe lock paths'

eq "$(dns_trim_code ' cn ')" CN 'country code trim'
eq "$(dns_trim_code 'United States')" '' 'invalid country code rejected'

# At least two independent agreeing providers are required.
dns_geo_ipapi() { printf CN; }
dns_geo_countryis() { printf CN; }
dns_geo_ipwho() { printf US; }
detect_dns_region || fail '2:1 majority rejected'
eq "$DNS_REGION" cn 'CN majority'
case "${DNS_GEO_RESULTS[*]}" in *ipapi:CN:cn*) ;; *) fail 'ipapi result missing' ;; esac

dns_geo_ipapi() { return 1; }
dns_geo_countryis() { printf US; }
dns_geo_ipwho() { printf US; }
detect_dns_region || fail 'two valid providers after one failure rejected'
eq "$DNS_REGION" global 'global majority after failure'
dns_geo_ipapi() { printf CN; }
dns_geo_countryis() { printf US; }
dns_geo_ipwho() { return 1; }
if detect_dns_region; then fail '1:1 conflict accepted'; fi
eq "${DNS_REGION:-}" '' 'conflict clears region'
dns_geo_ipapi() { return 1; }; dns_geo_countryis() { printf CN; }; dns_geo_ipwho() { return 1; }
if detect_dns_region; then fail 'single result accepted'; fi
echo 'PASS: country parsing and fail-closed majority voting'

# cloud-init presence is harmless unless a managed service and an actual DNS
# setting are both present. Invalid ownership data remains fail-safe.
DNS_CLOUD_CONFIG_ROOT="$TMP/cloud"
DNS_CLOUD_RUNTIME_CONFIG="$TMP/cloud-run/network-config.json"
DNS_CLOUD_INSTANCE_CONFIG="$TMP/cloud-instance/network-config.json"
mkdir -p "$DNS_CLOUD_CONFIG_ROOT/cloud.cfg.d"
: >"$DNS_CLOUD_CONFIG_ROOT/cloud.cfg"
MOCK_CLOUD_SERVICE=active
systemctl() {
    case "$1" in
        is-active) [ "$MOCK_CLOUD_SERVICE" = active ] ;;
        is-enabled) [ "$MOCK_CLOUD_SERVICE" = enabled ] ;;
        *) return 1 ;;
    esac
}
if dns_cloud_init_active; then fail 'active cloud-init without DNS settings blocked DNS'; fi
printf 'manage_resolv_conf: true\n' >"$DNS_CLOUD_CONFIG_ROOT/cloud.cfg.d/50-dns.cfg"
MOCK_CLOUD_SERVICE=disabled
if dns_cloud_init_active; then fail 'disabled cloud-init DNS setting blocked DNS'; fi
MOCK_CLOUD_SERVICE=enabled
dns_cloud_init_active || fail 'enabled cloud-init with manage_resolv_conf blocked DNS guard'
printf 'network:\n  version: 2\n  ethernets:\n    eth0:\n      dhcp4: true\n' >"$DNS_CLOUD_CONFIG_ROOT/cloud.cfg.d/50-dns.cfg"
dns_cloud_init_active || fail 'cloud-init DHCP network config without static nameservers was missed'
printf 'manage_resolv_conf: false\nnetwork:\n  ethernets:\n    eth0:\n      nameservers:\n        addresses: [1.1.1.1]\n' >"$DNS_CLOUD_CONFIG_ROOT/cloud.cfg.d/50-dns.cfg"
dns_cloud_init_active || fail 'explicit cloud-init network DNS setting was missed'
printf 'manage_resolv_conf: [true]\n' >"$DNS_CLOUD_CONFIG_ROOT/cloud.cfg.d/50-dns.cfg"
dns_cloud_init_active || fail 'malformed cloud-init ownership config did not fail closed'
MOCK_CLOUD_SERVICE=disabled
if dns_cloud_init_active; then fail 'inactive cloud-init service blocked DNS on malformed config'; fi
unset -f systemctl
echo 'PASS: cloud-init DNS guard requires a managing service and relevant settings'

# resolved ownership and conflict gates.
DNS_RESOLVED_RUNTIME_DIR="$TMP/resolve"
DNS_RESOLV_CONF="$TMP/resolv.conf"
DNS_RESOLVED_CONF="$TMP/resolved.conf"
DNS_RESOLVED_CONF_DIR="$TMP/resolved.conf.d"
DNS_DROPIN="$DNS_RESOLVED_CONF_DIR/99-sec-toolbox-dns.conf"
DNS_BACKUP_ROOT="$TMP/backups"
mkdir -p "$DNS_RESOLVED_RUNTIME_DIR" "$DNS_RESOLVED_CONF_DIR"
touch "$DNS_RESOLVED_RUNTIME_DIR/stub-resolv.conf"
ln -s "$DNS_RESOLVED_RUNTIME_DIR/stub-resolv.conf" "$DNS_RESOLV_CONF"
resolvectl() { return 0; }
dns_systemd_resolved_active() { return 0; }
systemctl() {
    case "$*" in
        'is-active --quiet systemd-resolved') return 0 ;;
        'is-active --quiet NetworkManager') return 1 ;;
        *) return 0 ;;
    esac
}
dns_resolved_conflicts() { return 1; }
dns_cloud_init_active() { return 1; }
dns_ownership_check || fail 'resolved ownership fixture rejected'
rm -f "$DNS_RESOLV_CONF"; touch "$DNS_RESOLV_CONF"
if dns_ownership_check; then fail 'regular resolv.conf accepted'; fi
rm -f "$DNS_RESOLV_CONF"; ln -s "$DNS_RESOLVED_RUNTIME_DIR/stub-resolv.conf" "$DNS_RESOLV_CONF"
printf 'DNS=1.1.1.1\n' > "$DNS_RESOLVED_CONF"
dns_resolved_conflicts() { dns_conflict_in_file "$DNS_RESOLVED_CONF"; }
if dns_ownership_check; then fail 'existing resolved DNS conflict accepted'; fi
echo 'PASS: resolved ownership and conflict gates'

# Runtime validation flushes resolved's cache before testing both names.
QUERY_LOG="$TMP/query-calls"; DNS_QUERY_TIMEOUT=3; MOCK_FLUSH=ok
timeout() { [ "$1" = "$DNS_QUERY_TIMEOUT" ] || fail 'DNS query timeout was not bounded'; shift; "$@"; }
resolvectl() {
    printf '%s\n' "$*" >>"$QUERY_LOG"
    if [ "$1" = flush-caches ]; then [ "$MOCK_FLUSH" = ok ]; else return 0; fi
}
dns_query_ok || fail 'uncached DNS health check failed'
eq "$(cat "$QUERY_LOG")" $'flush-caches\nquery example.com\nquery debian.org' 'uncached DNS query order'
: >"$QUERY_LOG"; MOCK_FLUSH=fail
if dns_query_ok; then fail 'DNS cache flush failure accepted'; fi
[ "$(wc -l <"$QUERY_LOG")" -eq 1 ] || fail 'queries ran after cache flush failure'
unset -f timeout
echo 'PASS: DNS validation clears cache and bounds fresh resolver queries'

# Ordinary DHCP DNS is overridden by global ~.; an existing link root route
# would tie with it and must block the change.
resolvectl() { cat "$TMP/resolvectl-status"; }
cat > "$TMP/resolvectl-status" <<'STATUS'
Global
       DNS Servers: 127.0.0.53
Link 2 (eth0)
       Current Scopes: DNS
       DNS Servers: 114.114.114.114
       DefaultRoute setting: yes
Link 3 (wg0)
       DNS Servers: 10.0.0.53
       DNS Domain: corp.example
STATUS
if dns_link_dns_conflict; then fail 'ordinary DHCP DNS or specific split DNS treated as root route conflict'; fi
printf 'Link 2 (eth0)\n       DNS Servers: 114.114.114.114\n       DNS Domain: ~.\n' > "$TMP/resolvectl-status"
if ! dns_link_dns_conflict; then fail 'existing link root route conflict was missed'; fi
echo 'PASS: DHCP DNS can be superseded while existing root-route DNS is protected'

NM_UUID=fixture-uuid NM_DEVICE=eth0
# Active NetworkManager profiles must be unique before mutation.
nmcli() { printf 'uuid-one:802-3-ethernet:eth0\nuuid-two:802-11-wireless:wlan0\n'; }
if dns_nm_active_connection; then fail 'multiple active NetworkManager profiles accepted'; fi
nmcli() { printf '%s:802-3-ethernet:%s\n' "$NM_UUID" "$NM_DEVICE"; }
dns_nm_active_connection || fail 'single active NetworkManager profile rejected'
eq "$DNS_NM_UUID:$DNS_NM_DEVICE" 'fixture-uuid:eth0' 'active profile selection'
nmcli() { printf 'partial\n'; return 1; }
if dns_nm_read "$NM_UUID" ipv6.dns >/dev/null; then fail 'failed nmcli snapshot accepted'; fi
nmcli() { return 1; }
printf ' DNS =  10.0.0.1\n' > "$DNS_RESOLVED_CONF"
dns_conflict_in_file "$DNS_RESOLVED_CONF" || fail 'spaced resolver setting missed'
DNS_PRIMARY="1.1.1.1 8.8.8.8"
DNS_NM_DEVICE=""
resolvectl() { printf 'Global: 11.1.1.1 8.8.8.8\nLink 2 (eth0): 1.1.1.1\n'; }
if dns_runtime_has_candidates; then fail 'substring or unrelated link passed runtime verification'; fi
resolvectl() { printf 'Global: 1.1.1.1 8.8.8.8\n'; }
dns_runtime_has_candidates || fail 'exact global DNS match missed'
resolvectl() { return 1; }
dns_link_dns_conflict || fail 'unknown link routing accepted'
echo 'PASS: exact resolver scope and address matching, failed snapshots and status errors'

# systemd-resolved write, verification, and rollback.
dns_resolved_conflicts() { return 1; }
dns_link_dns_conflict() { return 1; }
dns_ownership_check() { return 0; }
dns_reload() { return 0; }
dns_runtime_has_candidates() { [ "${RUNTIME_OK:-1}" -eq 1 ]; }
dns_query_ok() { [ "${QUERY_OK:-1}" -eq 1 ]; }
RUNTIME_OK=1 QUERY_OK=1
rm -f "$DNS_DROPIN"
apply_dns_region global || fail 'systemd transaction success rejected'
grep -q '^DNS=1.1.1.1 8.8.8.8 ' "$DNS_DROPIN" || fail 'global DNS candidates not written'
backup_dir=$(find "$DNS_BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d | head -n1)
[ -n "$backup_dir" ] || fail 'absent-state backup missing'
[ -f "$backup_dir/owned-dropin.absent" ] || fail 'absent-state marker missing'
printf '# Managed by Security Toolbox dns-manager.sh\nold resolver state\n' > "$DNS_DROPIN"; cp "$DNS_DROPIN" "$TMP/dropin-before"
RUNTIME_OK=0
if apply_dns_region cn; then fail 'failed runtime validation accepted'; fi
cmp "$TMP/dropin-before" "$DNS_DROPIN" || fail 'systemd drop-in rollback changed old state'
printf '# unrelated resolver config\n' > "$DNS_DROPIN"; cp "$DNS_DROPIN" "$TMP/unowned-dropin-before"
RUNTIME_OK=1
if apply_dns_region cn; then fail 'unowned drop-in accepted'; fi
cmp "$TMP/unowned-dropin-before" "$DNS_DROPIN" || fail 'unowned drop-in changed'
printf '# Managed by Security Toolbox dns-manager.sh\nsymlink target stays intact\n' >"$TMP/dropin-symlink-target"
cp "$TMP/dropin-symlink-target" "$TMP/dropin-symlink-before"
rm -f "$DNS_DROPIN"; ln -s "$TMP/dropin-symlink-target" "$DNS_DROPIN"
if apply_dns_region cn; then fail 'DNS drop-in symlink accepted'; fi
cmp "$TMP/dropin-symlink-before" "$TMP/dropin-symlink-target" || fail 'DNS drop-in symlink target changed'
rm -f "$DNS_DROPIN"; ln -s "$TMP/missing-dropin-target" "$DNS_DROPIN"
if apply_dns_region cn; then fail 'dangling DNS drop-in symlink accepted'; fi
echo 'PASS: systemd-resolved write, verification, and rollback'

# Signal only the current transaction worker; fixtures remain isolated from
# the host resolver. Recovery must run before the transaction lock is released.
dns_interrupt_at() {
    [ "${DNS_INTERRUPT_STAGE:-}" = "$1" ] && [ ! -e "$TMP/dns-interrupted" ] || return 0
    : >"$TMP/dns-interrupted"
    kill -s "$DNS_INTERRUPT_SIGNAL" "$BASHPID"
}
dns_test_recovery_locked() {
    if (exec 8>&-; flock -n "$DNS_LOCK_FILE" -c true); then
        : >"$TMP/dns-recovery-unlocked"
        return 1
    fi
}
(
    eval "$(declare -f dns_atomic_write | sed '1s/^dns_atomic_write /dns_atomic_write_original /')"
    eval "$(declare -f dns_restore_backup | sed '1s/^dns_restore_backup /dns_restore_backup_original /')"
    dns_atomic_write() { dns_atomic_write_original "$@" && dns_interrupt_at write; }
    dns_reload() { dns_interrupt_at reload; }
    dns_runtime_has_candidates() { dns_interrupt_at runtime; }
    dns_query_ok() { dns_interrupt_at query; }
    dns_restore_backup() { dns_test_recovery_locked && dns_restore_backup_original "$@"; }
    for DNS_INTERRUPT_SIGNAL in HUP INT TERM; do
        case "$DNS_INTERRUPT_SIGNAL" in HUP) expected=129;; INT) expected=130;; TERM) expected=143;; esac
        for before in absent present; do
            for DNS_INTERRUPT_STAGE in write reload runtime query; do
                rm -f -- "$DNS_DROPIN" "$TMP/dns-interrupted" "$TMP/dns-recovery-unlocked"
                if [ "$before" = present ]; then
                    printf '# Managed by Security Toolbox dns-manager.sh\nDNS=10.0.0.53\n' >"$DNS_DROPIN"
                    cp -- "$DNS_DROPIN" "$TMP/dns-before-interrupt"
                fi
                if apply_dns_region global; then fail "resolved $DNS_INTERRUPT_SIGNAL at $DNS_INTERRUPT_STAGE accepted"; else code=$?; fi
                eq "$code" "$expected" 'resolved signal exit code'
                [ ! -e "$TMP/dns-recovery-unlocked" ] || fail 'resolved recovery ran without DNS lock'
                if [ "$before" = present ]; then
                    cmp "$DNS_DROPIN" "$TMP/dns-before-interrupt" || fail 'resolved signal recovery changed original file'
                else [ ! -e "$DNS_DROPIN" ] || fail 'resolved signal recovery retained a previously absent file'; fi
            done
        done
    done
    # A failed resolver restart still restores the on-disk configuration,
    # then retries activation with the original file.
    DNS_INTERRUPT_STAGE=''
    dns_reload() {
        printf 'reload\n' >>"$TMP/dns-reloads"
        [ "$(wc -l <"$TMP/dns-reloads")" -gt 1 ]
    }
    for before in absent present; do
        rm -f -- "$DNS_DROPIN"; : >"$TMP/dns-reloads"
        if [ "$before" = present ]; then
            printf '# Managed by Security Toolbox dns-manager.sh\nDNS=10.0.0.53\n' >"$DNS_DROPIN"
            cp -- "$DNS_DROPIN" "$TMP/dns-before-interrupt"
        fi
        if apply_dns_region global; then fail 'resolved reload failure accepted'; fi
        eq "$(wc -l <"$TMP/dns-reloads")" 2 'resolved recovery did not reactivate the original configuration'
        if [ "$before" = present ]; then
            cmp "$DNS_DROPIN" "$TMP/dns-before-interrupt" || fail 'reload failure changed original file'
        else [ ! -e "$DNS_DROPIN" ] || fail 'reload failure retained a previously absent file'; fi
    done
)
echo 'PASS: resolved HUP/INT/TERM at write/reload/validation restores original or absent configuration under lock'

# NetworkManager update, backup, validation, and rollback.
NM_UUID='fixture-uuid'; NM_DEVICE='eth0'
NM_RUNTIME="$TMP/nm-runtime"; mkdir -p "$NM_RUNTIME"
nm_runtime_reset() {
    printf '%s\n' '10.0.0.1,10.0.0.2' >"$NM_RUNTIME/ipv4.dns"
    printf '%s\n' no >"$NM_RUNTIME/ipv4.ignore-auto-dns"
    printf '%s\n' '2001:db8::1' >"$NM_RUNTIME/ipv6.dns"
    printf '%s\n' no >"$NM_RUNTIME/ipv6.ignore-auto-dns"
}
nm_runtime_reset
nmcli() {
    if [ "$1" = -t ] && [ "$2" = -f ]; then printf '%s:802-3-ethernet:%s\n' "$NM_UUID" "$NM_DEVICE"; return 0; fi
    if [ "$1 $2" = "--escape no" ]; then shift 2; fi
    if [ "$1" = -g ]; then
        case "$2" in ipv4.dns|ipv4.ignore-auto-dns|ipv6.dns|ipv6.ignore-auto-dns) cat "$NM_RUNTIME/$2";; *) return 1;; esac; return 0
    fi
    if [ "$1" = connection ] && [ "$2" = modify ]; then
        shift 2
        while [ "$#" -gt 0 ]; do
            if [ "$1" = uuid ]; then shift 2; continue; fi
            case "$1" in ipv4.dns|ipv4.ignore-auto-dns|ipv6.dns|ipv6.ignore-auto-dns) printf '%s\n' "$2" >"$NM_RUNTIME/$1";; *) return 1;; esac
            shift 2
        done
        return 0
    fi
    if [ "$1" = device ] && [ "$2" = reapply ]; then return 0; fi
    if [ "$1" = connection ] && [ "$2" = up ]; then return 0; fi
    return 1
}
systemctl() { case "$*" in 'is-active --quiet systemd-resolved'|'is-active --quiet NetworkManager') return 0;; *) return 0;; esac; }
dns_ownership_check() { return 0; }
dns_runtime_has_candidates() { return 0; }
dns_query_ok() { [ "${NM_QUERY_OK:-1}" -eq 1 ]; }
dns_nm_active_connection() { DNS_NM_UUID=$NM_UUID; DNS_NM_DEVICE=$NM_DEVICE; return 0; }
DNS_BACKUP_ROOT="$TMP/nm-backups"; NM_QUERY_OK=1
apply_dns_region_nm global || fail 'NetworkManager success rejected'
eq "$(cat "$NM_RUNTIME/ipv4.dns")" '1.1.1.1,8.8.8.8' 'NM IPv4 update'
eq "$(cat "$NM_RUNTIME/ipv6.dns")" '2606:4700:4700::1111,2001:4860:4860::8888' 'NM IPv6 update'
eq "$(cat "$NM_RUNTIME/ipv4.ignore-auto-dns"):$(cat "$NM_RUNTIME/ipv6.ignore-auto-dns")" yes:yes 'NM auto DNS disabled'
nm_backup=$(find "$DNS_BACKUP_ROOT" -name connection-values -type f | head -n1); [ -n "$nm_backup" ] || fail 'NM backup missing'
contains "$nm_backup" 'ipv4.dns=10.0.0.1,10.0.0.2' 'NM IPv4 backup'
nm_runtime_reset; NM_QUERY_OK=0
if apply_dns_region_nm cn; then fail 'NM validation failure accepted'; fi
eq "$(cat "$NM_RUNTIME/ipv4.dns"):$(cat "$NM_RUNTIME/ipv4.ignore-auto-dns"):$(cat "$NM_RUNTIME/ipv6.dns"):$(cat "$NM_RUNTIME/ipv6.ignore-auto-dns")" '10.0.0.1,10.0.0.2:no:2001:db8::1:no' 'NM rollback values'
echo 'PASS: NetworkManager update, backup, validation, and rollback'

(
    eval "$(declare -f dns_nm_modify | sed '1s/^dns_nm_modify /dns_nm_modify_original /')"
    eval "$(declare -f dns_nm_reactivate | sed '1s/^dns_nm_reactivate /dns_nm_reactivate_original /')"
    eval "$(declare -f dns_nm_restore | sed '1s/^dns_nm_restore /dns_nm_restore_original /')"
    dns_nm_modify() { dns_nm_modify_original "$@" && dns_interrupt_at modify; }
    dns_nm_reactivate() { dns_nm_reactivate_original && dns_interrupt_at reactivate; }
    dns_runtime_has_candidates() { dns_interrupt_at runtime; }
    dns_query_ok() { dns_interrupt_at query; }
    dns_nm_restore() { dns_test_recovery_locked && dns_nm_restore_original "$@"; }
    for DNS_INTERRUPT_SIGNAL in HUP INT TERM; do
        case "$DNS_INTERRUPT_SIGNAL" in HUP) expected=129;; INT) expected=130;; TERM) expected=143;; esac
        for DNS_INTERRUPT_STAGE in modify reactivate runtime query; do
            nm_runtime_reset
            rm -f -- "$TMP/dns-interrupted" "$TMP/dns-recovery-unlocked"
            if apply_dns_region_nm global; then fail "NM $DNS_INTERRUPT_SIGNAL at $DNS_INTERRUPT_STAGE accepted"; else code=$?; fi
            eq "$code" "$expected" 'NM signal exit code'
            [ ! -e "$TMP/dns-recovery-unlocked" ] || fail 'NM recovery ran without DNS lock'
            eq "$(cat "$NM_RUNTIME/ipv4.dns"):$(cat "$NM_RUNTIME/ipv4.ignore-auto-dns"):$(cat "$NM_RUNTIME/ipv6.dns"):$(cat "$NM_RUNTIME/ipv6.ignore-auto-dns")" '10.0.0.1,10.0.0.2:no:2001:db8::1:no' 'NM signal rollback values'
        done
    done
    nm_runtime_reset
    dns_nm_modify() { printf 'partially-modified\n' >"$NM_RUNTIME/ipv4.dns"; return 1; }
    if apply_dns_region_nm global; then fail 'partial NM update failure accepted'; fi
    eq "$(cat "$NM_RUNTIME/ipv4.dns"):$(cat "$NM_RUNTIME/ipv4.ignore-auto-dns"):$(cat "$NM_RUNTIME/ipv6.dns"):$(cat "$NM_RUNTIME/ipv6.ignore-auto-dns")" '10.0.0.1,10.0.0.2:no:2001:db8::1:no' 'partial NM failure rollback values'
)
echo 'PASS: NM HUP/INT/TERM at modify/reactivate/validation restores the exact profile snapshot under lock'

for file in "$ROOT/dns-manager.sh" "$ROOT/tests/dns-manager.sh"; do bash -n "$file"; done
echo 'All DNS manager tests passed.'
