#!/usr/bin/env bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf -- "$TMP"' EXIT
export USE_EMOJI=0
fail() { echo "FAIL: $*" >&2; exit 1; }
assert_eq() { [ "$1" = "$2" ] || fail "expected [$2], got [$1]"; }
set +e
source "$ROOT/system-hardening.sh"
set -e
trap - INT
trap 'rm -rf -- "$TMP"' EXIT
SYSCTL_DIR="$TMP/sysctl.d"
mkdir -p "$SYSCTL_DIR"
SYSCTL_DROPIN="$SYSCTL_DIR/99zz-sec-toolbox.conf"
printf 'net.ipv4.conf.all.accept_redirects = 1\n# legacy content\n' >"$SYSCTL_DIR/99-sec.conf"
cp "$SYSCTL_DIR/99-sec.conf" "$TMP/legacy"
CURRENT_VALUE=1
FAIL_NEXT_WRITE=0
FORCE_READ_MISMATCH=0
sysctl() {
    local mode=$1 key
    case "$mode" in
        -n)
            if [ "$FORCE_READ_MISMATCH" = 1 ] && [ "$CURRENT_VALUE" = 1 ]; then echo wrong; return 0; fi
            echo "$CURRENT_VALUE"
            ;;
        -w) if [ "$FAIL_NEXT_WRITE" = 1 ]; then FAIL_NEXT_WRITE=0; return 1; fi; IFS='=' read -r key CURRENT_VALUE <<< "$2" ;;
        *) key=$1; echo "$key = $CURRENT_VALUE" ;;
    esac
}
sysctl_persist_set net.ipv4.conf.all.accept_redirects 0 >/dev/null || fail 'redirect set failed'
cmp "$SYSCTL_DIR/99-sec.conf" "$TMP/legacy" || fail 'legacy sysctl file changed'
grep -qxF "$SYSCTL_MARKER" "$SYSCTL_DROPIN" || fail 'managed marker missing'
grep -q '^net.ipv4.conf.all.accept_redirects = 0$' "$SYSCTL_DROPIN" || fail 'redirect not persisted'
assert_eq "$(stat -c %a "$SYSCTL_DROPIN")" 644
assert_eq "$CURRENT_VALUE" 0
printf '# keep unrelated line\nnet.ipv4.conf.all.accept_redirects=1\nnet.ipv4.conf.all.accept_redirects = 1 # duplicate\n' >>"$SYSCTL_DROPIN"
sysctl_persist_set net.ipv4.conf.all.accept_redirects 0 >/dev/null || fail 'managed update failed'
assert_eq "$(grep -Ec '^net\.ipv4\.conf\.all\.accept_redirects[[:space:]]*=' "$SYSCTL_DROPIN")" 1
grep -q '^# keep unrelated line$' "$SYSCTL_DROPIN" || fail 'unrelated content lost'
sysctl_persist_set net.ipv4.tcp_syncookies 1 >/dev/null || fail 'SYN setting failed'
assert_eq "$CURRENT_VALUE" 1
sysctl_persist_set net.ipv4.conf.all.log_martians 1 >/dev/null || fail 'Martian setting failed'
assert_eq "$CURRENT_VALUE" 1
grep -q '^net.ipv4.tcp_syncookies = 1$' "$SYSCTL_DROPIN" || fail 'SYN setting not persisted'
grep -q '^net.ipv4.conf.all.log_martians = 1$' "$SYSCTL_DROPIN" || fail 'Martian setting not persisted'
echo 'PASS: old config preserved; settings persist, verify, and deduplicate'
cp "$SYSCTL_DROPIN" "$TMP/managed"
CURRENT_VALUE=0
FORCE_READ_MISMATCH=1
if sysctl_persist_set net.ipv4.tcp_syncookies 1 >/dev/null 2>&1; then fail 'mismatch accepted'; fi
FORCE_READ_MISMATCH=0
cmp "$SYSCTL_DROPIN" "$TMP/managed" || fail 'mismatch did not roll back config'
assert_eq "$CURRENT_VALUE" 0
SYSCTL_DROPIN="$SYSCTL_DIR/unmanaged.conf"
echo '# user content' >"$SYSCTL_DROPIN"
cp "$SYSCTL_DROPIN" "$TMP/unmanaged"
if sysctl_persist_set net.ipv4.tcp_syncookies 1 >/dev/null 2>&1; then fail 'unmanaged file accepted'; fi
cmp "$SYSCTL_DROPIN" "$TMP/unmanaged" || fail 'unmanaged file overwritten'
SYSCTL_DROPIN="$SYSCTL_DIR/write-failure.conf"
FAIL_NEXT_WRITE=1
if sysctl_persist_set net.ipv4.tcp_syncookies 1 >/dev/null 2>&1; then fail 'write failure accepted'; fi
[ ! -e "$SYSCTL_DROPIN" ] || fail 'failed write left new drop-in'
echo 'PASS: mismatch and write failures roll back; unmarked files protected'
(
    ssh_config=$'pubkeyauthentication yes\npermitemptypasswords no\nbanner none'
    add_item test '' '' FALSE audit_ssh_setting pubkeyauthentication yes
    assert_eq "${STATUS[1]}:${SELECTED[1]}" PASS:FALSE
    add_item test '' '' FALSE audit_ssh_setting banner banner
    assert_eq "${STATUS[2]}:${SELECTED[2]}" FAIL:TRUE
    add_item test '' '' TRUE false
    assert_eq "${STATUS[3]}:${SELECTED[3]}" FAIL:FALSE
    cfg="$TMP/journald.conf"
    printf '[Journal]\nSystemMaxUse = 100M\nStorage=persistent\n' > "$cfg"
    systemctl() { return 0; }
    set_journal_limit "$cfg"
    cp "$cfg" "$TMP/journal-before"
    set_journal_limit "$cfg"
    cmp "$cfg" "$TMP/journal-before"
    grep -Fxq 'Storage=persistent' "$cfg"
    grep -Fxq 'SystemMaxUse=500M' "$cfg"
    printf '[Journal]\nSystemMaxUse=150M\n' > "$cfg"
    systemctl() { return 1; }
    if set_journal_limit "$cfg" >/dev/null; then fail 'failed journal restart accepted'; fi
    grep -Fxq 'SystemMaxUse=150M' "$cfg"
)
echo 'PASS: audit selection, effective SSH settings and journal idempotence/rollback'

(
    COUNT=3
    TITLES[1]='其他项目'; TITLES[2]='开启 TCP BBR 加速'; TITLES[3]='另一项目'
    STATUS[1]=PASS; STATUS[2]=FAIL; STATUS[3]=FAIL
    SELECTED[1]=TRUE; SELECTED[2]=FALSE; SELECTED[3]=TRUE
    bbr_settings_healthy() { return 0; }
    refresh_bbr_audit_status
    assert_eq "${STATUS[*]}" 'PASS PASS FAIL'
    assert_eq "${SELECTED[*]}" 'TRUE FALSE TRUE'
    bbr_settings_healthy() { return 1; }
    refresh_bbr_audit_status
    assert_eq "${STATUS[*]}" 'PASS FAIL FAIL'
    assert_eq "${SELECTED[*]}" 'TRUE FALSE TRUE'
)
echo 'PASS: BBR menu refresh checks full settings and preserves other statuses and selections'

(
    keys="$TMP/optional-authorized_keys"
    set_authorized_keys_mode "$keys" || fail 'missing optional authorized_keys was treated as a failure'
    [ ! -e "$keys" ] || fail 'optional permission fix created authorized_keys'
    printf 'ssh-ed25519 fixture\n' > "$keys"
    chmod 644 "$keys"
    set_authorized_keys_mode "$keys" || fail 'authorized_keys permissions were not corrected'
    assert_eq "$(stat -c %a "$keys")" 600
    mv "$keys" "$keys.target"
    chmod 644 "$keys.target"
    ln -s "$keys.target" "$keys"
    if set_authorized_keys_mode "$keys" >/dev/null; then fail 'authorized_keys symlink accepted'; fi
    assert_eq "$(stat -c %a "$keys.target")" 644
    rm -- "$keys"
    mkdir -- "$keys"
    if set_authorized_keys_mode "$keys" >/dev/null; then fail 'authorized_keys directory accepted'; fi
    set_authorized_keys_mode() { printf 'routed\n' > "$TMP/authorized-keys-route"; }
    TITLES[1]='修正 authorized_keys'
    apply_fix 1 >/dev/null
    assert_eq "$(cat "$TMP/authorized-keys-route")" routed
)
echo 'PASS: optional authorized_keys permission fix skips missing files and protects symlinks'

ACTIVE_CLOCK=
systemctl() { [ "$1" = is-active ] && [ "$2" = --quiet ] && [ "$3" = "$ACTIVE_CLOCK" ]; }
if chrony_is_active; then fail 'inactive clock reported active'; fi
for ACTIVE_CLOCK in chronyd chrony systemd-timesyncd; do chrony_is_active || fail "active $ACTIVE_CLOCK missed"; done
echo 'PASS: clock audit requires an active service'
if command -v timeout >/dev/null 2>&1; then
    FAKE_BIN="$TMP/fake-bin"
    mkdir -p "$FAKE_BIN"
    cat >"$FAKE_BIN/id" <<'MOCK'
#!/bin/sh
[ "$1" = -u ] && { echo 0; exit 0; }
exit 1
MOCK
    for utility in clear ping curl wget nslookup ufw firewall-cmd iptables; do
        cat >"$FAKE_BIN/$utility" <<'MOCK'
#!/bin/sh
exit 1
MOCK
    done
    cat >"$FAKE_BIN/systemctl" <<'MOCK'
#!/bin/sh
exit 3
MOCK
    cat >"$FAKE_BIN/sysctl" <<'MOCK'
#!/bin/sh
if [ "$1" = -n ]; then
    case "$2" in
        net.ipv4.tcp_available_congestion_control|net.ipv4.tcp_congestion_control) echo cubic ;;
        *) echo 0 ;;
    esac
else
    echo "$1 = 0"
fi
MOCK
    chmod +x "$FAKE_BIN"/*
    if output=$(timeout 10s env "PATH=$FAKE_BIN:$PATH" /bin/bash "$ROOT/system-hardening.sh" </dev/null 2>&1); then :; else
        fail "menu EOF did not exit successfully: $output"
    fi
    case "$output" in *'脚本执行结束'*) fail 'menu EOF entered the EXIT pause';; esac
    echo 'PASS: menu exits cleanly on EOF'
else
    echo 'SKIP: menu EOF integration (timeout command unavailable)'
fi
