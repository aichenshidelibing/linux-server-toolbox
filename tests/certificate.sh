#!/usr/bin/env bash
# Offline certificate workflow tests; network, ACME, and systemd actions are mocked.
set -euo pipefail
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf -- "$TMP"' EXIT
source "$ROOT/lib/certificate.sh"
ui_info() { :; }
ui_ok() { :; }
ui_warn() { :; }
ui_fail() { printf '%s\n' "$*" >&2; }
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
eq() { [ "$1" = "$2" ] || fail "$3: got [$1], expected [$2]"; }

for domain in example.com api.example.co.uk server-1.example.net; do
    certificate_validate_domain "$domain" || fail "valid domain rejected: $domain"
done
for domain in '' localhost '*.example.com' https://example.com 127.0.0.1 '-bad.example' 'bad-.example' 'bad..example' 'bad.example.'; do
    if certificate_validate_domain "$domain"; then fail "invalid domain accepted: $domain"; fi
done
certificate_is_public_ip 8.8.8.8 || fail 'public IPv4 rejected'
certificate_is_public_ip 2606:4700:4700::1111 || fail 'public IPv6 rejected'
if certificate_is_public_ip 10.1.2.3; then fail 'private IPv4 accepted as public'; fi
if certificate_is_public_ip 2001:db8::1; then fail 'documentation IPv6 accepted as public'; fi
echo 'PASS: domain validation and public-address checks'

(
    command() { [ "$*" != '-v openssl' ]; }
    if certificate_require_commands 2> "$TMP/missing-openssl"; then fail 'missing OpenSSL accepted before ACME installation'; fi
    grep -q openssl "$TMP/missing-openssl" || fail 'missing OpenSSL diagnostic omitted'
)
echo 'PASS: certificate dependency checks include OpenSSL'

(
    ss() { return 1; }
    if certificate_port80_free 2>/dev/null; then fail 'failed listener query treated as free'; fi
    ss() { printf 'LISTEN 0 128 *:80 *:*\n'; }
    if certificate_port80_free 2>/dev/null; then fail 'occupied HTTP port treated as free'; fi
    ss() { return 0; }
    certificate_port80_free || fail 'free HTTP port rejected'
)
echo 'PASS: certificate port preflight fails closed on query errors'

CERT_CA=letsencrypt
certificate_acme_args
eq "${CERT_ACME_ARGS[*]}" "--home $CERT_ACME_HOME --config-home $CERT_ACME_HOME --server letsencrypt" 'explicit Let\x27s Encrypt CA selection'
CERT_CA=litessl CERT_EAB_KID=test-kid CERT_EAB_HMAC=test-secret
certificate_acme_args
eq "${CERT_ACME_ARGS[*]}" "--home $CERT_ACME_HOME --config-home $CERT_ACME_HOME --server $CERT_LITESSL_DIRECTORY" 'LiteSSL base arguments'
eq "${CERT_ACME_REG_ARGS[*]}" '--eab-kid test-kid --eab-hmac-key test-secret' 'LiteSSL registration EAB arguments'
certificate_valid_secret 'abc123+/=' || fail 'valid EAB secret rejected'
if certificate_valid_secret 'secret with spaces'; then fail 'whitespace EAB secret accepted'; fi
echo 'PASS: CA selection and LiteSSL EAB validation'

(
    certificate_port80_free() { :; }
    certificate_resolved_ips() { printf '192.0.2.10\n8.8.8.8\n'; }
    certificate_local_ips() { printf '192.0.2.10\n'; }
    certificate_public_ips() { printf '8.8.8.8\n'; }
    if certificate_preflight example.com >/dev/null 2>&1; then fail 'documentation address passed public check'; fi
    certificate_resolved_ips() { printf '8.8.8.8\n9.9.9.9\n'; }
    certificate_local_ips() { :; }
    certificate_public_ips() { printf '8.8.8.8\n'; }
    if certificate_preflight example.com >/dev/null 2>&1; then fail 'unmatched A/AAAA target accepted'; fi
    certificate_resolved_ips() { printf '10.0.0.4\n'; }
    if certificate_preflight example.com >/dev/null 2>&1; then fail 'private DNS target accepted'; fi
)
echo 'PASS: preflight requires every DNS target to match a public/local address'

(
    CERT_ACME_HOME="$TMP/acme-existing"
    mkdir -m 700 "$CERT_ACME_HOME"
    printf '#!/bin/sh\nexit 0\n' > "$CERT_ACME_HOME/acme.sh"
    chmod 700 "$CERT_ACME_HOME/acme.sh"
    stat() { printf '0:700\n'; }
    certificate_install_acme || fail 'safe existing acme.sh install was not reused'
)
echo 'PASS: reuses only a private existing ACME home'

(
    CERT_ACME_HOME="$TMP/acme-fresh"
    mkdir -p "$TMP/unrelated-caller"
    cat > "$TMP/acme-installer" <<'ACME'
#!/usr/bin/env bash
VER=3.1.7
while [ "$#" -gt 0 ]; do
    if [ "$1" = --home ]; then install_home=$2; shift 2; else shift; fi
done
# Match the real upstream installer's relative source-file requirement.
cp acme.sh "$install_home/acme.sh" || exit 1
chmod 700 "$install_home/acme.sh"
ACME
    curl() {
        local output=
        while [ "$#" -gt 0 ]; do
            if [ "$1" = -o ]; then output=$2; shift 2; else shift; fi
        done
        cp "$TMP/acme-installer" "$output"
    }
    cd "$TMP/unrelated-caller"
    certificate_install_acme || fail 'first ACME install failed from an unrelated working directory'
    cmp "$TMP/acme-installer" "$CERT_ACME_HOME/acme.sh" || fail 'wrong ACME source installed'
    [ "$(pwd)" = "$TMP/unrelated-caller" ] || fail 'ACME installer changed caller working directory'
)
echo 'PASS: fresh ACME installation runs from the downloaded source directory'

(
    CERT_SYSTEMD_DIR="$TMP/systemd-success"
    CERT_ACME_HOME=/opt/sec-toolbox/acme
    CERT_TIMER=fixture.timer
    systemctl() { printf '%s\n' "$*" >> "$TMP/systemd-success.calls"; }
    certificate_write_systemd_units example.com || fail 'systemd timer installation failed'
    [ -f "$CERT_SYSTEMD_DIR/sec-toolbox-acme-renew.service" ] || fail 'service unit missing'
    [ -f "$CERT_SYSTEMD_DIR/fixture.timer" ] || fail 'timer unit missing'
    grep -qF '/opt/sec-toolbox/acme/acme.sh --renew --ecc -d example.com' "$CERT_SYSTEMD_DIR/sec-toolbox-acme-renew.service" || fail 'domain-scoped renewal command missing'
    grep -qx 'SuccessExitStatus=2' "$CERT_SYSTEMD_DIR/sec-toolbox-acme-renew.service" || fail 'not-yet-due renewal treated as a failure'
    grep -qx 'Unit=sec-toolbox-acme-renew.service' "$CERT_SYSTEMD_DIR/fixture.timer" || fail 'timer does not target renewal service'
    grep -qF -- "-w 300 $CERT_LOCK" "$CERT_SYSTEMD_DIR/sec-toolbox-acme-renew.service" || fail 'renewal does not share issuance lock'
    grep -qF 'OnCalendar=*-*-* 03,15:00:00' "$CERT_SYSTEMD_DIR/fixture.timer" || fail 'twice-daily schedule missing'
    [ "$(stat -c %a "$CERT_SYSTEMD_DIR/sec-toolbox-acme-renew.service")" = 644 ] || fail 'service unit mode is not 644'
)
(
    CERT_SYSTEMD_DIR="$TMP/systemd-rollback"
    CERT_TIMER=fixture.timer
    systemctl() {
        case "$1" in
            enable) return 1 ;;
            *) return 0 ;;
        esac
    }
    if certificate_write_systemd_units example.com >/dev/null 2>&1; then fail 'failed timer activation accepted'; fi
    [ ! -e "$CERT_SYSTEMD_DIR/sec-toolbox-acme-renew.service" ] || fail 'service unit remained after rollback'
    [ ! -e "$CERT_SYSTEMD_DIR/fixture.timer" ] || fail 'timer unit remained after rollback'
    [ -z "$(find "$CERT_SYSTEMD_DIR" -maxdepth 1 -type f -name '.sec-toolbox-acme-*' -print -quit)" ] || fail 'temporary unit remained after rollback'
)
echo 'PASS: systemd unit install and rollback'

(
    CERT_SYSTEMD_DIR="$TMP/systemd-domains"
    base_service=$CERT_SERVICE base_timer=$CERT_TIMER
    systemctl() { return 0; }
    for domain in example.com other.example.com; do
        CERT_SERVICE=$base_service CERT_TIMER=$base_timer
        certificate_domain_units "$domain" || fail 'could not derive domain-specific units'
        certificate_write_systemd_units "$domain" || fail 'a second domain could not enable renewal'
        grep -qF -- "--renew --ecc -d $domain " "$CERT_SYSTEMD_DIR/$CERT_SERVICE" || fail 'renewal command includes wrong domain'
        if grep -q -- '--cron' "$CERT_SYSTEMD_DIR/$CERT_SERVICE"; then fail 'renewal scans certificates that opted out'; fi
    done
    [ "$(find "$CERT_SYSTEMD_DIR" -name '*.timer' | wc -l)" -eq 2 ] || fail 'domain timers collided'
)
echo 'PASS: separate domains have independent opt-in renewal timers'

(
    id() { printf '0\n'; }
    certificate_require_commands() { :; }
    certificate_preflight() { :; }
    certificate_install_acme() { :; }
    certificate_acme_args() { CERT_ACME_ARGS=(); }
    CERT_ROOT="$TMP/issued/certs"
    CERT_ACME_HOME="$TMP/issued/acme"
    CERT_LOCK="$TMP/issued/lock/certificate.lock"
    mkdir -p "$CERT_ACME_HOME"
    cat > "$CERT_ACME_HOME/acme.sh" <<'ACME'
#!/usr/bin/env bash
while [ "$#" -gt 0 ]; do
    case "$1" in
        --key-file) printf 'private-key' > "$2"; shift 2 ;;
        --fullchain-file) printf 'full-chain' > "$2"; shift 2 ;;
        --cert-file) printf 'certificate' > "$2"; shift 2 ;;
        --ca-file) printf 'issuer-chain' > "$2"; shift 2 ;;
        *) shift ;;
    esac
done
ACME
    chmod 700 "$CERT_ACME_HOME/acme.sh"
    certificate_issue <<< $'example.com\n1\nn' >/dev/null
    [ -s "$CERT_ROOT/example.com/fullchain.pem" ] || fail 'full chain was not installed'
    [ "$(stat -c %a "$CERT_ROOT/example.com/privkey.pem")" = 600 ] || fail 'private key mode is not 600'
    [ "$(stat -c %a "$CERT_ROOT/example.com/fullchain.pem")" = 644 ] || fail 'full chain mode is not 644'
    [ "$(stat -c %a "$CERT_ROOT/example.com")" = 700 ] || fail 'certificate directory mode is not 700'
    CERT_SYSTEMD_DIR="$TMP/issued/systemd"
    (
        certificate_domain_units example.com
        systemctl() { return 0; }
        certificate_write_systemd_units example.com
    )
    certificate_issue <<< $'other.example.com\n1\nn' >/dev/null
    [ -s "$CERT_ROOT/other.example.com/fullchain.pem" ] || fail 'opt-out domain could not be issued alongside another domain timer'
    [ "$(find "$CERT_SYSTEMD_DIR" -name '*.timer' | wc -l)" -eq 1 ] || fail 'opt-out domain created an automatic renewal timer'
)
echo 'PASS: mocked issuance creates private key and certificate files with safe permissions'

(
    id() { printf '0\n'; }
    certificate_require_commands() { :; }
    certificate_preflight() { :; }
    certificate_install_acme() { :; }
    CERT_CA=litessl CERT_EAB_KID=test-kid CERT_EAB_HMAC=test-secret
    CERT_ROOT="$TMP/litessl-certs"
    CERT_ACME_HOME="$TMP/litessl-acme"
    CERT_LOCK="$TMP/litessl-lock/certificate.lock"
    mkdir -p "$CERT_ACME_HOME"
    cat > "$CERT_ACME_HOME/acme.sh" <<'ACME'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$ACME_CALLS"
case " $* " in
    *' --register-account '*)
        [[ " $* " == *' --eab-kid test-kid '* && " $* " == *' --eab-hmac-key test-secret '* ]] || exit 21
        ;;
    *' --issue '*)
        [[ " $* " != *' test-secret '* ]] || exit 22
        ;;
esac
while [ "$#" -gt 0 ]; do
    case "$1" in
        --key-file) printf 'private-key' > "$2"; shift 2 ;;
        --fullchain-file) printf 'full-chain' > "$2"; shift 2 ;;
        --cert-file) printf 'certificate' > "$2"; shift 2 ;;
        --ca-file) printf 'issuer-chain' > "$2"; shift 2 ;;
        *) shift ;;
    esac
done
ACME
    chmod 700 "$CERT_ACME_HOME/acme.sh"
    export ACME_CALLS="$TMP/litessl-acme.calls"
    certificate_issue <<< $'example.com\n2\ntest-kid\ntest-secret\nn' >/dev/null
    [ "$(wc -l < "$ACME_CALLS")" -eq 3 ] || fail 'LiteSSL must register once, then issue and install'
    sed -n '1p' "$ACME_CALLS" | grep -q -- '--register-account' || fail 'LiteSSL registration was not the first ACME call'
    sed -n '2p' "$ACME_CALLS" | grep -q -- '--issue' || fail 'LiteSSL issue command missing'
    sed -n '2p' "$ACME_CALLS" | grep -q 'test-secret' && fail 'EAB secret remained on the issue command line'
    sed -n '3p' "$ACME_CALLS" | grep -q 'test-secret' && fail 'EAB secret remained on the install command line'
    [ -s "$CERT_ROOT/example.com/fullchain.pem" ] || fail 'LiteSSL full chain was not installed'
)
echo 'PASS: LiteSSL registers EAB once and omits secrets from issue/install calls'

(
    id() { printf '0\n'; }
    certificate_require_commands() { :; }
    CERT_ROOT="$TMP/certificates"
    mkdir -p "$CERT_ROOT/example.com"
    if certificate_issue <<< 'example.com'; then fail 'existing certificate directory accepted'; fi
    CERT_ROOT="$TMP/certificates-invalid"
    if certificate_issue <<< 'https://example.com'; then fail 'URL accepted where hostname is required'; fi
)
echo 'PASS: refuses existing certificate output and URL-as-domain input'

(
    id() { printf '0\n'; }
    certificate_require_commands() { :; }
    certificate_install_acme() { fail 'legacy global timer allowed a new certificate install'; }
    CERT_ROOT="$TMP/legacy-certs"
    CERT_SYSTEMD_DIR="$TMP/legacy-systemd"
    mkdir -p "$CERT_SYSTEMD_DIR"
    printf 'existing global renewal timer\n' > "$CERT_SYSTEMD_DIR/$CERT_TIMER"
    if certificate_issue <<< 'example.com' >/dev/null 2>&1; then fail 'legacy all-domain timer accepted for a new issuance'; fi
    grep -qx 'existing global renewal timer' "$CERT_SYSTEMD_DIR/$CERT_TIMER" || fail 'legacy renewal timer was changed'
    [ ! -e "$CERT_ROOT/example.com" ] || fail 'legacy timer rejection created certificate files'
)
echo 'PASS: legacy global renewal is preserved and blocks ambiguous new opt-ins'

(
    id() { printf '0\n'; }
    certificate_require_commands() { :; }
    certificate_preflight() { :; }
    certificate_install_acme() { : > "$TMP/legacy-race-install"; }
    CERT_ROOT="$TMP/legacy-race-certs"
    CERT_SYSTEMD_DIR="$TMP/legacy-race-systemd"
    CERT_LOCK="$TMP/legacy-race-lock/certificate.lock"
    legacy_race_timer=$CERT_TIMER
    mkdir -p "$CERT_SYSTEMD_DIR"
    flock() { printf 'concurrent legacy timer\n' > "$CERT_SYSTEMD_DIR/$legacy_race_timer"; }
    if certificate_issue <<< $'example.com\n1\nn' > "$TMP/legacy-race-output" 2>&1; then
        fail 'legacy timer created during locking was accepted'
    fi
    grep -q '旧版全局续期任务' "$TMP/legacy-race-output" || fail 'legacy timer was not rechecked after locking'
    [ ! -e "$TMP/legacy-race-install" ] || fail 'ACME installation started after a concurrent legacy timer appeared'
    grep -qx 'concurrent legacy timer' "$CERT_SYSTEMD_DIR/$legacy_race_timer" || fail 'concurrent legacy timer was changed'
)
echo 'PASS: legacy renewal is rechecked after acquiring the certificate lock'
