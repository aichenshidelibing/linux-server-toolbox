#!/usr/bin/env bash
# Offline tests only: every hostname/time service command is intercepted.
set -euo pipefail
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf -- "$TMP"' EXIT
source "$ROOT/local-server.sh"
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
eq() { [ "$1" = "$2" ] || fail "$3: [$1] != [$2]"; }
hostnamectl() { fail 'hostnamectl bypassed ls_exec'; }
timedatectl() { fail 'timedatectl bypassed ls_exec'; }
systemctl() { fail 'systemctl bypassed ls_exec'; }
MOCK_CLOUD_SERVICE=disabled
fixture() {
    LS_ETC_ROOT="$TMP/$1/etc" LS_STATE_ROOT="$TMP/$1/state"
    LS_CLOUD_CONFIG_ROOT="$LS_ETC_ROOT/cloud"
    LS_CLOUD_RUNTIME_CONFIG="$TMP/$1/run/network-config.json"
    LS_CLOUD_INSTANCE_CONFIG="$TMP/$1/instance/network-config.json"
    FLAGS="$TMP/$1/flags" CALLS="$TMP/$1/calls" MOCK_STATE="$TMP/$1/runtime.json"
    mkdir -p "$LS_ETC_ROOT" "$LS_STATE_ROOT" "$FLAGS"; chmod 700 "$LS_STATE_ROOT"
    : >"$CALLS"
    cat >"$MOCK_STATE" <<'JSON'
{"static":"nas-old","transient":"nas-old","timezone":"UTC","can_ntp":"yes","ntp":"no","synced":"no"}
JSON
    printf 'nas-old\n' >"$LS_ETC_ROOT/hostname"
    cat >"$LS_ETC_ROOT/hosts" <<'HOSTS'
# Administrator entries
127.0.0.1 localhost
127.0.1.1 nas-old nas-alias # Keep this alias/comment
192.168.2.20 printer.home printer
::1 localhost ip6-localhost ip6-loopback
HOSTS
    chmod 640 "$LS_ETC_ROOT/hostname" "$LS_ETC_ROOT/hosts"
}
state_get() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$MOCK_STATE" "$1"; }
state_set() {
    python3 - "$MOCK_STATE" "$1" "$2" <<'PY'
import json,sys
path,key,value=sys.argv[1:]; data=json.load(open(path)); data[key]=value
with open(path,'w') as out: json.dump(data,out)
PY
}
consume() { [ -f "$FLAGS/$1" ] || return 1; rm -- "$FLAGS/$1"; }
ls_path_secure() {
    local p=$1 kind=${2:-file}
    [[ "$p" == "$TMP"/* && "$p" != *$'\n'* ]] || return 1
    while [ "$p" != "$TMP" ]; do
        [ ! -L "$p" ] || return 1
        p=$(dirname -- "$p")
    done
    if [ "$kind" = file ]; then [ -f "$1" ]; else [ -d "$1" ]; fi
}
ls_admin_ready() { [ ! -f "$FLAGS/not-admin" ]; }
ls_admin_lock() { [ ! -f "$FLAGS/locked" ]; }
ls_confirm() { local reply; read -r reply && [ "$reply" = "$1" ]; }
ls_admin_backup() {
    local label=$1 path backup; shift
    printf 'BACKUP %s\n' "$label" >>"$CALLS"
    consume backup && return 1
    backup=$(mktemp -d "$LS_STATE_ROOT/admin-$label-XXXXXXXX") || return 1
    for path in "$@"; do [ ! -e "$path" ] || cp -p -- "$path" "$backup/$(basename -- "$path")"; done
    printf '%s\n' "$backup"
}
ls_exec() {
    printf '%q ' "$@" >>"$CALLS"; printf '\n' >>"$CALLS"
    case "$1" in
        hostnamectl)
            if [ "$#" = 2 ]; then
                case "$2" in
                    --static)
                        if [ "$(state_get static)" = nas-new.home ] && consume host-verify; then printf 'unexpected-name\n'; else state_get static; fi;;
                    --transient) state_get transient;;
                    status) printf 'Mock hostname status\n';;
                    *) fail "unexpected hostname query: $*";;
                esac
            elif [ "$2" = --static ] && [ "$3" = --transient ] && [ "$4" = set-hostname ]; then
                state_set static "$5"; printf '%s\n' "$5" >"$LS_ETC_ROOT/hostname"
                if consume host-set; then return 1; fi
                state_set transient "$5"
            elif [ "$2" = --static ] && [ "$3" = set-hostname ]; then
                consume host-restore && return 1
                state_set static "$4"; printf '%s\n' "$4" >"$LS_ETC_ROOT/hostname"
            elif [ "$2" = --transient ] && [ "$3" = set-hostname ]; then state_set transient "$4"
            else fail "unexpected hostname command: $*"; fi;;
        timedatectl)
            case "$2" in
                show)
                    case "$3" in
                        --property=Timezone) state_get timezone;;
                        --property=CanNTP) state_get can_ntp;;
                        --property=NTP) state_get ntp;;
                        --property=NTPSynchronized) state_get synced;;
                        *) fail "unexpected timedate property: $*";;
                    esac;;
                list-timezones) printf 'Asia/Shanghai\nEurope/Berlin\nUTC\n';;
                set-timezone)
                    if consume zone-fail; then state_set timezone Europe/Berlin; return 1; fi
                    if consume zone-verify; then state_set timezone Europe/Berlin; else state_set timezone "$3"; fi;;
                set-ntp)
                    [ "$3" = true ] || fail 'attempted to disable NTP'
                    consume ntp-fail && return 1
                    if ! consume ntp-no-effect; then state_set ntp yes; fi;;
                status) printf 'Mock clock status\n';;
                *) fail "unexpected timedate command: $*";;
            esac;;
        systemctl)
            case "$2" in
                is-active) [ "$MOCK_CLOUD_SERVICE" = active ];;
                is-enabled) [ "$MOCK_CLOUD_SERVICE" = enabled ];;
                *) fail "unexpected systemctl command: $*";;
            esac;;
        *) fail "unmocked system command: $*";;
    esac
}

eq "$(ls_identity_python validate NAS-NEW.Home)" nas-new.home 'lowercase hostname normalization'
for name in localhost localhost.localdomain 12345 '192.168.1.10' -nas nas- 'nas..home' 'nas/home' 'nas_home' 'nas;reboot' '$()' $'nas\nother'; do
    if ls_identity_python validate "$name" >/dev/null 2>&1; then fail "invalid hostname accepted: $name"; fi
done
if ls_identity_python validate "$(printf '%065d' 0 | tr 0 a)" >/dev/null 2>&1; then fail 'long hostname accepted'; fi

fixture rename
cp "$LS_ETC_ROOT/hosts" "$TMP/hosts-before"
ls_set_hostname NAS-NEW.Home <<<'HOSTNAME' >"$TMP/rename-output" 2>&1
eq "$(state_get static)" nas-new.home 'static rename'
eq "$(state_get transient)" nas-new.home 'transient rename'
eq "$(cat "$LS_ETC_ROOT/hostname")" nas-new.home 'persistent hostname'
eq "$(stat -c %a "$LS_ETC_ROOT/hosts")" 640 'hosts permissions retained'
eq "$(stat -c %a "$LS_ETC_ROOT/hostname")" 640 'hostname permissions retained'
grep -Fq '127.0.1.1' "$LS_ETC_ROOT/hosts" || fail 'loopback host mapping lost'
grep -Fq 'nas-new.home nas-alias # Keep this alias/comment' "$LS_ETC_ROOT/hosts" || fail 'new name/alias/comment missing'
python3 - "$TMP/hosts-before" "$LS_ETC_ROOT/hosts" <<'PY'
import sys
before,after=[open(x).read().splitlines() for x in sys.argv[1:]]
assert [x for x in before if not x.startswith('127.0.1.1')]==[x for x in after if not x.startswith('127.0.1.1')], 'unrelated records changed'
PY
backup=$(find "$LS_STATE_ROOT" -name hostname-state.json -print -quit)
[ -n "$backup" ] || fail 'private hostname recovery state missing'
eq "$(stat -c %a "$backup")" 600 'hostname state private'
echo 'PASS: validated hostnames, private backup, static/transient updates, aliases and unrelated IPv4/IPv6 records'

for stage in host-set host-verify; do
    fixture "hostname-$stage"
    cp "$LS_ETC_ROOT/hostname" "$TMP/original-hostname"; cp "$LS_ETC_ROOT/hosts" "$TMP/original-hosts"
    : >"$FLAGS/$stage"
    if ls_set_hostname nas-new.home <<<'HOSTNAME' >"$TMP/failure-output" 2>&1; then fail "$stage failure accepted"; fi
    eq "$(state_get static)" nas-old "$stage static rollback"
    eq "$(state_get transient)" nas-old "$stage transient rollback"
    cmp "$LS_ETC_ROOT/hostname" "$TMP/original-hostname" || fail 'hostname file not restored'
    cmp "$LS_ETC_ROOT/hosts" "$TMP/original-hosts" || fail 'hosts file not restored'
done
fixture missing-files
rm "$LS_ETC_ROOT/hostname" "$LS_ETC_ROOT/hosts"
: >"$FLAGS/host-verify"
if ls_set_hostname nas-new.home <<<'HOSTNAME' >"$TMP/missing-output" 2>&1; then fail 'missing files failure accepted'; fi
[ ! -e "$LS_ETC_ROOT/hostname" ] && [ ! -e "$LS_ETC_ROOT/hosts" ] || fail 'rollback retained previously absent files'
fixture missing-success
rm "$LS_ETC_ROOT/hosts"
ls_set_hostname nas-new.home <<<'HOSTNAME' >/dev/null 2>&1
eq "$(cat "$LS_ETC_ROOT/hosts")" $'127.0.1.1\tnas-new.home' 'new hosts record'
fixture empty-files
: >"$LS_ETC_ROOT/hostname"; : >"$LS_ETC_ROOT/hosts"
: >"$FLAGS/host-verify"
if ls_set_hostname nas-new.home <<<'HOSTNAME' >/dev/null 2>&1; then fail 'empty file rollback failure accepted'; fi
[ -f "$LS_ETC_ROOT/hosts" ] && [ ! -s "$LS_ETC_ROOT/hosts" ] && [ -f "$LS_ETC_ROOT/hostname" ] && [ ! -s "$LS_ETC_ROOT/hostname" ] || fail 'empty original files not retained'
echo 'PASS: native hostname/verification failures restore runtime and exact original/empty/absent files'

for stage in not-admin locked backup; do
    fixture "guard-$stage"; : >"$FLAGS/$stage"
    if ls_set_hostname nas-new.home <<<'HOSTNAME' >/dev/null 2>&1; then fail "$stage hostname guard accepted"; fi
    eq "$(state_get static)" nas-old "$stage did not alter hostname"
done
fixture cloud
mkdir -p "$LS_ETC_ROOT/cloud"; : >"$LS_ETC_ROOT/cloud/cloud.cfg"; MOCK_CLOUD_SERVICE=enabled
if ls_set_hostname nas-new.home <<<'HOSTNAME' >/dev/null 2>&1; then fail 'cloud-owned hostname accepted'; fi
fixture cloud-inert
mkdir -p "$LS_ETC_ROOT/cloud"; : >"$LS_ETC_ROOT/cloud/cloud.cfg"; MOCK_CLOUD_SERVICE=disabled
ls_set_hostname nas-new.home <<<'HOSTNAME' >/dev/null 2>&1 || fail 'inert cloud-init config blocked hostname update'
fixture cloud-preserved-hostname
mkdir -p "$LS_ETC_ROOT/cloud"; printf 'preserve_hostname: true\n' >"$LS_ETC_ROOT/cloud/cloud.cfg"; MOCK_CLOUD_SERVICE=enabled
ls_set_hostname nas-new.home <<<'HOSTNAME' >/dev/null 2>&1 || fail 'preserve_hostname: true incorrectly blocked hostname update'
fixture cloud-network-owned
mkdir -p "$LS_ETC_ROOT/cloud"; printf 'network:\n  version: 2\n' >"$LS_ETC_ROOT/cloud/cloud.cfg"; MOCK_CLOUD_SERVICE=enabled
ls_cloud_init_network_owned || fail 'active cloud-init network configuration was missed'
fixture cloud-network-disabled
mkdir -p "$LS_ETC_ROOT/cloud"; printf 'network:\n  config: disabled\n' >"$LS_ETC_ROOT/cloud/cloud.cfg"; MOCK_CLOUD_SERVICE=enabled
if ls_cloud_init_network_owned; then fail 'network: config: disabled was treated as owned'; fi
fixture cloud-network-inert
mkdir -p "$LS_ETC_ROOT/cloud"; printf 'network:\n  version: 2\n' >"$LS_ETC_ROOT/cloud/cloud.cfg"; MOCK_CLOUD_SERVICE=disabled
if ls_cloud_init_network_owned; then fail 'inactive cloud-init network config was treated as owned'; fi
fixture cloud-network-runtime
mkdir -p "$LS_ETC_ROOT/cloud" "$(dirname -- "$LS_CLOUD_RUNTIME_CONFIG")"
: >"$LS_ETC_ROOT/cloud/cloud.cfg"; printf '{"version": 2, "ethernets": {}}\n' >"$LS_CLOUD_RUNTIME_CONFIG"; MOCK_CLOUD_SERVICE=active
ls_cloud_init_network_owned || fail 'runtime cloud-init network configuration was missed'
MOCK_CLOUD_SERVICE=disabled
fixture hosts-symlink
mv "$LS_ETC_ROOT/hosts" "$LS_ETC_ROOT/hosts.real"; ln -s hosts.real "$LS_ETC_ROOT/hosts"
if ls_set_hostname nas-new.home <<<'HOSTNAME' >/dev/null 2>&1; then fail 'symlink hosts accepted'; fi
fixture conflicting-hosts
printf '127.0.1.1 another-server\n' >"$LS_ETC_ROOT/hosts"
if ls_set_hostname nas-new.home <<<'HOSTNAME' >/dev/null 2>&1; then fail 'unrelated 127.0.1.1 record accepted'; fi
fixture duplicate-hosts
printf '127.0.1.1 nas-old\n127.0.1.1 nas-old alias\n' >"$LS_ETC_ROOT/hosts"
if ls_set_hostname nas-new.home <<<'HOSTNAME' >/dev/null 2>&1; then fail 'multiple 127.0.1.1 records accepted'; fi
fixture alias-old
printf '127.0.1.1 custom-canonical nas-old keep-alias # alias test\n' >"$LS_ETC_ROOT/hosts"
ls_set_hostname nas-new.home <<<'HOSTNAME' >/dev/null 2>&1
grep -Fq 'custom-canonical nas-new.home keep-alias # alias test' "$LS_ETC_ROOT/hosts" || fail 'exact old alias replacement failed'
fixture destination-conflict
printf '192.168.1.20 nas-new.home\n' >>"$LS_ETC_ROOT/hosts"
if ls_set_hostname nas-new.home <<<'HOSTNAME' >/dev/null 2>&1; then fail 'new name on unrelated address accepted'; fi
fixture destination-conflict-case
printf '192.168.1.20 NAS-NEW.HOME\n' >>"$LS_ETC_ROOT/hosts"
if ls_set_hostname nas-new.home <<<'HOSTNAME' >/dev/null 2>&1; then fail 'uppercase new name on unrelated address accepted'; fi
fixture alias-old-case
printf '127.0.1.1 Custom-Canonical NAS-OLD Keep-Alias # mixed case aliases\n' >"$LS_ETC_ROOT/hosts"
ls_set_hostname nas-new.home <<<'HOSTNAME' >/dev/null 2>&1
grep -Fq 'Custom-Canonical nas-new.home Keep-Alias # mixed case aliases' "$LS_ETC_ROOT/hosts" || fail 'old hostname case matching or unrelated alias preservation failed'
fixture cancel
ls_set_hostname nas-new.home <<<'CANCEL' >/dev/null 2>&1
ls_set_hostname nas-new.home </dev/null >/dev/null 2>&1
eq "$(state_get static)" nas-old 'cancellation/EOF leave hostname unchanged'
if grep -q 'BACKUP' "$CALLS"; then fail 'cancelled hostname operation made backup'; fi
echo 'PASS: admin/lock/backup/cloud-init ownership/symlink/hosts conflict guards and cancellation/EOF'

fixture timezone
ls_set_timezone Asia/Shanghai <<<'TIMEZONE' >/dev/null 2>&1
eq "$(state_get timezone)" Asia/Shanghai 'timezone setting'
ls_set_timezone UTC <<<'CANCEL' >/dev/null 2>&1
ls_set_timezone UTC </dev/null >/dev/null 2>&1
eq "$(state_get timezone)" Asia/Shanghai 'timezone cancellation'
for zone in '../etc/passwd' 'Asia/DoesNotExist' $'UTC\nAsia/Shanghai' '--help'; do
    if ls_set_timezone "$zone" <<<'TIMEZONE' >/dev/null 2>&1; then fail "invalid timezone accepted: $zone"; fi
done
for stage in zone-fail zone-verify; do
    fixture "timezone-$stage"; : >"$FLAGS/$stage"
    if ls_set_timezone Asia/Shanghai <<<'TIMEZONE' >/dev/null 2>&1; then fail "$stage failure accepted"; fi
    eq "$(state_get timezone)" UTC "$stage restores timezone"
done
fixture unknown-original-zone
state_set timezone Missing/Zone
if ls_set_timezone Asia/Shanghai <<<'TIMEZONE' >/dev/null 2>&1; then fail 'unrestorable original timezone accepted'; fi
echo 'PASS: exact system timezone validation, cancellation, native/readback failure rollback'

fixture ntp
ls_enable_ntp <<<'NTP' >"$TMP/ntp-output" 2>&1
eq "$(state_get ntp)" yes 'NTP enable'
grep -q '尚未确认同步' "$TMP/ntp-output" || fail 'enabled NTP falsely reported synchronized'
state_set synced yes
ls_enable_ntp </dev/null >"$TMP/synced-output" 2>&1
grep -q '时间已同步' "$TMP/synced-output" || fail 'synchronized NTP state missing'
eq "$(grep -c 'set-ntp' "$CALLS")" 1 'already enabled NTP idempotence'
for stage in ntp-fail ntp-no-effect; do
    fixture "ntp-$stage"; : >"$FLAGS/$stage"
    if ls_enable_ntp <<<'NTP' >/dev/null 2>&1; then fail "$stage accepted"; fi
done
fixture ntp-unsupported
state_set can_ntp no
if ls_enable_ntp <<<'NTP' >/dev/null 2>&1; then fail 'unsupported NTP accepted'; fi
if grep -q 'set-ntp' "$CALLS"; then fail 'unsupported NTP made changes'; fi
fixture ntp-cancel
ls_enable_ntp <<<'CANCEL' >/dev/null 2>&1
ls_enable_ntp </dev/null >/dev/null 2>&1
eq "$(state_get ntp)" no 'NTP cancellation'
ls_identity_time_status >"$TMP/status"
grep -q 'Mock hostname status' "$TMP/status" && grep -q 'Mock clock status' "$TMP/status" || fail 'identity/clock status missing'
ls_identity_time_menu </dev/null >/dev/null 2>&1
ls_identity_time_menu <<<'1
4
q' >/dev/null 2>&1
echo 'PASS: NTP enable-only policy, unsupported/failure states, pending/synchronized distinction and read-only menu'
fixture interactive
ls_identity_time_menu <<< $'2\nnas-new.home\nHOSTNAME\n3\nAsia/Shanghai\nTIMEZONE\nq' >/dev/null 2>&1
eq "$(state_get static)" nas-new.home 'interactive hostname'
eq "$(state_get timezone)" Asia/Shanghai 'interactive timezone'
echo 'PASS: menu prompts for hostname and timezone before confirmation'
echo 'All hostname/time offline tests passed.'
