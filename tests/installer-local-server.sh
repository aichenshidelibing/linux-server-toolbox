#!/usr/bin/env bash
# Installer fixtures only: no real downloads, host configuration or services.
set -euo pipefail
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf -- "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
eq() { [ "$1" = "$2" ] || fail "$3: [$1] != [$2]"; }
export USE_EMOJI=0 SEC_TOOLBOX_VERSION=4.5.0

(
    source "$ROOT/install.sh"
    mkdir -p "$TMP/download"
    cd "$TMP/download"
    SEC_LOCAL_MODE=0
    SEC_GITHUB_ACCEL_FILE="$TMP/no-mirrors"
    cmd_exists() { [ "$1" = wget ]; }
    RESPONSE=valid
    wget() {
        local output="" url="" arg https_only=0 redirect_limit=0
        while [ "$#" -gt 0 ]; do
            arg=$1
            [ "$arg" = --https-only ] && https_only=1
            [ "$arg" = --max-redirect=0 ] && redirect_limit=1
            if [ "$arg" = -O ]; then output=$2; shift 2; continue; fi
            url=$arg; shift
        done
        [ "$https_only" = 1 ] && [ "$redirect_limit" = 1 ] || fail 'wget downloads must reject redirects'
        printf '%s\n' "$url" >> "$TMP/urls"
        case "$RESPONSE" in
            valid) printf '#!/usr/bin/env bash\n# <SEC_SCRIPT_MARKER_v2.3>\necho fixture\n' > "$output";;
            html) printf '<html>unavailable</html>\n' > "$output";;
            invalid) printf '#!/usr/bin/env bash\n# <SEC_SCRIPT_MARKER_v2.3>\nif (\n' > "$output";;
            failed) printf 'partial\n' > "$output"; return 1;;
        esac
    }
    download_module local-server.sh >/dev/null
    eq "$(wc -l < "$TMP/urls" | tr -d ' ')" 1 'standalone module has one download'
    eq "$(cat "$TMP/urls")" 'https://raw.githubusercontent.com/aichenshidelibing/linux-server-toolbox/main/local-server.sh' 'local server repository URL'
    [ -x local-server.sh ] || fail 'local server download is not executable'
    [ ! -d lib ] || fail 'standalone module downloaded libraries'
    cp local-server.sh "$TMP/installed-local-server"
    for RESPONSE in html invalid failed; do
        if download_module local-server.sh >/dev/null 2>&1; then fail "$RESPONSE response accepted"; fi
        cmp local-server.sh "$TMP/installed-local-server" || fail 'download failure replaced working module'
    done
    SEC_LOCAL_MODE=1
    wget() { fail 'local mode contacted the network'; }
    download_module local-server.sh >/dev/null
    rm local-server.sh
    if download_module local-server.sh >/dev/null; then fail 'missing local module accepted'; fi
)
echo 'PASS: standalone local server download, validation, atomic preservation, and offline mode'

(
    source "$ROOT/install.sh"
    show_dashboard() { :; }; sleep() { :; }
    download_script() { printf '%s\n' "$1" >> "$TMP/selected-downloads"; }
    menu_download <<< $'7\nq' >/dev/null
    eq "$(cat "$TMP/selected-downloads")" local-server.sh 'download menu option 7'
    download_module() { printf '%s\n' "$1" >> "$TMP/bulk-downloads"; }
    menu_download <<< a >/dev/null
    for module in system-hardening.sh ssh-policy.sh ping-control.sh network-acceleration.sh miscellaneous.sh dns-manager.sh local-server.sh; do
        grep -qx "$module" "$TMP/bulk-downloads" || fail "bulk update missed $module"
    done
    eq "$(wc -l < "$TMP/bulk-downloads" | tr -d ' ')" 7 'bulk update module count'
)
echo 'PASS: local server download menu and bulk update routing'

export INSTALLER_ACTION_LOG="$TMP/menu-actions"
(
    source "$ROOT/install.sh"
    mkdir -p "$TMP/main-menu"
    cd "$TMP/main-menu"
    cat > local-server.sh <<'SCRIPT'
#!/usr/bin/env bash
printf 'local-server\n' >> "$INSTALLER_ACTION_LOG"
SCRIPT
    show_dashboard() { :; }
    self_check() { printf 'self-check\n' >> "$INSTALLER_ACTION_LOG"; }
    cleanup_scripts() { printf 'cleanup\n' >> "$INSTALLER_ACTION_LOG"; }
    menu_download() { printf 'downloads\n' >> "$INSTALLER_ACTION_LOG"; }
    main_menu <<< $'7\n8\n9\n10\nq' >/dev/null
)
eq "$(cat "$INSTALLER_ACTION_LOG")" $'self-check\ncleanup\ndownloads\nlocal-server' 'main menu keeps options 7/8/9 and adds 10'
echo 'PASS: main menu routes local server and preserves existing control numbers'

(
    source "$ROOT/install.sh"
    mkdir -p "$TMP/self-check"
    cd "$TMP/self-check"
    printf 'if (\n' > local-server.sh
    self_check <<< x > "$TMP/self-check-result"
    grep -q 'local-server.sh' "$TMP/self-check-result" || fail 'self check missed local server module'
    grep -q '发现语法错误' "$TMP/self-check-result" || fail 'self check accepted malformed local server module'
)
echo 'PASS: local self check catches syntax errors in the standalone module'

(
    source "$ROOT/install.sh"
    mkdir -p "$TMP/self-check-awk/lib"
    cd "$TMP/self-check-awk"
    printf 'BEGIN { print "valid AWK fixture" }\n' > lib/apt-rewrite.awk
    self_check <<< x > "$TMP/self-check-awk-valid"
    grep -q '检查 lib/apt-rewrite.awk' "$TMP/self-check-awk-valid" || fail 'self check missed APT AWK component'
    grep -q '自检完成' "$TMP/self-check-awk-valid" || fail 'self check ran valid AWK as Bash'
    printf 'BEGIN {\n' > lib/apt-rewrite.awk
    self_check <<< x > "$TMP/self-check-awk-invalid"
    grep -q '发现语法错误' "$TMP/self-check-awk-invalid" || fail 'self check accepted malformed APT AWK component'
)
echo 'PASS: local self check validates APT AWK separately from Bash components'

# An empty input stream must return promptly instead of redrawing menus forever.
for menu in main_menu menu_download; do
    timeout 3 bash -c '
        source "$1/install.sh"
        show_dashboard() { :; }
        "$2" </dev/null >/dev/null
    ' _ "$ROOT" "$menu" || fail "$menu did not return on EOF"
done
echo 'PASS: main and download menus exit cleanly on EOF'
bash -n "$ROOT/install.sh"
bash -n "${BASH_SOURCE[0]}"
echo 'All local server installer tests passed.'
