#!/usr/bin/env bash
# Offline fixtures only: never run real apt, sysctl, modprobe or service changes.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
ui_info() { :; }; ui_warn() { :; }; ui_ok() { :; }; ui_fail() { echo "$*" >&2; }
fail() { echo "FAIL: $*" >&2; exit 1; }
eq() { [ "$1" = "$2" ] || fail "$3: [$1] != [$2]"; }
source "$ROOT/lib/platform.sh"
for spec in 'debian 11 debian' 'debian 12 debian' 'debian 13 debian' 'ubuntu 20.04 ubuntu' 'ubuntu 22.04 ubuntu' 'ubuntu 24.04 ubuntu' 'ubuntu 26.04 ubuntu' 'rocky 9.5 rhel' 'almalinux 10.0 rhel' 'rhel 8.10 rhel' 'centos 9 rhel'; do
    read -r id version expected <<< "$spec"
    printf 'ID=%s\nVERSION_ID=%s\n' "$id" "$version" > "$TMP/os-release"
    detect_platform "$TMP/os-release"
    eq "$SEC_PLATFORM" "$expected" 'platform mapping'
done
printf 'ID=kali\nVERSION_ID=2026.1\nID_LIKE=debian\n' > "$TMP/os-release"
if detect_platform "$TMP/os-release" 2>/dev/null; then fail 'derivative accepted'; fi
(
    dpkg() { echo amd64; }
    cat > "$TMP/os-release" <<EOF
# Some os-release records are quoted. Ignore unrelated shell syntax.
ID='debian'
VERSION_ID="13"
VERSION_CODENAME=trixie
EXTRA=\$(touch "$TMP/executed")
EOF
    load_platform_adapter "$ROOT" "$TMP/os-release"
    [ ! -e "$TMP/executed" ] || fail 'executed os-release content'
    platform_apt_policy
    eq "$APT_CODENAME" trixie 'loaded Debian adapter'
    printf 'ID=ubuntu\nVERSION_ID=24.04\nUBUNTU_CODENAME="noble"' > "$TMP/os-release"
    load_platform_adapter "$ROOT" "$TMP/os-release"
    eq "$SEC_OS_CODENAME" noble 'fallback codename without final newline'
    platform_apt_policy
    printf '\nVERSION_CODENAME=jammy\n' >> "$TMP/os-release"
    load_platform_adapter "$ROOT" "$TMP/os-release"
    if platform_apt_policy; then fail 'conflicting codename accepted'; fi
    printf 'ID=rocky\nVERSION_ID="9.$(touch %s)"\n' "$TMP/executed" > "$TMP/os-release"
    if detect_platform "$TMP/os-release"; then fail 'invalid release value accepted'; fi
    [ ! -e "$TMP/executed" ] || fail 'executed version field'
    printf 'VERSION_ID=13\n' > "$TMP/os-release"
    if ID=debian detect_platform "$TMP/os-release" 2>/dev/null; then fail 'inherited missing ID'; fi
)
echo 'PASS: data-only os-release, adapter loading, codename fallback and mismatch rejection'
source "$ROOT/platforms/ubuntu.sh"
SEC_OS_VERSION=24.04
dpkg() { echo arm64; }
platform_apt_policy
eq "$APT_REPO" ubuntu-ports 'ARM ports repository'
eq "$APT_CODENAME" noble 'codename'
dpkg() { echo amd64; }
platform_apt_policy
eq "$APT_REPO" ubuntu 'x86 repository'
echo 'PASS: 11 platform fixtures, derivative rejection, Ubuntu ARM/x86 routing'

source "$ROOT/lib/apt.sh"
MODULE_DIR=$ROOT
APT_ETC="$TMP/apt"
APT_BACKUP_ROOT="$TMP/backups"
SEC_OS_ID=ubuntu
mkdir -p "$APT_ETC/sources.list.d"
cat > "$APT_ETC/sources.list.d/ubuntu.sources" <<'CONFIG'
Types: deb
URIs: http://archive.ubuntu.com/ubuntu/
Suites: noble noble-updates
 noble-security
Components: main universe
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg

Types: deb
URIs: https://vendor.example/repo
Suites: stable
Components: main
Signed-By: /opt/vendor.gpg
CONFIG
printf 'deb [signed-by=/opt/vendor.gpg] https://vendor.example/repo stable main\n' > "$APT_ETC/sources.list.d/vendor.list"
mkdir -p "$TMP/incomplete-apt/sources.list.d"
cat > "$TMP/incomplete-apt/sources.list.d/incomplete.sources" <<'CONFIG'
Types: deb
URIs: http://archive.ubuntu.com/ubuntu
Suites: noble
Components: main
Enabled: no

Types: deb
Enabled: yes
Components: main
CONFIG
cp "$APT_ETC/sources.list.d/ubuntu.sources" "$TMP/original"
cp "$APT_ETC/sources.list.d/vendor.list" "$TMP/vendor"
mkdir -p "$TMP/partial-fixture"
(
    id() { [ "$1" = -u ] && { echo 0; return; }; return 1; }
    chown() { printf 'chown %s %s\n' "$1" "$2" >> "$TMP/partial-ops"; }
    chmod() { printf 'chmod %s %s\n' "$1" "$2" >> "$TMP/partial-ops"; }
    apt_prepare_partial_dir "$TMP/partial-fixture"
)
grep -qx "chown _apt $TMP/partial-fixture" "$TMP/partial-ops" || fail 'root APT staging must grant _apt ownership'
grep -qx "chmod 700 $TMP/partial-fixture" "$TMP/partial-ops" || fail 'APT partial directory must be private and writable by _apt'
prepare_apt_candidate "$TMP/stage" https://mirrors.aliyun.com/ubuntu
(
    APT_ETC="$TMP/incomplete-apt"
    if prepare_apt_candidate "$TMP/incomplete-stage" https://mirrors.aliyun.com/ubuntu >/dev/null 2>&1; then
        fail 'incomplete stanza inherited fields from preceding disabled stanza'
    fi
    [ ! -f "$TMP/incomplete-stage/matched" ] || fail 'incomplete stanza marked as a recognized source'
)
grep -q '^URIs: https://mirrors.aliyun.com/ubuntu$' "$TMP/stage/etc/sources.list.d/ubuntu.sources"
grep -q '^URIs: https://security.ubuntu.com/ubuntu$' "$TMP/stage/etc/sources.list.d/ubuntu.sources"
grep -q '^Suites: noble-security$' "$TMP/stage/etc/sources.list.d/ubuntu.sources"
grep -q '^Signed-By: /opt/vendor.gpg$' "$TMP/stage/etc/sources.list.d/ubuntu.sources"
cmp "$TMP/vendor" "$TMP/stage/etc/sources.list.d/vendor.list"
cmp "$TMP/original" "$APT_ETC/sources.list.d/ubuntu.sources"
apt-get() { return 1; }
if commit_apt_candidate "$TMP/stage" >/dev/null 2>&1; then fail 'failed live update accepted'; fi
cmp "$TMP/original" "$APT_ETC/sources.list.d/ubuntu.sources"
[ ! -e "$APT_ETC/sources.list" ] || fail 'absent sources.list created'
apt-get() { return 0; }
commit_apt_candidate "$TMP/stage" >/dev/null
cmp "$TMP/stage/etc/sources.list.d/ubuntu.sources" "$APT_ETC/sources.list.d/ubuntu.sources"
prepare_apt_candidate "$TMP/repeat" https://mirrors.aliyun.com/ubuntu
cmp "$TMP/repeat/etc/sources.list.d/ubuntu.sources" "$APT_ETC/sources.list.d/ubuntu.sources"
# Reject incompatible suite before writing live files.
printf 'deb https://archive.ubuntu.com/ubuntu jammy main\n' > "$APT_ETC/sources.list"
if prepare_apt_candidate "$TMP/mixed" https://mirrors.aliyun.com/ubuntu 2>/dev/null; then fail 'mixed suite accepted'; fi
for unsafe in 'trusted=TRUE' 'allow-insecure=1' 'Allow-Weak=on'; do
    printf 'deb [%s] https://archive.ubuntu.com/ubuntu noble main\n' "$unsafe" > "$APT_ETC/sources.list"
    if prepare_apt_candidate "$TMP/unsafe-$unsafe" https://mirrors.aliyun.com/ubuntu 2>/dev/null; then fail "unsafe source accepted: $unsafe"; fi
done
# Legacy format maintains options and security source; no duplicate official entry.
printf 'deb [arch=amd64 signed-by=/usr/share/keyrings/ubuntu-archive-keyring.gpg] http://archive.ubuntu.com/ubuntu noble main\ndeb http://security.ubuntu.com/ubuntu noble-security main\n' > "$APT_ETC/sources.list"
prepare_apt_candidate "$TMP/legacy" https://mirrors.tuna.tsinghua.edu.cn/ubuntu
grep -q '^deb \[arch=amd64 signed-by=' "$TMP/legacy/etc/sources.list"
eq "$(grep -c '^deb ' "$TMP/legacy/etc/sources.list")" 2 'no duplicated sources'
APT_CODENAME=noble APT_ARCH=amd64
curl() {
    local output="" argument saw_https=0 saw_https_redirect=0
    while [ "$#" -gt 0 ]; do
        argument=$1
        [ "$argument" = --proto ] && [ "${2:-}" = '=https' ] && saw_https=1
        [ "$argument" = --proto-redir ] && [ "${2:-}" = '=https' ] && saw_https_redirect=1
        if [ "$argument" = -o ]; then output=$2; shift 2; continue; fi
        shift
    done
    [ "$saw_https" = 1 ] && [ "$saw_https_redirect" = 1 ] || fail 'APT metadata probe must forbid HTTP redirects'
    printf '%s\n' '-----BEGIN PGP SIGNED MESSAGE-----' 'Codename: noble' 'Architectures: amd64 arm64' > "$output"
    printf '0.125000'
}
eq "$(mirror_time https://mirror.example/noble/dists/noble/InRelease "$TMP/probe-inrelease")" 0.125000 'APT mirror HTTPS timing'
grep -q 'Codename: noble' "$TMP/probe-inrelease"
# Ranked metadata timings: fastest candidate first, no fourth domestic vendor.
mirror_time() {
    case "$1" in *tsinghua*) echo 0.3;; *aliyun*) echo 0.1;; *tencent*) echo 0.2;; *) return 1;; esac
}
mkdir "$TMP/rank"
rank_apt_mirrors "$TMP/rank" > "$TMP/ranked"
eq "$(head -n1 "$TMP/ranked")" https://mirrors.aliyun.com/ubuntu 'ranked mirror'
eq "$(wc -l < "$TMP/ranked" | tr -d ' ')" 3 'candidate count'
# Test actual download result parsing without network or apt execution.
(
    source "$ROOT/lib/apt.sh"
    curl() {
        local out=""
        while [ "$#" -gt 0 ]; do
            if [ "$1" = -o ]; then out="$2"; shift; fi
            shift
        done
        printf '%s\n' '-----BEGIN PGP SIGNED MESSAGE-----' 'Codename: noble' 'Architectures: amd64 arm64' > "$out"
        printf 0.125
    }
    eq "$(mirror_time https://mirror.example/test "$TMP/metadata")" 0.125 'metadata probe'
    curl() { printf 0.01; return 22; }
    if mirror_time https://mirror.example/test "$TMP/metadata" >/dev/null; then fail 'HTTP error accepted'; fi
)
# The wget fallback must refuse all redirects and cap hostile metadata output.
(
    source "$ROOT/lib/apt.sh"
    command() {
        if [[ "${1:-}" = -v && "${2:-}" = curl ]]; then return 1; fi
        builtin command "$@"
    }
    WGET_MODE=valid
    wget() {
        local output="" arg redirect_limit=0
        while [ "$#" -gt 0 ]; do
            arg=$1
            [ "$arg" = --max-redirect=0 ] && redirect_limit=1
            if [ "$arg" = -O ]; then output=$2; shift 2; continue; fi
            shift
        done
        [ "$redirect_limit" = 1 ] || fail 'APT wget must reject redirects'
        if [ "$WGET_MODE" = large ]; then
            dd if=/dev/zero of="$output" bs=1M count=6 status=none
        else
            printf '%s\n' '-----BEGIN PGP SIGNED MESSAGE-----' 'Codename: noble' 'Architectures: amd64 arm64' > "$output"
        fi
    }
    mirror_time https://mirror.example/test "$TMP/wget-metadata" >/dev/null || fail 'valid HTTPS wget metadata rejected'
    WGET_MODE=large
    if mirror_time https://mirror.example/large "$TMP/wget-large" >/dev/null 2>&1; then fail 'oversized wget metadata accepted'; fi
    [ ! -e "$TMP/wget-large" ] || fail 'oversized wget metadata was retained'
)
# Validate no original sources.list is required on Debian container images.
(
    source "$ROOT/platforms/debian.sh"
    SEC_OS_ID=debian SEC_OS_VERSION=13
    dpkg() { echo arm64; }
    platform_apt_policy
    APT_ETC="$TMP/debian-apt"
    mkdir -p "$APT_ETC/sources.list.d"
    printf 'Types: deb\nURIs: https://deb.debian.org/debian\nSuites: trixie trixie-updates\nComponents: main non-free-firmware\nSigned-By: /usr/share/keyrings/debian-archive-keyring.gpg\n' > "$APT_ETC/sources.list.d/debian.sources"
    prepare_apt_candidate "$TMP/debian-stage" https://mirrors.cloud.tencent.com/debian
    grep -q '^URIs: https://mirrors.cloud.tencent.com/debian$' "$TMP/debian-stage/etc/sources.list.d/debian.sources"
    grep -q '^Components: main non-free-firmware$' "$TMP/debian-stage/etc/sources.list.d/debian.sources"
)
# All candidates failing must leave live sources unchanged; first failing
# candidate followed by second passing candidate must commit the latter only.
(
    SEC_PLATFORM=ubuntu
    rank_apt_mirrors() { printf '%s\n' https://fast.example/ubuntu https://second.example/ubuntu; }
    validate_apt_candidate() { : > "$1/validate.log"; return 1; }
    cp "$APT_ETC/sources.list" "$TMP/before-reject"
    if apt_mirror_transaction >/dev/null 2>&1; then fail 'all invalid mirrors accepted'; fi
    cmp "$TMP/before-reject" "$APT_ETC/sources.list"
    validate_apt_candidate() {
        : > "$1/validate.log"
        grep -q 'https://second.example/ubuntu' "$1/etc/sources.list"
    }
    commit_apt_candidate() { grep -q 'https://second.example/ubuntu' "$1/etc/sources.list"; }
    apt_mirror_transaction >/dev/null
)
echo 'PASS: DEB822/list, security split, signing options, third-party preservation, rollback, Debian, metadata and candidate fallback'


source "$ROOT/lib/bbr.sh"
# Exercise real command resolution with an sbin-free PATH. These are private
# fixture executables; no host sysctl or module command can run.
(
    mkdir -p "$TMP/bbr-sbin" "$TMP/empty-path"
    printf '#!/bin/bash\nprintf "reno cubic bbr\\n"\n' > "$TMP/bbr-sbin/sysctl"
    printf '#!/bin/bash\nprintf "%%s\\n" "$1" > "$BBR_TEST_LOADED"\n' > "$TMP/bbr-sbin/modprobe"
    chmod +x "$TMP/bbr-sbin/sysctl" "$TMP/bbr-sbin/modprobe"
    export BBR_TEST_LOADED="$TMP/loaded-module"
    BBR_TOOL_PATH="$TMP/bbr-sbin"
    export PATH="$TMP/empty-path"
    eq "$(bbr_find_tool sysctl)" "$TMP/bbr-sbin/sysctl" 'sbin sysctl lookup'
    eq "$(bbr_sysctl -n net.ipv4.tcp_available_congestion_control)" 'reno cubic bbr' 'sbin sysctl invocation'
    eq "$(bbr_find_tool modprobe)" "$TMP/bbr-sbin/modprobe" 'sbin modprobe lookup'
    bbr_run_tool modprobe tcp_bbr
    eq "$PATH" "$TMP/empty-path" 'caller PATH is preserved'
    read -r loaded < "$BBR_TEST_LOADED"
    eq "$loaded" tcp_bbr 'sbin modprobe invocation'
)
echo 'PASS: sysctl and modprobe work without sbin in PATH'

(
    source "$ROOT/lib/bbr.sh"
    BBR_MODULE_ROOT="$TMP/kernel-modules" BBR_BOOT_ROOT="$TMP/kernel-boot" BBR_PROC_ROOT="$TMP/kernel-proc"
    fixture_kernel=6.1.0-fixture-amd64
    mkdir -p "$BBR_MODULE_ROOT/$fixture_kernel" "$BBR_BOOT_ROOT" "$BBR_PROC_ROOT/sys/kernel"
    tools_ready=0 files_present=1 stale_index=0 permission_denied=0 interface_error=0
    available='reno cubic' installed_tools='' apt_calls='' updates=0 repair_target=''
    uname() { printf '%s\n' "$fixture_kernel"; }
    bbr_find_tool() {
        case "$1" in
            sysctl|modprobe) [ "$tools_ready" = 1 ] || return 1;;
            apt-get|apt-cache|dpkg-query|depmod) ;;
            *) return 1;;
        esac
        printf '%s\n' "$1"
    }
    smart_install() {
        [[ ":$PATH:" == *:/usr/sbin:* && ":$PATH:" == *:/sbin:* ]] || fail 'package install lacks sbin PATH'
        installed_tools="$*"; tools_ready=1
    }
    apt_update_once() { updates=$((updates+1)); }
    bbr_run_tool() {
        case "$1" in
            sysctl)
                [ "$tools_ready" = 1 ] || return 127
                if [ "$interface_error" = 1 ]; then echo 'sysctl: permission denied on TCP interface' >&2; return 1; fi
                printf '%s\n' "$available";;
            modprobe)
                [ "$tools_ready" = 1 ] || return 127
                [ "$2" != sch_fq ] || return 0
                if [ "$permission_denied" = 1 ]; then echo 'modprobe: ERROR: Operation not permitted' >&2; return 1; fi
                if [ "$2" = tcp_bbr ] && [ "$files_present" = 1 ]; then available='reno cubic bbr'; return 0; fi
                echo "modprobe: FATAL: Module $2 not found in directory $BBR_MODULE_ROOT/$fixture_kernel" >&2
                return 1;;
            depmod) [ "$stale_index" != 1 ] || files_present=1;;
            apt-cache)
                if [ "$3" = "$repair_target" ]; then printf '  Candidate: 1.0\n'; else printf '  Candidate: (none)\n'; fi;;
            dpkg-query) printf 'install ok installed';;
            apt-get)
                [[ ":$PATH:" == *:/usr/sbin:* && ":$PATH:" == *:/sbin:* ]] || fail 'kernel package install lacks sbin PATH'
                apt_calls="$apt_calls $*"
                [ "${*: -1}" != "$repair_target" ] || files_present=1;;
            *) fail "unexpected BBR tool: $*";;
        esac
    }
    SEC_PLATFORM=debian
    prepare_bbr_kernel
    eq "$installed_tools" 'procps kmod' 'minimal image dependencies'
    eq "$apt_calls" '' 'loaded BBR needs no kernel package'
    eq "$(available_bbr_variants)" bbr 'registration after module load'
    for spec in 'debian 12 6.1.0-fixture-amd64' 'debian 13 6.12.0-fixture-amd64' 'ubuntu 24.04 6.8.0-fixture-generic'; do
        read -r SEC_PLATFORM SEC_OS_VERSION fixture_kernel <<< "$spec"
        mkdir -p "$BBR_MODULE_ROOT/$fixture_kernel"
        available='reno cubic' files_present=0 apt_calls='' updates=0
        if [ "$SEC_PLATFORM" = debian ]; then repair_target="linux-image-$fixture_kernel"
        else repair_target="linux-modules-extra-$fixture_kernel"; fi
        prepare_bbr_kernel
        eq "$(available_bbr_variants)" bbr 'registered after exact ABI repair'
        eq "$updates" 1 'APT index refresh before module repair'
        case "$apt_calls" in *"install -y --no-install-recommends --reinstall $repair_target") ;; *) fail 'wrong kernel repair package';; esac
        case "$apt_calls" in *linux-image-amd64*|*linux-generic*) fail 'kernel metapackage installed';; esac
    done
    available='reno cubic' files_present=0 stale_index=1 apt_calls=''
    prepare_bbr_kernel
    eq "$apt_calls" '' 'stale depmod index repaired without package installation'
    available='reno cubic' files_present=0 stale_index=0 permission_denied=1 apt_calls=''
    if prepare_bbr_kernel > "$TMP/bbr-permission.log" 2>&1; then fail 'module privilege failure accepted'; fi
    eq "$apt_calls" '' 'permission failure does not reinstall modules'
    grep -q 'Operation not permitted' "$TMP/bbr-permission.log" || fail 'actual module error lost'
    permission_denied=0
    printf '# CONFIG_TCP_CONG_BBR is not set\n' > "$BBR_BOOT_ROOT/config-$fixture_kernel"
    if prepare_bbr_kernel > "$TMP/bbr-config.log" 2>&1; then fail 'explicitly disabled BBR accepted'; fi
    grep -q '未编译 CONFIG_TCP_CONG_BBR' "$TMP/bbr-config.log" || fail 'kernel config diagnostic missing'
    eq "$apt_calls" '' 'disabled kernel does not reinstall modules'
    rm -f "$BBR_BOOT_ROOT/config-$fixture_kernel"
    printf '1\n' > "$BBR_PROC_ROOT/sys/kernel/modules_disabled"
    if prepare_bbr_kernel > "$TMP/bbr-disabled.log" 2>&1; then fail 'module load lockdown accepted'; fi
    grep -q 'modules_disabled=1' "$TMP/bbr-disabled.log" || fail 'module lockdown diagnostic missing'
    eq "$apt_calls" '' 'module lockdown does not reinstall modules'
    rm -f "$BBR_PROC_ROOT/sys/kernel/modules_disabled"
    repair_target=''
    if prepare_bbr_kernel > "$TMP/bbr-no-candidate.log" 2>&1; then fail 'missing exact ABI candidate accepted'; fi
    eq "$apt_calls" '' 'no current ABI candidate does not install another kernel'
    interface_error=1
    if prepare_bbr_kernel > "$TMP/bbr-interface.log" 2>&1; then fail 'unreadable TCP interface accepted'; fi
    grep -q 'sysctl: permission denied on TCP interface' "$TMP/bbr-interface.log" || fail 'actual interface error lost'
    eq "$apt_calls" '' 'unreadable TCP interface does not reinstall modules'
)
echo 'PASS: minimal-image dependencies, Debian 12/13 exact ABI repair, Ubuntu extra, depmod and actionable failures'

BBR_SYSCTL_FILE="$TMP/sysctl/bbr.conf"
BBR_BACKUP_ROOT="$TMP/bbr-backups"
BBR_MODULE_ROOT="$TMP/no-live-modules" BBR_BOOT_ROOT="$TMP/no-live-boot" BBR_PROC_ROOT="$TMP/no-live-proc"
SEC_PLATFORM="test"
bbr_find_tool() { printf '%s\n' "$1"; }
state_algo=cubic state_qdisc=pfifo_fast available='reno cubic' failure=0 conflict=0 container=none
sysctl() {
    case "$*" in
        '-n net.ipv4.tcp_available_congestion_control') echo "$available";;
        '-n net.ipv4.tcp_congestion_control') echo "$state_algo";;
        '-n net.core.default_qdisc') echo "$state_qdisc";;
        '-w net.core.default_qdisc='*) state_qdisc=${2#*=};;
        '-w net.ipv4.tcp_congestion_control='*)
            if [ "$failure" = 1 ] && [[ "$2" == *=bbr* ]]; then return 1; fi
            state_algo=${2#*=};;
        *) fail "unexpected sysctl: $*";;
    esac
}
systemd-detect-virt() { echo "$container"; }
load_installed_bbr_modules() { available='reno cubic bbr bbr2 bbr3'; }
bbr_persistence_conflicts() { [ "$conflict" = 1 ]; }
enable_bbr_auto <<< 'ENABLE BBR'
eq "$state_algo" bbr3 'preferred registered algorithm'
eq "$state_qdisc" fq 'qdisc'
grep -q '= bbr3$' "$BBR_SYSCTL_FILE"
state_algo=bbr
eq "$(choose_bbr_algorithm)" bbr 'preserve current generic bbr which may be v3'
state_algo=cubic state_qdisc=pfifo_fast failure=1
cp "$BBR_SYSCTL_FILE" "$TMP/old-bbr"
if enable_bbr_auto <<< 'ENABLE BBR' >/dev/null 2>&1; then fail 'failed sysctl accepted'; fi
eq "$state_algo" cubic 'runtime algo rollback'
eq "$state_qdisc" pfifo_fast 'runtime qdisc rollback'
cmp "$TMP/old-bbr" "$BBR_SYSCTL_FILE"
printf '# local policy\n' > "$BBR_SYSCTL_FILE"
if enable_bbr_auto <<< 'ENABLE BBR' >/dev/null 2>&1; then fail 'BBR overwrote admin configuration'; fi
grep -Fxq '# local policy' "$BBR_SYSCTL_FILE"
cp "$TMP/old-bbr" "$BBR_SYSCTL_FILE"
failure=0 conflict=1
if enable_bbr_auto <<< 'ENABLE BBR' >/dev/null 2>&1; then fail 'conflict accepted'; fi
eq "$state_algo" cubic 'conflict no change'
conflict=0 container=docker
if enable_bbr_auto <<< 'ENABLE BBR' >/dev/null 2>&1; then fail 'container accepted'; fi
container=none
load_installed_bbr_modules() { available='reno cubic'; }
if enable_bbr_auto <<< 'ENABLE BBR' >/dev/null 2>&1; then fail 'missing BBR accepted'; fi
echo 'PASS: BBR module discovery, selection, persistence, rollback, conflicts, container and unavailable kernel'

# Installer downloads only the adapter chosen by OS detection.
(
    set +e
    source "$ROOT/install.sh"
    set -e
    cd "$ROOT"
    detect_platform() { SEC_PLATFORM=ubuntu; }
    # download_module reloads platform helper; mock source only for that helper.
    source() { if [ "$1" != ./lib/platform.sh ]; then builtin source "$@"; fi; }
    download_script() { printf '%s\n' "$1" >> "$TMP/downloaded"; }
    download_module system-hardening.sh
    grep -qx platforms/ubuntu.sh "$TMP/downloaded"
    if grep -qE 'platforms/(debian|rhel)' "$TMP/downloaded"; then fail 'unneeded adapter downloaded'; fi
)
echo 'PASS: installer downloads the selected adapter only'
for f in "$ROOT"/*.sh "$ROOT"/lib/*.sh "$ROOT"/platforms/*.sh "$ROOT"/tests/*.sh; do bash -n "$f"; done
awk -f "$ROOT/lib/apt-rewrite.awk" /dev/null
echo 'All platform/APT/BBR tests passed.'
