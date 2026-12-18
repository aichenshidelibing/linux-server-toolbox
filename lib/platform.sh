#!/usr/bin/env bash
# <SEC_SCRIPT_MARKER_v2.3>
# Detect by explicit distribution ID; never treat an arbitrary derivative as Debian.
detect_platform() {
    local release_file="${1:-/etc/os-release}" line key value major ubuntu_codename=''
    SEC_OS_ID='' SEC_OS_VERSION='' SEC_OS_CODENAME='' SEC_PLATFORM='' SEC_ARCH=''
    [ -r "$release_file" ] || { echo '无法读取 os-release。' >&2; return 1; }
    # Only these four identifiers are needed. Do not execute os-release as shell code.
    while IFS= read -r line || [ -n "$line" ]; do
        [[ "$line" =~ ^[[:space:]]*(ID|VERSION_ID|VERSION_CODENAME|UBUNTU_CODENAME)=(.*)$ ]] || continue
        key=${BASH_REMATCH[1]}
        value=${BASH_REMATCH[2]}
        value=${value%"${value##*[![:space:]]}"}
        if [[ "$value" == \"*\" || "$value" == \'*\' ]]; then
            value=${value:1:${#value}-2}
        fi
        [[ "$value" =~ ^[a-z0-9._-]*$ ]] || return 1
        case "$key" in
            ID) SEC_OS_ID=$value ;;
            VERSION_ID) SEC_OS_VERSION=$value ;;
            VERSION_CODENAME) SEC_OS_CODENAME=$value ;;
            UBUNTU_CODENAME) ubuntu_codename=$value ;;
        esac
    done < "$release_file" || return 1
    SEC_OS_CODENAME=${SEC_OS_CODENAME:-$ubuntu_codename}
    [[ "$SEC_OS_VERSION" =~ ^[0-9]+([.][0-9]+)*$ ]] || return 1
    major=${SEC_OS_VERSION%%.*}
    case "$SEC_OS_ID:$SEC_OS_VERSION" in
        debian:11|debian:12|debian:13) SEC_PLATFORM=debian ;;
        ubuntu:20.04|ubuntu:22.04|ubuntu:24.04|ubuntu:26.04) SEC_PLATFORM=ubuntu ;;
        rocky:*|almalinux:*|rhel:*|centos:9|centos:10)
            case "$major" in 8|9|10) SEC_PLATFORM=rhel;; *) return 1;; esac ;;
        *) echo "尚未适配系统: $SEC_OS_ID $SEC_OS_VERSION；拒绝套用其他发行版的软件源。" >&2; return 1 ;;
    esac
    SEC_ARCH=$(uname -m) || return 1
    export SEC_PLATFORM SEC_OS_ID SEC_OS_VERSION SEC_OS_CODENAME SEC_ARCH
}
platform_check_apt_policy() {
    local codename=$1 arch=$2 repo=$3 official=$4 security=$5
    # Never mix a release's package sources with a different OS codename.
    [[ -z "${SEC_OS_CODENAME:-}" || "$SEC_OS_CODENAME" == "$codename" ]] &&
        [[ "$arch" =~ ^[a-z0-9]+$ && "$official" == https://*/"$repo" ]] &&
        [[ "$security" == https://*/"$repo" || "$security" == https://*/"$repo"-security ]]
}
load_platform_adapter() {
    local base="$1"
    detect_platform "${2:-/etc/os-release}" || return 1
    [ -f "$base/platforms/$SEC_PLATFORM.sh" ] || {
        echo "缺少 $SEC_PLATFORM 适配文件，请从 install.sh 更新基础加固模块。" >&2; return 1;
    }
    # shellcheck source=/dev/null
    source "$base/platforms/$SEC_PLATFORM.sh"
}
