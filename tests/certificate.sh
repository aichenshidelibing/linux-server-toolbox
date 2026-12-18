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
    CERT_SYSTEMD_DIR="$TMP/systemd-success"
    CERT_ACME_HOME=/opt/sec-toolbox/acme
    CERT_TIMER=fixture.timer
    systemctl() { printf '%s\n' "$*" >> "$TMP/systemd-success.calls"; }
    certificate_write_systemd_units || fail 'systemd timer installation failed'
    [ -f "$CERT_SYSTEMD_DIR/sec-toolbox-acme-renew.service" ] || fail 'service unit missing'
    [ -f "$CERT_SYSTEMD_DIR/fixture.timer" ] || fail 'timer unit missing'
    grep -qF 'ExecStart=/opt/sec-toolbox/acme/acme.sh --cron' "$CERT_SYSTEMD_DIR/sec-toolbox-acme-renew.service" || fail 'renewal command missing'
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
    if certificate_write_systemd_units >/dev/null 2>&1; then fail 'failed timer activation accepted'; fi
    [ ! -e "$CERT_SYSTEMD_DIR/sec-toolbox-acme-renew.service" ] || fail 'service unit remained after rollback'
    [ ! -e "$CERT_SYSTEMD_DIR/fixture.timer" ] || fail 'timer unit remained after rollback'
    [ -z "$(find "$CERT_SYSTEMD_DIR" -maxdepth 1 -type f -name '.sec-toolbox-acme-*' -print -quit)" ] || fail 'temporary unit remained after rollback'
)
echo 'PASS: systemd unit install and rollback'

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
