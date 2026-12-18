#!/usr/bin/env bash
# Offline service/package/firewall fixtures. Never change the live system.
set -euo pipefail
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf -- "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
eq() { [ "$1" = "$2" ] || fail "$3: [$1] != [$2]"; }
ui_info() { :; }; ui_ok() { :; }; ui_warn() { :; }; ui_fail() { :; }
source "$ROOT/lib/fail2ban.sh"

fixture() {
    F2B_CONFIG_DIR="$TMP/$1/config" F2B_BACKUP_ROOT="$TMP/$1/backups" F2B_LOCK_FILE="$TMP/$1/run/fail2ban.lock"
    F2B_AUTH_LOG="$TMP/$1/auth.log" F2B_SECURE_LOG="$TMP/$1/secure" F2B_PYTHON=mock_python
    F2B_ACTION=nftables-multiport
    ACTIVE="$TMP/$1/active" ENABLED="$TMP/$1/enabled" CALLS="$TMP/$1/calls"
    MANAGED="$F2B_CONFIG_DIR/jail.d/$F2B_MANAGED_NAME"
    mkdir -p "$F2B_CONFIG_DIR/jail.d" "$F2B_CONFIG_DIR/action.d"
    touch "$F2B_CONFIG_DIR/action.d/nftables-multiport.conf" "$F2B_CONFIG_DIR/action.d/iptables-multiport.conf"
    printf '[DEFAULT]\nignoreip = 127.0.0.1 192.0.2.1\n[custom-jail]\nenabled = false\n' > "$F2B_CONFIG_DIR/jail.local"
    cp "$F2B_CONFIG_DIR/jail.local" "$TMP/$1/jail-original"
    printf 0 > "$ACTIVE"; printf 0 > "$ENABLED"; : > "$CALLS"
    SS_LISTING="" RELOAD_FAIL=0
    SSH_OUTPUT=$'port 22\nport 2222\nport 22'
    SSH_ERROR=0 SOCKET1=0 SOCKET2=0 LISTEN1='[::]:2200 (Stream)' LISTEN2='0.0.0.0:2223 (Stream)'
    JOURNAL_OK=1 PYTHON_OK=1 NFT_OK=1 IPT_OK=1 MASKED=0 HOST_READY=1
    VALIDATE_FAIL=0 START_FAIL=0 ENABLE_FAIL=0 JAIL_FAIL=0 PORT_OVERRIDE="" PACKAGE_FAIL=0
}
id() { printf '0\n'; }
stat() {
    if [ "$*" = "-c %u $(dirname "$F2B_LOCK_FILE")" ]; then printf '0\n'
    else command stat "$@"; fi
}
ss() { printf '%s\n' "$SS_LISTING"; }
sshd() { [ "$SSH_ERROR" = 0 ] || return 1; printf '%s\n' "$SSH_OUTPUT"; }
mock_python() { [ "$PYTHON_OK" = 1 ]; }
journalctl() { [ "$JOURNAL_OK" = 1 ]; }
nft() { [ "$NFT_OK" = 1 ]; }
iptables() { [ "$IPT_OK" = 1 ]; }
sleep() { :; }
smart_install() {
    printf 'install %s\n' "$*" >> "$CALLS"
    # Model a package post-install starting/enabling the default service.
    printf 1 > "$ACTIVE"; printf 1 > "$ENABLED"
    [ "$PACKAGE_FAIL" = 0 ]
}
systemctl() {
    case "$*" in
        show-environment) [ "$HOST_READY" = 1 ];;
        'is-active --quiet fail2ban') [ "$(cat "$ACTIVE")" = 1 ];;
        'is-active --quiet ssh.socket') [ "$SOCKET1" = 1 ];;
        'is-active --quiet sshd.socket') [ "$SOCKET2" = 1 ];;
        'show ssh.socket --property=Listen --value') printf '%s\n' "$LISTEN1";;
        'show sshd.socket --property=Listen --value') printf '%s\n' "$LISTEN2";;
        'is-enabled fail2ban')
            if [ "$MASKED" = 1 ]; then echo masked; return 1; fi
            if [ "$(cat "$ENABLED")" = 1 ]; then echo enabled; else echo disabled; return 1; fi;;
        'is-enabled --quiet fail2ban') [ "$(cat "$ENABLED")" = 1 ];;
        'restart fail2ban')
            printf 'restart\n' >> "$CALLS"
            if [ "$START_FAIL" = 1 ]; then printf 0 > "$ACTIVE"; return 1; fi
            printf 1 > "$ACTIVE";;
        'enable fail2ban')
            printf 'enable\n' >> "$CALLS"
            [ "$ENABLE_FAIL" = 0 ] || return 1
            printf 1 > "$ENABLED";;
        'disable fail2ban') printf 'disable\n' >> "$CALLS"; printf 0 > "$ENABLED";;
        'stop fail2ban') printf 'stop\n' >> "$CALLS"; printf 0 > "$ACTIVE";;
        *) fail "unexpected systemctl: $*";;
    esac
}
fail2ban-client() {
    case "$*" in
        "-c $F2B_CONFIG_DIR -t") printf 'validate\n' >> "$CALLS"; [ "$VALIDATE_FAIL" = 0 ];;
        'get sshd actions') printf 'The jail sshd has the following actions:\n%s\n' "$F2B_ACTION";;
        'reload --restart sshd') printf 'reload\n' >> "$CALLS"; [ "$RELOAD_FAIL" = 0 ];;
        'status sshd') [ "$(cat "$ACTIVE")" = 1 ] && [ "$JAIL_FAIL" = 0 ];;
        'get sshd action nftables-multiport port'|'get sshd action iptables-multiport port')
            if [ -n "$PORT_OVERRIDE" ]; then echo "$PORT_OVERRIDE"
            else awk '$1=="port" {print $3}' "$MANAGED"; fi;;
        'get sshd journalmatch') grep '^journalmatch' "$MANAGED";;
        'get sshd logpath') grep '^logpath' "$MANAGED";;
        *) fail "unexpected fail2ban-client: $*";;
    esac
}

fixture ports
eq "$(fail2ban_ssh_ports)" 22,2222 'effective SSH config ports'
SOCKET1=1; LISTEN1=$'0.0.0.0:2200 (Stream)\n[::]:2200 (Stream)'
eq "$(fail2ban_ssh_ports)" 2200 'socket listener overrides config'
SOCKET2=1
eq "$(fail2ban_ssh_ports)" 2200,2223 'all active socket listeners'
LISTEN1='/run/unknown (Stream)'
if fail2ban_ssh_ports >/dev/null; then fail 'unrecognized socket accepted'; fi
SOCKET1=0 SOCKET2=0 SSH_OUTPUT='port 65536'
if fail2ban_ssh_ports >/dev/null; then fail 'invalid port accepted'; fi
SSH_ERROR=1
if fail2ban_ssh_ports >/dev/null; then fail 'invalid SSH config accepted'; fi
echo 'PASS: effective SSH ports, socket activation, duplicate and invalid listeners'

fixture runtime
SSH_OUTPUT=$'port 22\nlistenaddress 127.0.0.1:2200\nlistenaddress [::]:3022'
eq "$(fail2ban_ssh_ports)" 2200,3022 'ListenAddress takes precedence over Port'
SSH_ERROR=1
SS_LISTING='LISTEN 0 128 0.0.0.0:4022 0.0.0.0:* users:(("sshd",pid=42,fd=3))
LISTEN 0 128 [::]:4022 [::]:* users:(("sshd",pid=42,fd=4))
LISTEN 0 128 *:2222 *:* users:(("sshd",pid=42,fd=5))
LISTEN 0 128 [::1]:4023 [::]:* users:(("sshd-session",pid=7,fd=3))
LISTEN 0 128 *:443 *:* users:(("nginx",pid=5,fd=3))
ESTAB 0 0 *:22 *:53000 users:(("sshd",pid=42,fd=6))'
eq "$(fail2ban_ssh_ports)" 2222,4022 'live sshd listeners without usable sshd -T'
SOCKET1=1 LISTEN1='[::]:5000 (Stream) 0.0.0.0:02022 (Stream)'
eq "$(fail2ban_ssh_ports)" 2022,5000 'active sockets outrank stale config'
LISTEN1='[::]:2222 (Stream) /tmp/fake:80 (Stream)'
if fail2ban_ssh_ports; then fail 'socket with partial invalid data accepted'; fi
SOCKET1=0 SSH_ERROR=0
SS_LISTING+='
LISTEN 0 128 *:65536 *:* users:(("sshd",pid=42,fd=7))'
if fail2ban_ssh_ports; then fail 'invalid live listener fell back to config'; fi
SS_LISTING=''
for SSH_OUTPUT in '' 'port 0' 'port 9999999' 'port abc' 'listenaddress *:no' $'port 22\nport 0'; do
    if install_fail2ban; then fail 'invalid or unknown ports accepted'; fi
done
[ ! -s "$CALLS" ] || fail 'unknown SSH ports triggered package installation'
echo 'PASS: live IPv4 and IPv6, explicit ListenAddress, socket parsing and fail-closed port checks'

fixture backends
many_ports=$(seq -s, 1 16)
if fail2ban_check_port_count iptables-multiport "$many_ports"; then fail 'iptables port count overflow accepted'; fi
fail2ban_check_port_count nftables-multiport "$many_ports" || fail 'nftables port count limited incorrectly'
fail2ban_select_backend
eq "$F2B_BACKEND:$F2B_LOGPATH" systemd: 'journal without auth.log'
systemd_config=$(fail2ban_render_config 22)
if grep -q '^logpath[[:space:]]*=' <<< "$systemd_config"; then fail 'systemd backend must not emit logpath'; fi
grep -q '^journalmatch = ' <<< "$systemd_config" || fail 'systemd backend must select journal entries'
PYTHON_OK=0; touch "$F2B_AUTH_LOG"
fail2ban_select_backend
eq "$F2B_BACKEND:$F2B_LOGPATH" "polling:$F2B_AUTH_LOG" 'auth log fallback'
polling_config=$(fail2ban_render_config 22)
grep -qx "logpath = $F2B_AUTH_LOG" <<< "$polling_config" || fail 'file backend must keep its logpath'
rm "$F2B_AUTH_LOG"; touch "$F2B_SECURE_LOG"
fail2ban_select_backend
eq "$F2B_BACKEND:$F2B_LOGPATH" "polling:$F2B_SECURE_LOG" 'RPM log fallback'
rm "$F2B_SECURE_LOG"
if fail2ban_select_backend; then fail 'missing logs accepted'; fi
fail2ban_select_action
eq "$F2B_ACTION" nftables-multiport 'nftables preferred'
NFT_OK=0
fail2ban_select_action
eq "$F2B_ACTION" iptables-multiport 'iptables fallback'
IPT_OK=0
if fail2ban_select_action; then fail 'unusable firewall accepted'; fi
echo 'PASS: journal/log file selection and firewall capability checks'

fixture success
install_fail2ban
eq "$(cat "$ACTIVE")$(cat "$ENABLED")" 11 'running and enabled'
cmp "$F2B_CONFIG_DIR/jail.local" "$TMP/success/jail-original"
grep -q '^backend = systemd$' "$MANAGED"
grep -q '^port = 22,2222$' "$MANAGED"
grep -q '_COMM=sshd-session' "$MANAGED"
grep -q '^install fail2ban python3-systemd nftables$' "$CALLS"
eq "$(stat -c %a "$F2B_BACKUP_ROOT")" 700 'private backup root'
cp "$MANAGED" "$TMP/first-config"
install_fail2ban
cmp "$MANAGED" "$TMP/first-config"
echo 'PASS: explicit dependencies, scoped drop-in, active verification and repeat installation'

fixture validation-failure
printf '# Managed by sec-toolbox Fail2ban SSH protection.\n[sshd]\nenabled = false\n' > "$MANAGED"
cp "$MANAGED" "$TMP/previous-config"
printf 1 > "$ACTIVE"; printf 1 > "$ENABLED"
VALIDATE_FAIL=1
if install_fail2ban >/dev/null 2>&1; then fail 'configuration test failure accepted'; fi
cmp "$MANAGED" "$TMP/previous-config"
eq "$(cat "$ACTIVE")$(cat "$ENABLED")" 11 'old service state after validation failure'
eq "$(grep -c '^restart$' "$CALLS")" 1 'only rollback restarts previous daemon'

fixture startup-failure
START_FAIL=1
if install_fail2ban >/dev/null 2>&1; then fail 'startup failure accepted'; fi
[ ! -e "$MANAGED" ] || fail 'failed new drop-in retained'
eq "$(cat "$ACTIVE")$(cat "$ENABLED")" 00 'original disabled/stopped state restored'
cmp "$F2B_CONFIG_DIR/jail.local" "$TMP/startup-failure/jail-original"

fixture enable-failure
printf '# Managed by sec-toolbox Fail2ban SSH protection.\n[sshd]\nenabled = false\n' > "$MANAGED"
printf 1 > "$ACTIVE"
ENABLE_FAIL=1
if install_fail2ban >/dev/null 2>&1; then fail 'enable failure accepted'; fi
cmp "$MANAGED" "$TMP/previous-config"
eq "$(cat "$ACTIVE")$(cat "$ENABLED")" 10 'running but disabled state restored'

fixture runtime-override
PORT_OVERRIDE=22222
if install_fail2ban >/dev/null 2>&1; then fail 'overridden runtime port accepted'; fi
[ ! -e "$MANAGED" ] || fail 'ineffective new drop-in retained'
eq "$(cat "$ACTIVE")$(cat "$ENABLED")" 00 'runtime failure rollback'

fixture package-failure
PACKAGE_FAIL=1
if install_fail2ban >/dev/null 2>&1; then fail 'package failure accepted'; fi
eq "$(cat "$ACTIVE")$(cat "$ENABLED")" 00 'post-install service state rolled back'
echo 'PASS: package/configuration/startup/runtime/enable failures restore config and service state'

fixture gates
mkdir -m 700 "$(dirname "$F2B_LOCK_FILE")"
ln -s "$F2B_CONFIG_DIR/jail.local" "$F2B_LOCK_FILE"
if install_fail2ban >/dev/null 2>&1; then fail 'lock symlink accepted'; fi
cmp "$F2B_CONFIG_DIR/jail.local" "$TMP/gates/jail-original"
[ ! -s "$CALLS" ] || fail 'package installation before lock symlink check'
rm "$F2B_LOCK_FILE"
MASKED=1
if install_fail2ban >/dev/null 2>&1; then fail 'masked service accepted'; fi
[ ! -s "$CALLS" ] || fail 'package installation before masked check'
MASKED=0
printf '# administrator config\n' > "$MANAGED"
if install_fail2ban >/dev/null 2>&1; then fail 'unowned config overwritten'; fi
grep -q '^# administrator config$' "$MANAGED"
[ ! -s "$CALLS" ] || fail 'package installation before ownership check'
rm "$MANAGED"
ln -s "$F2B_CONFIG_DIR/jail.local" "$MANAGED"
if install_fail2ban >/dev/null 2>&1; then fail 'config symlink accepted'; fi
[ ! -s "$CALLS" ] || fail 'package installation before symlink check'
rm "$MANAGED"
HOST_READY=0
if install_fail2ban >/dev/null 2>&1; then fail 'missing systemd accepted'; fi
[ ! -s "$CALLS" ] || fail 'package installation before systemd check'
echo 'PASS: masked service, unowned config, symlink and systemd guards'

fixture sync
install_fail2ban
: > "$CALLS"
sed -i 's/maxretry = 5/maxretry = 3/' "$MANAGED"
SSH_OUTPUT=$'port 2323\nport 2022'
if fail2ban_is_protected; then fail 'stale running jail was marked protected'; fi
fail2ban_sync_ssh_ports
grep -qx 'port = 2022,2323' "$MANAGED"
grep -qx 'maxretry = 3' "$MANAGED"
cmp "$F2B_CONFIG_DIR/jail.local" "$TMP/sync/jail-original"
fail2ban_is_protected || fail 'matching jail rejected'
fail2ban_sync_ssh_ports
eq "$(cat "$CALLS")" $'validate\nreload' 'only reload SSH jail once, without package or service changes'
cp "$MANAGED" "$TMP/pre-sync"
SSH_OUTPUT='port 4242'
VALIDATE_FAIL=1
if fail2ban_sync_ssh_ports; then fail 'failed validation accepted'; fi
cmp "$TMP/pre-sync" "$MANAGED"
VALIDATE_FAIL=0 RELOAD_FAIL=1
if fail2ban_sync_ssh_ports; then fail 'failed reload accepted'; fi
cmp "$TMP/pre-sync" "$MANAGED"
RELOAD_FAIL=0 PORT_OVERRIDE=22
if fail2ban_sync_ssh_ports; then fail 'stale runtime port accepted'; fi
cmp "$TMP/pre-sync" "$MANAGED"
PORT_OVERRIDE=""
: > "$CALLS"; printf 0 > "$ACTIVE"
fail2ban_sync_ssh_ports
eq "$(cat "$CALLS")" validate 'inactive service should remain stopped'
grep -qx 'port = 4242' "$MANAGED"
rm "$MANAGED"
fail2ban_sync_ssh_ports
[ ! -e "$MANAGED" ] || fail 'sync claimed unmanaged jail'
ln -s "$F2B_CONFIG_DIR/jail.local" "$MANAGED"
if fail2ban_sync_ssh_ports; then fail 'sync followed symlink'; fi
cmp "$F2B_CONFIG_DIR/jail.local" "$TMP/sync/jail-original"
echo 'PASS: managed port sync, idempotence, rollback, stopped services and ownership'

(
    fixture policy
    source "$ROOT/ssh-policy.sh"
    SSHD_CONFIG="$TMP/policy/sshd_config" SSHD_DROPIN_DIR="$TMP/policy/sshd_config.d"
    SSHD_DROPIN_FILE="$SSHD_DROPIN_DIR/99-sec-toolbox.conf"
    KEY_PATH="$TMP/policy/id_ed25519" AUTH_KEYS="$TMP/policy/authorized_keys"
    BACKUP_ROOT="$TMP/policy/ssh-backups"
    printf 'Port 22\n' > "$SSHD_CONFIG"
    sshd_effective_config() { awk 'tolower($1)=="port" {print "port",$2}' "$SSHD_CONFIG"; }
    sshd_test() { :; }
    show_status() { :; }
    port_is_in_use() { return 1; }
    STUCK=0
    reload_ssh_safe() {
        local port
        port=$(get_sshd_listen_ports) || return 1
        [ "$STUCK" = 0 ] || return 0
        SS_LISTING="LISTEN 0 128 *:$port *:* users:((\"sshd\",pid=42,fd=3))"
    }
    reload_ssh_safe
    install_fail2ban >/dev/null
    configure_ssh_port <<< $'2222\nCHANGE PORT' >/dev/null
    grep -qx 'port = 2222' "$MANAGED"
    rollback_latest_backup <<< 'ROLLBACK SSH' >/dev/null
    grep -qx 'port = 22' "$MANAGED"
    STUCK=1
    if configure_ssh_port <<< $'2323\nCHANGE PORT' >/dev/null; then fail 'unchanged listener accepted'; fi
    eq "$(get_sshd_listen_ports)" 22 'listener failure rolls back SSH'
    STUCK=0 VALIDATE_FAIL=1
    if configure_ssh_port <<< $'2223\nCHANGE PORT' >/dev/null; then fail 'failed Fail2ban update accepted'; fi
    eq "$(get_sshd_listen_ports)" 22 'Fail2ban failure rolls back SSH'
    eq "$(fail2ban_ss_ports)" 22 'old SSH service reloaded'
    grep -qx 'port = 22' "$MANAGED"
)
echo 'PASS: SSH port change, manual restore, listener timeout and joint rollback'

fixture audit
PORT_OVERRIDE="2222, 22"
if fail2ban_is_protected; then fail 'installed but stopped service marked protected'; fi
printf 1 > "$ACTIVE"; JAIL_FAIL=1
if fail2ban_is_protected; then fail 'missing SSH jail marked protected'; fi
JAIL_FAIL=0
fail2ban_is_protected || fail 'healthy SSH jail not detected'
(
    set +e
    source "$ROOT/system-hardening.sh"
    trap - EXIT
    set -e
    install_fail2ban() { echo routed > "$TMP/hardening-route"; }
    TITLES[1]='Fail2ban SSH 防护'
    apply_fix 1 >/dev/null
    eq "$(cat "$TMP/hardening-route")" routed 'hardening delegates to shared installer'
)
echo 'PASS: audit requires a running SSH jail; hardening routes to shared installer'
bash -n "$ROOT/lib/fail2ban.sh" "$ROOT/system-hardening.sh" "${BASH_SOURCE[0]}"
echo 'All Fail2ban tests passed.'
