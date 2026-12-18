#!/usr/bin/env bash
# Offline service/journal fixtures only; never call host systemctl or journalctl.
set -euo pipefail
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf -- "$TMP"' EXIT
source "$ROOT/local-server.sh"
declare -F ls_services_menu >/dev/null || { echo 'FAIL: service tools are not integrated' >&2; exit 1; }
fail() { echo "FAIL: $*" >&2; exit 1; }
eq() { [ "$1" = "$2" ] || fail "$3: [$1] != [$2]"; }
CALLS="$TMP/calls"
FLAGS="$TMP/flags"
mkdir "$FLAGS"
: > "$CALLS"
UNITS="$TMP/units"
cat > "$UNITS" <<'UNITS'
cron.service enabled enabled
demo.service disabled enabled
ssh.service enabled enabled
friendly.service alias -
NetworkManager.service enabled enabled
containerd.service enabled enabled
demo@.service disabled enabled
demo@instance.service enabled enabled
../escape.service disabled enabled
--user.service disabled enabled
input;touch.service disabled enabled
UNITS
CANONICAL=demo.service
ls_admin_ready() { printf 'ADMIN_READY\n' >> "$CALLS"; [ ! -e "$FLAGS/not-root" ]; }
ls_admin_lock() { printf 'ADMIN_LOCK\n' >> "$CALLS"; [ ! -e "$FLAGS/locked" ]; }
ls_confirm() {
    local answer
    read -rp "$2" answer || return 1
    [ "$answer" = "$1" ]
}
ls_exec() {
    printf '%q ' "$@" >> "$CALLS"; printf '\n' >> "$CALLS"
    case "$1" in
        systemctl)
            case "$2" in
                list-unit-files) [ ! -e "$FLAGS/list-failed" ] || return 1; cat "$UNITS";;
                --failed) printf 'failed.service loaded failed failed Failed fixture\n';;
                show)
                    case "$3" in
                        --property=Id)
                            case "${@: -1}" in
                                friendly.service) printf '%s\n' "$CANONICAL";;
                                *) printf '%s\n' "${@: -1}";;
                            esac;;
                        --property=LoadState) if [ -e "$FLAGS/masked" ]; then echo masked; else echo loaded; fi;;
                        --property=UnitFileState)
                            if [ -e "$FLAGS/enabled" ]; then echo enabled
                            elif [ -e "$FLAGS/static" ]; then echo static
                            else echo disabled; fi;;
                        *) fail "unexpected property read $*";;
                    esac;;
                status) printf 'Fixture status for %s\n' "${@: -1}"; [ ! -e "$FLAGS/inactive" ];;
                restart) [ ! -e "$FLAGS/restart-failed" ];;
                is-active) [ ! -e "$FLAGS/inactive" ];;
                enable)
                    [ ! -e "$FLAGS/enable-failed" ] || return 1
                    [ -e "$FLAGS/unverified" ] || : > "$FLAGS/enabled";;
                is-enabled) if [ -e "$FLAGS/enabled" ]; then echo enabled; else echo disabled; return 1; fi;;
                *) fail "unmocked systemctl operation $*";;
            esac;;
        journalctl) [ ! -e "$FLAGS/journal-failed" ] || return 1; printf 'Fixture journal\n';;
        *) fail "unmocked service command $*";;
    esac
}
no_mutations() {
    if grep -Eq '^systemctl (restart|enable|disable|stop|start|mask|unmask) ' "$CALLS"; then fail "unexpected service mutation: $*"; fi
}
reset_mock() { : > "$CALLS"; rm -f "$FLAGS"/*; CANONICAL=demo.service; }

for unit in cron.service test-name.service name_with_underscore.service name:role.service; do
    ls_service_unit_valid "$unit" || fail "ordinary unit rejected: $unit"
done
for unit in '' .service ../name.service /name.service -name.service name.timer fooxservice nameservice 'demo@one.service' 'name*.service' 'name;touch.service' $'name.service\nssh.service'; do
    if ls_service_unit_valid "$unit"; then fail "unsafe unit accepted: $unit"; fi
done
eq "$(ls_service_units)" $'cron.service
demo.service
ssh.service
friendly.service
NetworkManager.service
containerd.service' 'filtered installed services'
eq "$(ls_service_select <<<2)" demo.service 'numbered service selection'
if ls_service_select <<<'demo.service' >/dev/null 2>&1; then fail 'freeform unit selected'; fi
if ls_service_select <<<'0002' >/dev/null 2>&1; then fail 'leading-zero selection accepted'; fi
if ls_service_select <<<'$(touch /tmp/injection)' >/dev/null 2>&1; then fail 'shell injection selection accepted'; fi
if ls_service_select </dev/null >/dev/null 2>&1; then fail 'EOF selected a service'; fi
: > "$FLAGS/list-failed"
if ls_service_select <<<1 >/dev/null 2>&1; then fail 'failed list operation produced a selectable service'; fi
rm "$FLAGS/list-failed"
echo 'PASS: installed services use validated numbered selection; path, template, injection and EOF rejected'

for unit in ssh.service sshd.service network.service networking.service NetworkManager.service systemd-networkd.service ufw.service fail2ban.service nftables.service firewalld.service docker.service containerd.service remote-fs.service nfs-server.service smb.service systemd-logind.service dbus.service openvpn-client.service tailscaled.service; do
    ls_service_critical "$unit" || fail "critical service not guarded: $unit"
done
if ls_service_critical demo.service; then fail 'ordinary service considered critical'; fi
reset_mock
if ls_service_restart ssh.service <<<'RESTART' >/dev/null 2>&1; then fail 'SSH restart accepted'; fi
no_mutations 'critical direct service'
reset_mock
CANONICAL=ssh.service
if ls_service_restart friendly.service <<<'RESTART' >/dev/null 2>&1; then fail 'SSH alias restart accepted'; fi
no_mutations 'critical alias'
reset_mock
CANONICAL='../../escape.service'
if ls_service_enable friendly.service <<<'ENABLE' >/dev/null 2>&1; then fail 'invalid canonical unit accepted'; fi
no_mutations 'invalid canonical unit'
reset_mock
: > "$FLAGS/masked"
if ls_service_restart demo.service <<<'RESTART' >/dev/null 2>&1; then fail 'masked service restart accepted'; fi
no_mutations 'masked unit'
echo 'PASS: critical services, critical aliases and invalid/masked canonical units cannot be mutated'

reset_mock
ls_service_restart demo.service </dev/null >/dev/null 2>&1
no_mutations 'restart EOF'
ls_service_restart demo.service <<<'restart' >/dev/null 2>&1
no_mutations 'wrong restart token'
ls_service_enable demo.service </dev/null >/dev/null 2>&1
no_mutations 'enable EOF'
ls_service_enable demo.service <<<'CANCEL' >/dev/null 2>&1
no_mutations 'enable cancel'
for flag in not-root locked; do
    reset_mock; : > "$FLAGS/$flag"
    if ls_service_restart demo.service <<<'RESTART' >/dev/null 2>&1; then fail "restart bypassed $flag guard"; fi
    if ls_service_enable demo.service <<<'ENABLE' >/dev/null 2>&1; then fail "enable bypassed $flag guard"; fi
    no_mutations "$flag guard"
done
echo 'PASS: restart/enable require admin readiness, operation lock and exact confirmation; EOF cancels'

reset_mock
ls_service_restart demo.service <<<'RESTART' >/dev/null 2>&1
grep -qx 'systemctl restart -- demo.service ' "$CALLS" || fail 'restart command did not use explicit unit argument'
grep -qx 'systemctl is-active --quiet -- demo.service ' "$CALLS" || fail 'restart running state not verified'
grep -qx 'ADMIN_LOCK' "$CALLS" || fail 'admin lock not acquired'
for stage in restart-failed inactive; do
    reset_mock; : > "$FLAGS/$stage"
    if ls_service_restart demo.service <<<'RESTART' >"$TMP/restart-output" 2>&1; then fail "$stage restart failure reported success"; fi
    grep -q '^journalctl --unit=demo.service --lines=100 --no-pager' "$CALLS" || fail 'failed restart did not show bounded logs'
done
reset_mock
ls_service_enable demo.service <<<'ENABLE' >/dev/null 2>&1
grep -qx 'systemctl enable -- demo.service ' "$CALLS" || fail 'enable command missing explicit unit argument'
grep -qx 'systemctl is-enabled -- demo.service ' "$CALLS" || fail 'persistent enable state not verified'
if grep -Eq '^systemctl (start|restart) ' "$CALLS"; then fail 'enable unexpectedly started/restarted service'; fi
: > "$CALLS"
ls_service_enable demo.service </dev/null >/dev/null 2>&1
no_mutations 'already enabled service'
for stage in static enable-failed unverified; do
    reset_mock; : > "$FLAGS/$stage"
    if ls_service_enable demo.service <<<'ENABLE' >/dev/null 2>&1; then fail "$stage enable failure reported success"; fi
done
echo 'PASS: restart verifies running state and shows bounded failure logs; enable verifies persistent state without starting service'

reset_mock
ls_service_status demo.service >/dev/null
ls_service_logs demo.service >/dev/null
ls_failed_services >/dev/null
grep -qx 'systemctl status --no-pager --full -- demo.service ' "$CALLS" || fail 'status lacks no-pager or explicit unit'
grep -q '^journalctl --unit=demo.service --lines=100 --no-pager' "$CALLS" || fail 'service logs not bounded or pager-free'
ls_logs_menu <<< $'1
2
3
q' >/dev/null
grep -q '^journalctl --boot=0 --priority=warning --lines=150 --no-pager' "$CALLS" || fail 'current warnings journal command missing'
grep -q '^journalctl --boot=-1 --lines=150 --no-pager' "$CALLS" || fail 'previous boot journal command missing'
grep -qx 'journalctl --disk-usage --no-pager ' "$CALLS" || fail 'journal usage command missing'
no_mutations 'read-only status/journal operations'
reset_mock
ls_services_menu </dev/null >/dev/null
ls_service_actions demo.service </dev/null >/dev/null
ls_logs_menu </dev/null >/dev/null
ls_services_menu <<< $'1
q' >/dev/null
ls_services_menu <<< $'2
2
1
2
q
q' >/dev/null
no_mutations 'read-only menus'
: > "$FLAGS/journal-failed"
ls_logs_menu <<< $'1
2
3
q' >"$TMP/failed-log-output" 2>&1
grep -q '日志不可用' "$TMP/failed-log-output" || fail 'missing persistent journal explanation'
echo 'PASS: bounded pager-free diagnostics and menus are read-only, handle EOF and explain unavailable previous boot logs'
echo 'All local server service/journal tests passed.'
