#!/usr/bin/env bash
# Local configuration fixtures and loopback sockets only; no host settings changed.
set -euo pipefail
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d)
listener=''
cleanup() {
    if [ -n "$listener" ]; then
        kill "$listener" 2>/dev/null || true
        wait "$listener" 2>/dev/null || true
    fi
    rm -rf -- "$TMP"
}
trap cleanup EXIT
source "$ROOT/local-server.sh"
fail() { echo "FAIL: $*" >&2; exit 1; }
for host in localhost nas.home lab-server 192.168.1.1 127.0.0.1 ::1 fd00::1 example.com.; do
    ls_port_validate "$host" 443 || fail "valid target rejected: $host"
done
for host in '' https://host 999.2.3.4 0.0.0.0 :: 224.0.0.1 ff02::1 'host/path' '-host' 'bad..host' 'host..' 'a;reboot' '$()' 'fe80::1%eth0'; do
    if ls_port_validate "$host" 443 >/dev/null 2>&1; then fail "invalid target accepted: $host"; fi
done
for port in 0 65536 -1 443/udp abc '22;whoami' ''; do
    if ls_port_validate localhost "$port" >/dev/null 2>&1; then fail "invalid port accepted: $port"; fi
done
ls_confirm APPLY 'fixture' <<<APPLY
if ls_confirm APPLY 'fixture' </dev/null; then fail 'confirmation accepted EOF'; fi
if ls_confirm APPLY 'fixture' <<<apply; then fail 'confirmation accepted wrong token'; fi
echo 'PASS: explicit TCP targets, ports and exact confirmation validation'

# Use the production probe against an ephemeral loopback listener, never the LAN.
python3 - "$TMP/port" <<'PY' &
import socket,sys,pathlib
with socket.socket() as s:
    s.bind(('127.0.0.1',0)); s.listen(); s.settimeout(20)
    pathlib.Path(sys.argv[1]).write_text(str(s.getsockname()[1]))
    conn,addr=s.accept(); conn.close()
PY
listener=$!
listener_deadline=$((SECONDS+15))
while [ ! -s "$TMP/port" ]; do
    kill -0 "$listener" 2>/dev/null || { wait "$listener" || true; fail 'loopback fixture exited before listening'; }
    [ "$SECONDS" -lt "$listener_deadline" ] || break
    sleep 0.05
done
[ -s "$TMP/port" ] || fail 'loopback fixture did not start'
port=$(cat "$TMP/port")
ls_tcp_probe 127.0.0.1 "$port" >"$TMP/probe-result" || fail 'reachable TCP listener rejected'
wait "$listener"
listener=''
grep -q 'TCP连接成功' "$TMP/probe-result" || fail 'missing TCP success output'
if ls_tcp_probe 127.0.0.1 "$port" >"$TMP/probe-result" 2>&1; then fail 'closed TCP port reported success'; fi
echo 'PASS: real TCP probe reaches a loopback listener and rejects a closed port'

# Exercise the backup/lock code against temporary paths with the path guard mocked.
LS_ETC_ROOT="$TMP/etc" LS_STATE_ROOT="$TMP/state"
mkdir -p "$LS_ETC_ROOT" "$LS_STATE_ROOT"
ls_path_secure() {
    local path=$1 kind=${2:-file}
    [[ "$path" == "$TMP"/* && "$path" != *'/../'* ]] || return 1
    while [ "$path" != "$TMP" ]; do [ ! -L "$path" ] || return 1; path=$(dirname -- "$path"); done
    [ "$kind" != file ] || [ -f "$1" ]
}
printf 'old-host\n' >"$LS_ETC_ROOT/hostname"
chmod 640 "$LS_ETC_ROOT/hostname"
backup=$(ls_admin_backup hostname "$LS_ETC_ROOT/hostname" "$LS_ETC_ROOT/absent")
python3 - "$backup" <<'PY'
import json,sys,pathlib,stat
p=pathlib.Path(sys.argv[1]); data=json.loads((p/'metadata.json').read_text())
assert data[0]['mode']==0o640 and data[0]['exists']
assert (p/data[0]['file']).read_text()=='old-host\n'
assert data[1]['exists'] is False
assert stat.S_IMODE(p.stat().st_mode)==0o700
assert stat.S_IMODE((p/'metadata.json').stat().st_mode)==0o600
PY
ln -s hostname "$LS_ETC_ROOT/link"
if ls_admin_backup hostname "$LS_ETC_ROOT/link" >/dev/null 2>&1; then fail 'symlink source backed up'; fi
if ls_admin_backup '../escape' "$LS_ETC_ROOT/hostname" >/dev/null 2>&1; then fail 'unsafe backup label accepted'; fi
(ls_admin_lock) || fail 'available admin lock rejected'
mkdir "$LS_STATE_ROOT/ls-net-pending"
printf '{"status":"pending"}\n' >"$LS_STATE_ROOT/ls-net-pending/state.json"
if (ls_admin_lock) >/dev/null 2>&1; then fail 'admin mutation accepted during pending network change'; fi
printf '{"status":"committed"}\n' >"$LS_STATE_ROOT/ls-net-pending/state.json"
(ls_admin_lock) || fail 'closed network history blocked new settings'
printf '{"status":"unknown"}\n' >"$LS_STATE_ROOT/ls-net-pending/state.json"
if (ls_admin_lock) >/dev/null 2>&1; then fail 'unknown network transaction status allowed admin mutation'; fi
printf '{broken\n' >"$LS_STATE_ROOT/ls-net-pending/state.json"
if (ls_admin_lock) >/dev/null 2>&1; then fail 'unreadable pending state ignored'; fi
echo 'PASS: private configuration backups, absent file metadata and shared admin/network guards'

# Keep the expanded diagnostic report private and verify every section is included.
(
    ls_quick_check() { echo check-fixture; return 2; }
    ls_health() { echo resource-fixture; }
    ls_identity_time_status() { echo identity-time-fixture; }
    ls_status() { echo network-fixture; }
    ls_failed_services() { echo failed-service-fixture; }
    ls_exec() { printf 'diagnostic-command: %s\n' "$*"; }
    ls_report >"$TMP/report-output"
)
python3 - "$LS_STATE_ROOT/reports" <<'PY'
import pathlib, stat, sys
folder=pathlib.Path(sys.argv[1]); reports=list(folder.glob('network-*.txt'))
assert len(reports)==1
report=reports[0]; content=report.read_text()
for section in ('check-fixture','resource-fixture','identity-time-fixture','network-fixture',
                'failed-service-fixture','diagnostic-command: ip neigh',
                'diagnostic-command: ss -lntu'):
    assert section in content, section
assert stat.S_IMODE(report.stat().st_mode)==0o600
assert stat.S_IMODE(folder.stat().st_mode)==0o700
PY
echo 'PASS: private report includes resource, identity/time, network and service diagnostics'

# Verify new top-level menu entries without invoking live system diagnostics.
(
    ls_health() { echo health >>"$TMP/menu-actions"; }
    ls_storage() { echo storage >>"$TMP/menu-actions"; }
    ls_identity_time_menu() { echo identity >>"$TMP/menu-actions"; }
    ls_services_menu() { echo services >>"$TMP/menu-actions"; }
    ls_logs_menu() { echo logs >>"$TMP/menu-actions"; }
    ls_port_menu() { echo port >>"$TMP/menu-actions"; }
    ls_quick_check() { echo check >>"$TMP/menu-actions"; return 1; }
    ls_process_top() { echo top >>"$TMP/menu-actions"; }
    ls_network_rates() { echo rates >>"$TMP/menu-actions"; }
    ls_space_menu() { echo space >>"$TMP/menu-actions"; }
    local_server_main <<< $'8\n9\n10\n11\n12\n13\n14\n15\n16\n17\nq' >/dev/null
)
[ "$(cat "$TMP/menu-actions")" = $'health\nstorage\nidentity\nservices\nlogs\nport\ncheck\ntop\nrates\nspace' ] || fail 'expanded main menu routes incorrectly'
echo 'PASS: expanded local server menu routes all new tools'
echo 'All local server common administration tests passed.'
