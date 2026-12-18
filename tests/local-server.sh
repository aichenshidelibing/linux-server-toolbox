#!/usr/bin/env bash
# Offline fixtures only: do not change host networking, services or packages.
set -euo pipefail
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf -- "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
eq() { [ "$1" = "$2" ] || fail "$3: got [$1], expected [$2]"; }
source "$ROOT/local-server.sh"
ui_info() { :; }; ui_ok() { :; }; ui_warn() { :; }; ui_fail() { :; }

valid() { ls_validate_input "$@" || fail "valid input rejected: $*"; }
invalid() { if ls_validate_input "$@" >/dev/null 2>&1; then fail "invalid input accepted: $*"; fi; }
valid static 192.168.50.20/24 192.168.50.1 '10.10.0.53 1.1.1.1 fd00::53' manual
valid static 10.23.1.4/24 '' '' keep
valid static 10.23.1.4/32 '' '192.168.1.53' manual
valid dhcp '' '' '' auto
valid dhcp '' '' '' keep
valid dhcp '' '' '10.10.0.53 2606:4700:4700::1111' manual
valid dns '' '' '10.10.0.53 fd00::53' manual
for cidr in 192.168.50.20 192.168.50.20/33 192.168.50.0/24 192.168.50.255/24 999.2.3.4/24 2001:db8::10/64; do
    invalid static "$cidr" 192.168.50.1 '' keep
done
invalid static 192.168.50.20/24 192.168.60.1 '' keep
invalid static 192.168.50.20/24 192.168.50.20 '' keep
invalid static 192.168.50.20/24 192.168.50.255 '' keep
invalid static 192.168.50.20/24 '' '' manual
invalid static 192.168.50.20/24 '' '' auto
invalid dhcp 192.168.50.20/24 '' '' auto
invalid dns '' '' '' manual
invalid dns '' '' '1.1.1.1' keep
invalid dns '' '' '1.1.1.1' auto
invalid dns '' '' 'resolver.example.com' manual
invalid dns '' '' '1.1.1.1,8.8.8.8' manual
invalid dns '' '' '0.0.0.0' manual
invalid dns '' '' '224.0.0.1' manual
invalid dns '' '' '::' manual
invalid dns '' '' 'ff02::1' manual
invalid unknown '' '' '' keep
invalid dns '' '' '1.1.1.1' '"; touch injected; #'
invalid static $'192.168.50.20/24\npost-up touch /tmp/injected' '' '' keep
invalid dns '' '' '$(touch /tmp/local-server-injected)' manual
echo 'PASS: IPv4 CIDR, optional same-subnet gateway, private/IPv6 DNS and injection validation'

fixture() {
    LS_ETC_ROOT="$TMP/$1/etc" LS_SYS_ROOT="$TMP/$1/sys" LS_STATE_ROOT="$TMP/$1/state"
    CALLS="$TMP/$1/calls"
    mkdir -p "$LS_ETC_ROOT/netplan" "$LS_ETC_ROOT/network/interfaces.d" "$LS_ETC_ROOT/NetworkManager/system-connections" "$LS_SYS_ROOT/class/net/eth0"
    printf '1\n' > "$LS_SYS_ROOT/class/net/eth0/type"
    printf 'up\n' > "$LS_SYS_ROOT/class/net/eth0/operstate"
    : > "$CALLS"
}
netplan_fixture() {
    cat > "$LS_ETC_ROOT/netplan/server.yaml" <<'YAML'
network:
  version: 2
  renderer: networkd
  ethernets:
    eth0:
      dhcp4: false
      dhcp6: true
      accept-ra: true
      mtu: 1450
      addresses: [192.168.50.10/24, '2001:db8:1::10/64']
      routes:
        - to: default
          via: 192.168.50.1
        - to: '::/0'
          via: '2001:db8:1::1'
      nameservers:
        addresses: [192.168.50.53, '2001:db8:1::53']
        search: [corp.example]
    eth1:
      dhcp4: true
      optional: true
      mtu: 9000
YAML
    cp "$LS_ETC_ROOT/netplan/server.yaml" "$TMP/netplan-before"
}
check_netplan() {
    python3 - "$1" "$LS_ETC_ROOT/netplan/server.yaml" "$2" <<'PY'
import ipaddress,json,sys,yaml
plan=json.load(open(sys.argv[1])); path=sys.argv[2]; mode=sys.argv[3]
source=yaml.safe_load(open(path)); files={f['path']:f['content'] for f in plan['files']}
assert path in files, 'missing selected config file'
new=yaml.safe_load(files[path]); old=source['network']['ethernets']['eth0']; target=new['network']['ethernets']['eth0']
assert new['network']['ethernets']['eth1']==source['network']['ethernets']['eth1'], 'unrelated interface changed'
for key in ['dhcp6','accept-ra','mtu']:
    assert target[key]==old[key], 'unrelated key changed: '+key
assert '2001:db8:1::10/64' in target.get('addresses',[]), 'IPv6 static address lost'
assert any(r.get('via')=='2001:db8:1::1' for r in target.get('routes',[])), 'IPv6 route lost'
assert target.get('nameservers',{}).get('search')==['corp.example'], 'DNS search domain lost'
if mode=='static':
    assert target['dhcp4'] is False
    assert [x for x in target['addresses'] if ipaddress.ip_interface(x).version==4]==['192.168.50.20/24']
    assert target['nameservers']==old['nameservers'], 'DNS keep modified resolver'
    assert any(r.get('via')=='192.168.50.254' for r in target.get('routes',[])), 'new IPv4 route missing'
elif mode=='dns':
    for key in ['dhcp4','addresses','routes']:
        assert target[key]==old[key], 'DNS-only edited '+key
    assert target['nameservers']['addresses']==['10.20.0.53','fd00::53']
elif mode=='dhcp':
    assert target['dhcp4'] is True
    assert all(ipaddress.ip_interface(x).version==6 for x in target.get('addresses',[])), 'old IPv4 address retained'
    assert all(ipaddress.ip_address(r['via']).version==6 for r in target.get('routes',[]) if 'via' in r), 'old IPv4 gateway retained'
else: raise AssertionError(mode)
PY
}
fixture netplan
netplan_fixture
ls_plan_netplan eth0 static 192.168.50.20/24 192.168.50.254 '' keep "$TMP/netplan-static.json"
check_netplan "$TMP/netplan-static.json" static
ls_plan_netplan eth0 dns '' '' '10.20.0.53 fd00::53' manual "$TMP/netplan-dns.json"
check_netplan "$TMP/netplan-dns.json" dns
ls_plan_netplan eth0 dhcp '' '' '' auto "$TMP/netplan-dhcp.json"
check_netplan "$TMP/netplan-dhcp.json" dhcp
cmp "$LS_ETC_ROOT/netplan/server.yaml" "$TMP/netplan-before" || fail 'planner mutated live fixture'
printf 'network:\n  version: 2\n  ethernets:\n    eth0:\n      mtu: 1400\n' > "$LS_ETC_ROOT/netplan/override.yaml"
if ls_plan_netplan eth0 static 192.168.50.20/24 '' '' keep "$TMP/ambiguous-plan.json" >/dev/null 2>&1; then fail 'split netplan interface accepted'; fi
rm "$LS_ETC_ROOT/netplan/override.yaml"
ln -s server.yaml "$LS_ETC_ROOT/netplan/link.yaml"
if ls_plan_netplan eth0 static 192.168.50.20/24 '' '' keep "$TMP/symlink-plan.json" >/dev/null 2>&1; then fail 'symlink netplan config accepted'; fi
echo 'PASS: netplan preserves IPv6/other interfaces, DNS-only/DHCP/static rendering and ambiguous ownership guards'

ifupdown_fixture() {
    cat > "$LS_ETC_ROOT/network/interfaces" <<'CONFIG'
# Administrator interface configuration
auto lo
iface lo inet loopback

auto eth0
iface eth0 inet static
    address 192.168.50.10/24
    gateway 192.168.50.1
    mtu 1450
    dns-nameservers 192.168.50.53 2001:db8:1::53

iface eth0 inet6 static
    address 2001:db8:1::10/64
    gateway 2001:db8:1::1

allow-hotplug eth1
iface eth1 inet dhcp
CONFIG
    cp "$LS_ETC_ROOT/network/interfaces" "$TMP/interfaces-before"
}
check_ifupdown() {
    python3 - "$1" "$LS_ETC_ROOT/network/interfaces" "$2" <<'PY'
import json,re,sys
plan=json.load(open(sys.argv[1])); path=sys.argv[2]; mode=sys.argv[3]
files={x['path']:x['content'] for x in plan['files']}; text=files[path]
def stanza(data,iface,family):
    match=re.search(r'(?m)^iface '+iface+' '+family+r' (\S+)\s*\n((?:[ \t]+[^\n]*\n|\n)*)',data)
    assert match, ('missing stanza',iface,family)
    return match.group(0), match.group(1), match.group(2)
original=open(path).read()
for iface,family in [('lo','inet'),('eth0','inet6'),('eth1','inet')]:
    assert stanza(text,iface,family)==stanza(original,iface,family), ('unrelated stanza changed',iface,family)
full,method,body=stanza(text,'eth0','inet')
assert 'mtu 1450' in body, 'MTU lost'
if mode=='static':
    assert method=='static'
    assert '192.168.50.20/24' in body
    assert 'gateway 192.168.50.254' in body
    assert 'dns-nameservers 192.168.50.53 2001:db8:1::53' in body
elif mode=='dns':
    assert method=='static'
    assert 'address 192.168.50.10/24' in body
    assert 'gateway 192.168.50.1' in body
    assert 'dns-nameservers 10.20.0.53 fd00::53' in body
elif mode=='dhcp':
    assert method=='dhcp'
    assert not re.search(r'^\s*(?:address|netmask|gateway)\s',body,re.M), 'static IPv4 retained in DHCP stanza'
else: raise AssertionError(mode)
PY
}
fixture no-newline
mkdir -p "$LS_ETC_ROOT/network"
printf 'iface eth0 inet dhcp\n    mtu 1500' > "$LS_ETC_ROOT/network/interfaces"
ls_plan_ifupdown eth0 static 10.0.0.2/24 '' '' keep "$TMP/ifupdown-eof.json"
python3 -c 'import sys,json; assert "mtu 1500\n    address 10.0.0.2/24\n" in json.load(open(sys.argv[1]))["files"][0]["content"]' "$TMP/ifupdown-eof.json"
if ls_validate_input dns '' '' '2001:db8::1%eth0' manual 2>/dev/null; then fail 'DNS scope accepted'; fi
echo 'PASS: unterminated interface configuration and scoped DNS inputs'

fixture ifupdown
ifupdown_fixture
ls_plan_ifupdown eth0 static 192.168.50.20/24 192.168.50.254 '' keep "$TMP/ifupdown-static.json"
check_ifupdown "$TMP/ifupdown-static.json" static
ls_plan_ifupdown eth0 dhcp '' '' '' auto "$TMP/ifupdown-dhcp.json"
check_ifupdown "$TMP/ifupdown-dhcp.json" dhcp
if ls_plan_ifupdown eth0 dns '' '' '10.20.0.53 fd00::53' manual "$TMP/ifupdown-no-hook.json" >/dev/null 2>&1; then fail 'DNS change without ifupdown resolver hook accepted'; fi
mkdir -p "$LS_ETC_ROOT/network/if-up.d"
printf '#!/bin/sh\nexit 0\n' > "$LS_ETC_ROOT/network/if-up.d/000resolvconf"
chmod 755 "$LS_ETC_ROOT/network/if-up.d/000resolvconf"
resolvconf() { :; }
ls_plan_ifupdown eth0 dns '' '' '10.20.0.53 fd00::53' manual "$TMP/ifupdown-dns.json"
check_ifupdown "$TMP/ifupdown-dns.json" dns
cmp "$LS_ETC_ROOT/network/interfaces" "$TMP/interfaces-before" || fail 'ifupdown planner mutated fixture'
printf '\niface eth0 inet dhcp\n' >> "$LS_ETC_ROOT/network/interfaces"
if ls_plan_ifupdown eth0 dhcp '' '' '' auto "$TMP/ifupdown-conflict.json" >/dev/null 2>&1; then fail 'duplicate IPv4 stanza accepted'; fi
echo 'PASS: ifupdown preserves other stanzas/IPv6, DNS-only/DHCP/static planning and resolver-hook guard'

# Commands used for service/network ownership detection are always intercepted.
netplan() { fail 'netplan bypassed ls_exec'; }
ifup() { fail 'ifup bypassed ls_exec'; }
ifdown() { fail 'ifdown bypassed ls_exec'; }
nmcli() { fail 'nmcli bypassed ls_exec'; }
MOCK_UUID=11111111-2222-4333-8444-555555555555
MOCK_NM_ACTIVE=0 MOCK_NM_NAME=netplan-eth0 MOCK_LINK_KIND='' MOCK_NETWORKD_ACTIVE=0 MOCK_NETWORK_FILE=''
nm_fixture() {
    NM_STATE="$LS_ETC_ROOT/nm-state.json"
    cat > "$NM_STATE" <<'JSON'
{"ipv4.method":"manual","ipv4.addresses":"192.168.50.10/24","ipv4.gateway":"192.168.50.1","ipv4.dns":"192.168.50.53","ipv4.ignore-auto-dns":"no","ipv6.dns":"2001:db8:1::53","ipv6.ignore-auto-dns":"no","ipv6.method":"auto","ipv6.addresses":"2001:db8:1::10/64","connection.id":"ordinary-profile","802-3-ethernet.mtu":"1450"}
JSON
}
nm_get() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$NM_STATE" "$1"; }
ls_exec() {
    printf '%q ' "$@" >> "$CALLS"; printf '\n' >> "$CALLS"
    case "$1" in
        ip)
            if [ "$2" = -d ]; then
                if [ -n "$MOCK_LINK_KIND" ]; then printf '[{"linkinfo":{"info_kind":"%s"}}]\n' "$MOCK_LINK_KIND"; else printf '[{"ifname":"eth0"}]\n'; fi
            else fail "unexpected mocked ip call: $*"; fi ;;
        systemctl)
            if [ "$2" = is-active ]; then
                case "${@: -1}" in NetworkManager) [ "$MOCK_NM_ACTIVE" = 1 ];; systemd-networkd) [ "$MOCK_NETWORKD_ACTIVE" = 1 ];; systemd-resolved) return 1;; *) return 0;; esac
            else return 0; fi ;;
        env)
            if [ "$2" = LC_ALL=C ] && [ "$3" = networkctl ]; then
                if [ -n "$MOCK_NETWORK_FILE" ]; then printf 'Network File: %s\n' "$MOCK_NETWORK_FILE"; else printf 'State: routable (unmanaged)\n'; fi
            else fail "unexpected mocked env call: $*"; fi ;;
        nmcli)
            if [ "$2" = -g ] && [ "$3" = GENERAL.CON-UUID ]; then
                [ "$MOCK_NM_ACTIVE" = 1 ] || return 1
                printf '%s\n' "$MOCK_UUID"
            elif [ "$2" = -g ] && [ "$3" = connection.id ]; then printf '%s\n' "$MOCK_NM_NAME"
            elif [ "$2" = --escape ] && [ "$3" = no ] && [ "$4" = -g ]; then nm_get "$5"
            elif [ "$2" = --wait ] && [ "$4" = connection ] && [ "$5" = modify ]; then
                python3 - "$NM_STATE" "${@:8}" <<'PY'
import json,sys
path=sys.argv[1]; args=sys.argv[2:]; data=json.load(open(path))
assert len(args)%2==0
for key,value in zip(args[::2],args[1::2]):
    assert key in ('ipv4.method','ipv4.addresses','ipv4.gateway','ipv4.dns','ipv4.ignore-auto-dns','ipv6.dns','ipv6.ignore-auto-dns'), key
    data[key]=value
with open(path,'w') as f: json.dump(data,f)
PY
            elif [ "$2" = --wait ] && [ "$4" = connection ] && [ "$5" = up ]; then return 0
            else fail "unexpected mocked nmcli call: $*"; fi ;;
        *) fail "unmocked service/network command: $*" ;;
    esac
}

fixture nm
nm_fixture
MOCK_NM_ACTIVE=1
ls_plan_nm eth0 static 192.168.50.20/24 '' '' keep "$TMP/nm-static.json"
ls_plan_nm eth0 dns '' '' '10.20.0.53 fd00::53' manual "$TMP/nm-dns.json"
ls_plan_nm eth0 dhcp '' '' '' auto "$TMP/nm-dhcp.json"
python3 - "$TMP/nm-static.json" "$TMP/nm-dns.json" "$TMP/nm-dhcp.json" <<'PY'
import json,sys
static,dns,dhcp=[json.load(open(p)) for p in sys.argv[1:]]
s=static['nm']; d=dns['nm']; h=dhcp['nm']
assert s['after']['ipv4.method']=='manual' and s['after']['ipv4.addresses']=='192.168.50.20/24'
assert s['after']['ipv4.gateway']==''
for key in ('ipv4.dns','ipv6.dns','ipv4.ignore-auto-dns','ipv6.ignore-auto-dns'):
    assert s['before'][key]==s['after'][key], key
for key in ('ipv4.method','ipv4.addresses','ipv4.gateway'):
    assert d['before'][key]==d['after'][key], key
assert d['after']['ipv4.dns']=='10.20.0.53'
assert d['after']['ipv6.dns']=='fd00::53'
assert d['after']['ipv4.ignore-auto-dns']==d['after']['ipv6.ignore-auto-dns']=='yes'
assert h['after']['ipv4.method']=='auto'
for key in ('ipv4.addresses','ipv4.gateway','ipv4.dns','ipv6.dns'): assert h['after'][key]==''
assert h['after']['ipv4.ignore-auto-dns']==h['after']['ipv6.ignore-auto-dns']=='no'
PY
ls_nm_unchanged "$TMP/nm-dns.json" || fail 'unchanged NM snapshot rejected'
ls_reload_plan "$TMP/nm-dns.json" after
eq "$(nm_get ipv4.addresses)" 192.168.50.10/24 'DNS-only NM address'
eq "$(nm_get ipv6.addresses)" 2001:db8:1::10/64 'NM IPv6 address retained'
eq "$(nm_get ipv6.method)" auto 'NM IPv6 method retained'
eq "$(nm_get ipv6.dns)" fd00::53 'NM IPv6 DNS property'
if ls_nm_unchanged "$TMP/nm-dns.json" >/dev/null 2>&1; then fail 'changed NM snapshot accepted'; fi
ls_reload_plan "$TMP/nm-dns.json" before
eq "$(nm_get ipv6.dns)" 2001:db8:1::53 'NM IPv6 DNS rollback'
echo 'PASS: NM family-specific DNS, IPv6 preservation, DHCP/static/DNS-only and preview-change rejection'

fixture ownership
nm_fixture
MOCK_NM_ACTIVE=0
netplan_fixture
eq "$(ls_detect_manager eth0)" netplan 'netplan ownership'
ifupdown_fixture
if ls_detect_manager eth0 >/dev/null 2>&1; then fail 'netplan/ifupdown overlap accepted'; fi
rm "$LS_ETC_ROOT/netplan/server.yaml"
eq "$(ls_detect_manager eth0)" ifupdown 'ifupdown ownership'
MOCK_NM_ACTIVE=1
if ls_detect_manager eth0 >/dev/null 2>&1; then fail 'NM/ifupdown overlap accepted'; fi
rm "$LS_ETC_ROOT/network/interfaces"
eq "$(ls_detect_manager eth0)" networkmanager 'NM ownership'
MOCK_NM_ACTIVE=0
if ls_detect_manager eth0 >/dev/null 2>&1; then fail 'unknown/native networkd ownership accepted'; fi
netplan_fixture
MOCK_NM_ACTIVE=1 MOCK_NM_NAME=netplan-eth0
eq "$(ls_detect_manager eth0)" netplan 'netplan-generated NM ownership'
MOCK_NM_NAME=ordinary-profile
if ls_detect_manager eth0 >/dev/null 2>&1; then fail 'manual NM/netplan overlap accepted'; fi
MOCK_NM_ACTIVE=0 MOCK_LINK_KIND=bridge
if ls_detect_manager eth0 >/dev/null 2>&1; then fail 'bridge interface accepted'; fi
MOCK_LINK_KIND=''
mkdir "$LS_SYS_ROOT/class/net/eth0/wireless"
if ls_detect_manager eth0 >/dev/null 2>&1; then fail 'wireless interface accepted'; fi
rmdir "$LS_SYS_ROOT/class/net/eth0/wireless"
if ls_detect_manager 'eth0;reboot' >/dev/null 2>&1; then fail 'injected interface accepted'; fi
MOCK_NETWORKD_ACTIVE=1 MOCK_NETWORK_FILE=/etc/systemd/network/20-native.network
if ls_detect_manager eth0 >/dev/null 2>&1; then fail 'native networkd accepted'; fi
MOCK_NETWORK_FILE=/run/systemd/network/10-netplan-eth0.network
eq "$(ls_detect_manager eth0)" netplan 'generated networkd netplan ownership'
MOCK_NETWORK_FILE=''
eq "$(ls_detect_manager eth0)" netplan 'unmanaged networkd does not conflict'
MOCK_NETWORKD_ACTIVE=0
echo 'PASS: manager detection, overlapping owners and complex interface rejection'

# Keep production parsers; inject failures only around mockable operations.
eval "$(declare -f ls_python | sed '1s/^ls_python /ls_python_original /')"
eval "$(declare -f ls_verify_plan | sed '1s/^ls_verify_plan /ls_verify_plan_original /')"
eval "$(declare -f ls_dns_ready | sed '1s/^ls_dns_ready /ls_dns_ready_original /')"
eval "$(declare -f ls_nm_unchanged | sed '1s/^ls_nm_unchanged /ls_nm_unchanged_original /')"
eval "$(declare -f ls_detect_manager | sed '1s/^ls_detect_manager /ls_detect_manager_original /')"
ls_detect_manager() { printf '%s\n' "$MOCK_MANAGER"; }
MOCK_MANAGER=ifupdown
if ls_plan_context_ready "$TMP/netplan-static.json" >/dev/null 2>&1; then fail 'changed manager accepted by plan context guard'; fi
MOCK_MANAGER=netplan
ls_plan_context_ready "$TMP/netplan-static.json" || fail 'same manager rejected by plan context guard'
if ls_path_secure "$TMP" directory; then fail '/tmp ancestry accepted for root backups'; fi
eval "$(declare -f ls_path_secure | sed '1s/^ls_path_secure /ls_path_secure_original /')"
ls_require_write() { return 0; }
ls_path_secure() {
    local p=$1 kind=${2:-file}
    [[ "$p" == "$TMP"/* && "$p" != *$'\n'* ]] || return 1
    while [ "$p" != "$TMP" ]; do
        [ ! -L "$p" ] || return 1
        p=$(dirname -- "$p")
    done
    if [ "$kind" = file ]; then [ -f "$1" ]; else [ ! -e "$1" ] || [ -d "$1" ]; fi
}
consume_failure() {
    [ -e "$MOCK_FLAGS/$1" ] || return 1
    rm "$MOCK_FLAGS/$1"
}
ls_python() {
    if [ "$1" = write ]; then
        printf 'WRITE %s\n' "$3" >> "$CALLS"
        [ -f "$MOCK_FLAGS/armed" ] || fail 'configuration written before rollback timer was armed'
        if [ "$3" = content ] && consume_failure write; then return 1; fi
    fi
    ls_python_original "$@"
}
ls_verify_plan() {
    printf 'VERIFY\n' >> "$CALLS"
    ! consume_failure verify
}
ls_dns_ready() { printf 'DNS_READY\n' >> "$CALLS"; ! consume_failure dns-ready; }
ls_nm_unchanged() { printf 'NM_UNCHANGED\n' >> "$CALLS"; ! consume_failure nm-changed; }
ls_exec() {
    printf '%q ' "$@" >> "$CALLS"; printf '\n' >> "$CALLS"
    case "$1" in
        systemd-run)
            consume_failure arm && return 1
            local dir="${!#}"
            cmp "$ARM_FILE" "$ARM_ORIGINAL" || fail 'configuration modified before independent timer creation'
            if (exec 8>&- 9>&-; flock -n "$dir/lock" -c true); then fail 'transaction lock not held while timer is armed'; fi
            printf 'ARM\n' >> "$CALLS"
            : > "$MOCK_FLAGS/armed"
            if [ -e "$MOCK_FLAGS/race" ]; then
                (exec 8>&- 9>&-; ls_rollback_transaction "$dir"; : > "$MOCK_FLAGS/race-done") >"$MOCK_FLAGS/race-log" 2>&1 &
            fi ;;
        systemctl)
            if [ "$2" = is-active ]; then consume_failure timer-inactive && return 1; fi
            return 0 ;;
        netplan)
            case "$2" in generate) consume_failure generate && return 1;; apply) consume_failure reload && return 1; [ ! -e "$MOCK_FLAGS/reload-always" ] || return 1;; *) fail "unexpected netplan call $*";; esac
            return 0 ;;
        *) fail "unmocked transaction service/network command: $*" ;;
    esac
}

# Address validation must tolerate DHCP taking longer than the former eight
# second window, and it must stop at the transaction's shared deadline.
fixture verify-address-retry
netplan_fixture
ls_plan_netplan eth0 dhcp '' '' '' auto "$TMP/verify-dhcp-retry.json"
(
    ADDRESS_ROUNDS=0; VERIFY_SLEEPS=0
    ls_exec() {
        [ "$1" = ip ] || fail "unexpected address verification command: $*"
        case "$4" in
            address)
                ADDRESS_ROUNDS=$((ADDRESS_ROUNDS+1))
                if [ "$ADDRESS_ROUNDS" -lt 9 ]; then printf '[]\n'; else
                    printf '[{"addr_info":[{"family":"inet","local":"192.168.50.20","prefixlen":24,"scope":"global"}]}]\n'
                fi ;;
            route)
                if [ "$ADDRESS_ROUNDS" -lt 9 ]; then printf '[]\n'; else
                    printf '[{"dst":"default","gateway":"192.168.50.254"}]\n'
                fi ;;
            *) fail "unexpected mocked ip subcommand: $*" ;;
        esac
    }
    sleep() { VERIFY_SLEEPS=$((VERIFY_SLEEPS+1)); SECONDS=$((SECONDS+1)); }
    LS_COMMAND_DEADLINE=$((SECONDS+30))
    ls_verify_plan_original "$TMP/verify-dhcp-retry.json" || fail 'slow DHCP address verification rolled back early'
    [ "$ADDRESS_ROUNDS" -eq 9 ] || fail 'verification did not wait for the ninth address check'
    [ "$VERIFY_SLEEPS" -eq 8 ] || fail 'verification retry interval changed unexpectedly'
)
(
    ADDRESS_ROUNDS=0; VERIFY_SLEEPS=0
    ls_exec() {
        if [ "$4" = address ]; then
            ADDRESS_ROUNDS=$((ADDRESS_ROUNDS+1)); printf '[]\n'
        else
            SECONDS=$LS_COMMAND_DEADLINE; printf '[]\n'
        fi
    }
    sleep() { VERIFY_SLEEPS=$((VERIFY_SLEEPS+1)); SECONDS=$((SECONDS+1)); }
    LS_COMMAND_DEADLINE=$((SECONDS+10))
    if ls_verify_plan_original "$TMP/verify-dhcp-retry.json" >/dev/null 2>&1; then fail 'expired address verification accepted'; fi
    [ "$VERIFY_SLEEPS" -eq 0 ] && [ "$ADDRESS_ROUNDS" -eq 1 ] || fail 'address verification exceeded its shared transaction deadline'
)
echo 'PASS: delayed address acquisition and transaction-bounded verification retries'

transaction_fixture() {
    fixture "txn-$1"
    netplan_fixture
    MOCK_FLAGS="$TMP/txn-$1/flags"; mkdir "$MOCK_FLAGS"
    ARM_FILE="$LS_ETC_ROOT/netplan/server.yaml"
    ARM_ORIGINAL="$TMP/txn-$1/original"; cp "$ARM_FILE" "$ARM_ORIGINAL"
    chmod 640 "$ARM_FILE"
    PLAN="$TMP/txn-$1/plan.json"
    ls_plan_netplan eth0 static 192.168.50.20/24 192.168.50.254 '' keep "$PLAN"
}
txn_dir() { printf '%s\n' "$LS_STATE_ROOT"/ls-net-*; }
txn_status() { ls_python get "$1/state.json" status; }
assert_original() { cmp "$ARM_FILE" "$ARM_ORIGINAL" || fail 'original network configuration was not restored'; }
assert_new() { if cmp -s "$ARM_FILE" "$ARM_ORIGINAL"; then fail 'new network configuration was not written'; fi; }
assert_no_transaction() { [ ! -d "$LS_STATE_ROOT" ] || [ -z "$(find "$LS_STATE_ROOT" -maxdepth 1 -name 'ls-net-*' -print -quit)" ] || fail 'cancelled input created a transaction'; }

transaction_fixture keep
dir=$(ls_start_transaction "$PLAN") || fail 'valid transaction failed'
eq "$(txn_status "$dir")" pending 'new transaction status'
assert_new
eq "$(stat -c %a "$ARM_FILE")" 640 'preserved network file permissions'
eq "$(stat -c %a "$dir")" 700 'private backup directory'
eq "$(stat -c %a "$dir/engine.sh")" 700 'private independent worker'
cmp "$dir/engine.sh" "$ROOT/local-server.sh" || fail 'independent worker is not a fixed script copy'
grep -q -- '--on-active=180s' "$CALLS" || fail 'independent rollback timer missing timeout'
grep -q -- '--internal-rollback' "$CALLS" || fail 'independent rollback worker missing'
ls_keep_transaction "$dir"
eq "$(txn_status "$dir")" committed 'KEEP confirmation status'
ls_rollback_transaction "$dir"
assert_new
if ls_keep_transaction "$dir" >/dev/null 2>&1; then fail 'ended transaction confirmed twice'; fi

transaction_fixture rollback
dir=$(ls_start_transaction "$PLAN")
ls_rollback_transaction "$dir"
eq "$(txn_status "$dir")" rolled-back 'timer rollback status'
assert_original
if ls_keep_transaction "$dir" >/dev/null 2>&1; then fail 'KEEP accepted after timeout rollback'; fi

for stage in arm timer-inactive write generate reload verify; do
    transaction_fixture "failure-$stage"
    : > "$MOCK_FLAGS/$stage"
    if ls_start_transaction "$PLAN" >"$TMP/failed-stdout" 2>"$TMP/failed-stderr"; then fail "$stage failure accepted"; fi
    dir=$(txn_dir)
    case "$stage" in arm|timer-inactive) expected=not-applied;; *) expected=rolled-back;; esac
    eq "$(txn_status "$dir")" "$expected" "$stage failure status"
    assert_original
done
for stage in nm-changed dns-ready; do
    transaction_fixture "preflight-$stage"
    if [ "$stage" = dns-ready ]; then ls_plan_netplan eth0 dns '' '' '10.20.0.53 fd00::53' manual "$PLAN"; fi
    : > "$MOCK_FLAGS/$stage"
    if ls_start_transaction "$PLAN" >"$TMP/failed-stdout" 2>"$TMP/failed-stderr"; then fail "$stage guard accepted"; fi
    eq "$(txn_status "$(txn_dir)")" not-applied "$stage preflight status"
    [ ! -e "$MOCK_FLAGS/armed" ] || fail "$stage preflight armed a timer"
    assert_original
done
transaction_fixture rollback-failure
: > "$MOCK_FLAGS/reload-always"
if ls_start_transaction "$PLAN" >/dev/null 2>&1; then fail 'reload plus rollback failure accepted'; fi
dir=$(txn_dir)
eq "$(txn_status "$dir")" rollback-failed 'failed rollback retained for recovery'
assert_original
if ls_start_transaction "$PLAN" >/dev/null 2>&1; then fail 'new operation accepted while rollback failed'; fi
rm "$MOCK_FLAGS/reload-always"
ls_rollback_transaction "$dir"

transaction_fixture pending
dir=$(ls_start_transaction "$PLAN")
if ls_start_transaction "$PLAN" >/dev/null 2>&1; then fail 'new operation accepted while confirmation pending'; fi
ls_rollback_transaction "$dir"

transaction_fixture eof-before
if ls_apply_plan "$PLAN" </dev/null >/dev/null 2>&1; then fail 'EOF before APPLY accepted'; fi
assert_no_transaction
transaction_fixture cancel
ls_apply_plan "$PLAN" <<<'CANCEL' >/dev/null 2>&1
assert_no_transaction
transaction_fixture eof-after
if ls_apply_plan "$PLAN" <<<'APPLY' >/dev/null 2>&1; then fail 'EOF after APPLY reported success'; fi
dir=$(txn_dir)
eq "$(txn_status "$dir")" rolled-back 'disconnect before KEEP status'
assert_original
transaction_fixture interactive-keep
ls_apply_plan "$PLAN" <<<'APPLY
KEEP' >/dev/null 2>&1
eq "$(txn_status "$(txn_dir)")" committed 'interactive KEEP'
assert_new
echo 'PASS: independent timer armed before write, apply/verify failures restore, EOF/KEEP and pending transaction handling'

transaction_fixture timer-during-apply
: > "$MOCK_FLAGS/race"
dir=$(ls_start_transaction "$PLAN")
for _ in {1..100}; do [ -e "$MOCK_FLAGS/race-done" ] && break; sleep 0.05; done
[ -e "$MOCK_FLAGS/race-done" ] || fail 'independent timeout worker did not complete'
eq "$(txn_status "$dir")" rolled-back 'timer/apply race status'
assert_original
if ls_keep_transaction "$dir" >/dev/null 2>&1; then fail 'KEEP revived timed out configuration'; fi

transaction_fixture keep-timeout-race
dir=$(ls_start_transaction "$PLAN")
ls_keep_transaction "$dir" >"$TMP/keep-race.log" 2>&1 & keep_pid=$!
ls_rollback_transaction "$dir" >"$TMP/rollback-race.log" 2>&1 & rollback_pid=$!
wait "$keep_pid" || true
wait "$rollback_pid" || true
case "$(txn_status "$dir")" in committed) assert_new;; rolled-back) assert_original;; *) fail 'non-final status after KEEP/timeout race';; esac
echo 'PASS: timeout during apply and concurrent KEEP/timeout serialize to a consistent final configuration'

transaction_fixture backup-security
dir=$(ls_start_transaction "$PLAN")
python3 - "$dir/state.json" "$TMP/backup-command-executed" <<'PY'
import json,sys
path,marker=sys.argv[1:]; data=json.load(open(path))
data['restore_command']='touch '+marker
data['shell']='$(touch '+marker+')'
with open(path,'w') as f: json.dump(data,f)
PY
ls_rollback_transaction "$dir"
[ ! -e "$TMP/backup-command-executed" ] || fail 'backup metadata was executed as shell'
assert_original
if ls_valid_transaction "$dir/../$(basename "$dir")"; then fail 'transaction path traversal accepted'; fi
mv "$dir/state.json" "$dir/state.real"
ln -s state.real "$dir/state.json"
if ls_keep_transaction "$dir" >/dev/null 2>&1; then fail 'symlink state metadata accepted'; fi
rm "$dir/state.json"; mv "$dir/state.real" "$dir/state.json"
mv "$dir/engine.sh" "$dir/engine.real"; ln -s engine.real "$dir/engine.sh"
if ls_valid_transaction "$dir"; then fail 'symlink rollback engine accepted'; fi
rm "$dir/engine.sh"; mv "$dir/engine.real" "$dir/engine.sh"
rm "$dir/lock"; ln -s "$ARM_FILE" "$dir/lock"
if ls_valid_transaction "$dir"; then fail 'symlink transaction lock accepted'; fi
assert_original
echo 'PASS: backup data never runs as shell, transaction traversal/state/engine/lock symlinks rejected'

fixture advanced-netplan
netplan_fixture
python3 - "$LS_ETC_ROOT/netplan/server.yaml" <<'PY'
import sys,yaml
path=sys.argv[1]; data=yaml.safe_load(open(path))
data['network']['ethernets']['eth0']['addresses']=['192.168.50.10/24',{'2001:db8:1::10/64':{'lifetime':0}}]
with open(path,'w') as f: yaml.safe_dump(data,f)
PY
cp "$LS_ETC_ROOT/netplan/server.yaml" "$TMP/advanced-address-before"
if ls_plan_netplan eth0 static 192.168.50.20/24 '' '' keep "$TMP/advanced-address-plan.json" >/dev/null 2>&1; then fail 'advanced IPv6 address mapping silently accepted'; fi
cmp "$LS_ETC_ROOT/netplan/server.yaml" "$TMP/advanced-address-before" || fail 'rejected advanced address fixture changed'
cat > "$LS_ETC_ROOT/netplan/server.yaml" <<'YAML'
network:
  version: 2
  ethernets:
    eth0: &shared
      dhcp4: true
      mtu: 1450
    eth1: *shared
YAML
cp "$LS_ETC_ROOT/netplan/server.yaml" "$TMP/anchor-before"
if ls_plan_netplan eth0 static 192.168.50.20/24 '' '' keep "$TMP/anchor-plan.json" >/dev/null 2>&1; then fail 'shared YAML anchor/alias accepted'; fi
cmp "$LS_ETC_ROOT/netplan/server.yaml" "$TMP/anchor-before" || fail 'rejected YAML anchor fixture changed'

fixture verify
netplan_fixture
ls_plan_netplan eth0 static 192.168.50.20/24 192.168.50.254 '' keep "$TMP/verify-static.json"
printf '[{"addr_info":[{"family":"inet","local":"192.168.50.20","prefixlen":24,"scope":"global"}]}]\n' > "$TMP/actual-addresses.json"
printf '[{"dst":"default","gateway":"192.168.50.254"}]\n' > "$TMP/actual-routes.json"
ls_python_original verify-address "$TMP/verify-static.json" "$TMP/actual-addresses.json" "$TMP/actual-routes.json"
printf '[{"addr_info":[{"family":"inet","local":"192.168.50.10","prefixlen":24,"scope":"global"}]}]\n' > "$TMP/wrong-addresses.json"
if ls_python_original verify-address "$TMP/verify-static.json" "$TMP/wrong-addresses.json" "$TMP/actual-routes.json" >/dev/null 2>&1; then fail 'wrong runtime address accepted'; fi
printf '[{"dst":"default","gateway":"192.168.50.1"}]\n' > "$TMP/wrong-routes.json"
if ls_python_original verify-address "$TMP/verify-static.json" "$TMP/actual-addresses.json" "$TMP/wrong-routes.json" >/dev/null 2>&1; then fail 'wrong runtime gateway accepted'; fi
ls_plan_netplan eth0 static 192.168.50.20/24 '' '' keep "$TMP/verify-no-gateway.json"
if ls_python_original verify-address "$TMP/verify-no-gateway.json" "$TMP/actual-addresses.json" "$TMP/actual-routes.json" >/dev/null 2>&1; then fail 'unexpected runtime default gateway accepted'; fi
printf '[]\n' > "$TMP/no-routes.json"
ls_python_original verify-address "$TMP/verify-no-gateway.json" "$TMP/actual-addresses.json" "$TMP/no-routes.json"
ls_plan_netplan eth0 dhcp '' '' '' auto "$TMP/verify-dhcp.json"
ls_python_original verify-address "$TMP/verify-dhcp.json" "$TMP/actual-addresses.json" "$TMP/no-routes.json"
printf '[{"addr_info":[]}]\n' > "$TMP/no-addresses.json"
if ls_python_original verify-address "$TMP/verify-dhcp.json" "$TMP/no-addresses.json" "$TMP/no-routes.json" >/dev/null 2>&1; then fail 'missing DHCP lease accepted'; fi
ls_plan_netplan eth0 dns '' '' '10.20.0.53 fd00::53' manual "$TMP/verify-dns.json"
printf 'Link 2 (eth0): 10.20.0.53 fd00:0:0:0:0:0:0:53\n' > "$TMP/actual-dns"
ls_python_original verify-dns "$TMP/verify-dns.json" "$TMP/actual-dns"
printf 'Link 2 (eth0): 10.20.0.53\n' > "$TMP/wrong-dns"
if ls_python_original verify-dns "$TMP/verify-dns.json" "$TMP/wrong-dns" >/dev/null 2>&1; then fail 'missing selected runtime IPv6 DNS accepted'; fi

python3 - "$TMP/verify-static.json" "$TMP/restore-state.json" <<'PY'
import json,sys
data=json.load(open(sys.argv[1])); data.update(status='rolled-back',created=1,unit='ls-net-test')
with open(sys.argv[2],'w') as f: json.dump(data,f)
PY
ls_python_original restore-plan "$TMP/restore-state.json" "$TMP/restoration.json"
python3 - "$TMP/restore-state.json" "$TMP/restoration.json" <<'PY'
import json,sys
state=json.load(open(sys.argv[1])); plan=json.load(open(sys.argv[2]))
assert plan['files'][0]['content']==state['files'][0]['original'], 'historical restore changed original text'
assert plan['operation']=='restore' and plan['dns_mode']=='keep'
for key in ('status','created','unit'): assert key not in plan
PY
echo 'PASS: advanced Netplan address/alias refusal, runtime address/gateway/DNS checks and literal historical restore plans'

# Exercise the real timeout wrapper with a harmless child process only.
(
    source "$ROOT/local-server.sh"
    exec 7>"$TMP/fd7" 8>"$TMP/fd8" 9>"$TMP/fd9"
    ls_exec /bin/bash -c 'test ! -e /proc/$$/fd/7 && test ! -e /proc/$$/fd/8 && test ! -e /proc/$$/fd/9' || fail 'external commands inherited administration or transaction lock descriptors'
    LS_COMMAND_DEADLINE=$SECONDS
    if ls_exec /bin/true; then fail 'expired command deadline accepted'; fi
)
echo 'PASS: real timeout wrapper closes lock descriptors and enforces the shared deadline'

echo 'All local-server offline tests passed.'
