#!/usr/bin/env bash
# <SEC_SCRIPT_MARKER_v2.3>
# WARP 安装与 GitHub 加速源管理

export LC_ALL=C
export DEBIAN_FRONTEND=noninteractive
export UCF_FORCE_CONFFOLD=1

trap 'echo -e "\n\033[33m[用户强制终止]\033[0m"; exit 1' INT

[ "${USE_EMOJI:-}" == "" ] && { [[ "${LANG:-}" =~ "UTF-8" ]] && USE_EMOJI="1" || USE_EMOJI="0"; }
RED=$(printf '\033[31m'); GREEN=$(printf '\033[32m'); YELLOW=$(printf '\033[33m')
CYAN=$(printf '\033[36m'); GREY=$(printf '\033[90m'); RESET=$(printf '\033[0m'); BOLD=$(printf '\033[1m')
I_OK=$([ "$USE_EMOJI" == "1" ] && echo "✓" || echo "[OK]")
I_FAIL=$([ "$USE_EMOJI" == "1" ] && echo "✗" || echo "[FAIL]")
I_INFO=$([ "$USE_EMOJI" == "1" ] && echo "»" || echo "[i]")

ui_line() { echo -e "${GREY}--------------------------------------------------------------------------------${RESET}"; }

ui_info() { echo -e "${CYAN}${I_INFO} $*${RESET}"; }
ui_ok()   { echo -e "${GREEN}${I_OK} $*${RESET}"; }
ui_warn() { echo -e "${YELLOW}[!] $*${RESET}"; }
ui_fail() { echo -e "${RED}${I_FAIL} $*${RESET}"; }

SEC_GITHUB_ACCEL_DIR="${SEC_GITHUB_ACCEL_DIR:-/etc/sec-toolbox}"
SEC_GITHUB_ACCEL_FILE="${SEC_GITHUB_ACCEL_FILE:-$SEC_GITHUB_ACCEL_DIR/github-mirrors}"
WARP_APT_KEYRING="${WARP_APT_KEYRING:-/usr/share/keyrings/cloudflare-warp-archive-keyring.gpg}"
WARP_APT_REPO_FILE="${WARP_APT_REPO_FILE:-/etc/apt/sources.list.d/cloudflare-client.list}"
WARP_LOCK_FILE="${WARP_LOCK_FILE:-/run/lock/sec-toolbox-warp.lock}"
warp_read_os_release() { . /etc/os-release; }

# 推荐的 GitHub 加速镜像列表（可被覆盖）
SEC_GITHUB_MIRRORS_DEFAULT=(
    "https://gh-proxy.org/https://raw.githubusercontent.com"
    "https://cdn.gh-proxy.org/https://raw.githubusercontent.com"
    "https://gh-proxy.com/https://raw.githubusercontent.com"
    "https://ghproxy.net/https://raw.githubusercontent.com"
    "https://ghfast.top/https://raw.githubusercontent.com"
)

write_mirror_list() {
    local tmp
    [ ! -L "$SEC_GITHUB_ACCEL_DIR" ] && [ ! -L "$SEC_GITHUB_ACCEL_FILE" ] || return 1
    mkdir -p -- "$SEC_GITHUB_ACCEL_DIR" || return 1
    tmp=$(mktemp "${SEC_GITHUB_ACCEL_FILE}.XXXXXX") || return 1
    if ! printf '%s\n' "${SEC_GITHUB_MIRRORS_DEFAULT[@]}" > "$tmp" ||
       ! chmod 0644 "$tmp" || ! mv -fT -- "$tmp" "$SEC_GITHUB_ACCEL_FILE"; then
        rm -f -- "$tmp"
        return 1
    fi
}

show_mirrors() {
    ui_info "当前 GitHub 加速源 (${SEC_GITHUB_ACCEL_FILE}):"
    if [ ! -f "$SEC_GITHUB_ACCEL_FILE" ]; then
        ui_warn "未配置；安装器直接访问 GitHub。可选加速源如下。"
        local m
        for m in "${SEC_GITHUB_MIRRORS_DEFAULT[@]}"; do echo "  - $m"; done
    else
        nl -ba "$SEC_GITHUB_ACCEL_FILE"
    fi
}

probe_mirror() {
    # 测试实际 raw 文件，而非通常返回 400/404 的 raw 服务根路径。
    local m="${1%/}/git/git/master/README.md" code=0 start end start_seconds elapsed
    if command -v curl >/dev/null 2>&1; then
        elapsed=$(curl -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 3 --max-time 8 \
            -o /dev/null -w '%{time_total}' "$m" 2>/dev/null) || code=$?
    elif command -v wget >/dev/null 2>&1; then
        start=$(date +%s%N 2>/dev/null)
        start_seconds=$SECONDS
        wget -q --https-only --max-redirect=0 --spider --timeout=5 --tries=1 "$m" >/dev/null 2>&1 || code=$?
        end=$(date +%s%N 2>/dev/null)
        if [[ "$start" =~ ^[0-9]{16,}$ && "$end" =~ ^[0-9]{16,}$ ]]; then
            elapsed=$(awk -v start="$start" -v end="$end" 'BEGIN { printf "%.3f", (end-start)/1000000000 }')
        else
            # Fall back for non-GNU date implementations.
            elapsed=$((SECONDS-start_seconds))
        fi
    else
        return 1
    fi
    [ "$code" = 0 ] || return 1
    [[ "${elapsed:-}" =~ ^[0-9]+([.][0-9]+)?$ ]] || return 1
    MIRROR_PROBE_SECONDS=$elapsed
    return 0
}

auto_pick_mirror() {
    ui_info "正在测速全部候选镜像..."
    local best="" m best_time ranking
    ranking=$(mktemp) || return 1
    for m in "${SEC_GITHUB_MIRRORS_DEFAULT[@]}"; do
        if probe_mirror "$m"; then
            printf '%s %s\n' "$MIRROR_PROBE_SECONDS" "$m" >> "$ranking"
            ui_ok "可用: $m (${MIRROR_PROBE_SECONDS}s)"
        else
            ui_warn "不可用: $m"
        fi
    done
    best=$(sort -n "$ranking" | awk 'NR==1 { sub(/^[^ ]+[[:space:]]+/, ""); print }')
    best_time=$(sort -n "$ranking" | awk 'NR==1 { print $1 }')
    rm -f -- "$ranking"
    if [ -n "$best" ]; then
        local -a ordered=("$best")
        for m in "${SEC_GITHUB_MIRRORS_DEFAULT[@]}"; do
            [ "$m" = "$best" ] || ordered+=("$m")
        done
        SEC_GITHUB_MIRRORS_DEFAULT=("${ordered[@]}")
        write_mirror_list || return 1
        ui_ok "最快候选约 ${best_time}s，已写入加速源列表 (${SEC_GITHUB_ACCEL_FILE})。"
        return 0
    fi
    ui_fail "所有候选镜像均不可用，请检查网络或稍后重试。"
    return 1
}

add_custom_mirror() {
    local m
    local -a SEC_GITHUB_MIRRORS_DEFAULT=()
    read -rp "请输入镜像 URL (例如 https://gh-proxy.org/https://raw.githubusercontent.com): " m || return 1
    [ -z "$m" ] && { ui_warn "已取消。"; return 1; }
    [[ "$m" =~ ^https://[a-zA-Z0-9.-]+(:[0-9]{1,5})?(/[a-zA-Z0-9./:_-]*)?$ ]] || {
        ui_fail '只接受不含凭据和查询参数的 HTTPS 加速源。'; return 1
    }
    SEC_GITHUB_MIRRORS_DEFAULT=("${m%/}")
    if [ -e "$SEC_GITHUB_ACCEL_FILE" ]; then
        [ -f "$SEC_GITHUB_ACCEL_FILE" ] && [ ! -L "$SEC_GITHUB_ACCEL_FILE" ] || return 1
        local previous
        while IFS= read -r previous || [ -n "$previous" ]; do
            [ -z "$previous" ] || [ "${previous%/}" = "${m%/}" ] || SEC_GITHUB_MIRRORS_DEFAULT+=("$previous")
        done < "$SEC_GITHUB_ACCEL_FILE"
    fi
    write_mirror_list || return 1
    ui_ok "已设为首选加速源: $m"
}

WARP_BIN=""

detect_warp() {
    command -v warp-cli >/dev/null 2>&1 && WARP_BIN="warp-cli" && return 0
    command -v warp-go >/dev/null 2>&1 && WARP_BIN="warp-go" && return 0
    [ -x /usr/bin/warp-cli ] && WARP_BIN="/usr/bin/warp-cli" && return 0
    [ -x /usr/local/bin/warp-cli ] && WARP_BIN="/usr/local/bin/warp-cli" && return 0
    [ -x /usr/local/bin/warp-go ] && WARP_BIN="/usr/local/bin/warp-go" && return 0
    return 1
}

warp_install_official() (
    ui_info "添加 Cloudflare 官方 APT 源..."
    command -v apt-get >/dev/null 2>&1 || { ui_fail "未找到 apt-get。"; return 1; }
    command -v gpg >/dev/null 2>&1 || { ui_fail "缺少 gpg，请先安装 gnupg。"; return 1; }
    command -v flock >/dev/null 2>&1 || { ui_fail "缺少 flock，请先安装 util-linux。"; return 1; }
    # 官方源的 suite 是发行版代号 (bookworm/noble 等)，不是 debian/ubuntu。
    warp_read_os_release || { ui_fail "无法读取系统发行版信息。"; return 1; }
    case "${ID:-}" in
        debian|ubuntu) ;;
        *) ui_fail "当前系统非 Debian/Ubuntu，无法通过 APT 安装官方 WARP。"; return 1 ;;
    esac
    local codename="${VERSION_CODENAME:-${UBUNTU_CODENAME:-}}"
    [[ "$codename" =~ ^[a-z][a-z0-9-]*$ ]] || { ui_fail "无法识别发行版代号。"; return 1; }
    [ ! -L "$WARP_LOCK_FILE" ] && { [ ! -e "$WARP_LOCK_FILE" ] || [ -f "$WARP_LOCK_FILE" ]; } || {
        ui_fail "WARP 安装锁路径不安全，已停止。"
        return 1
    }
    exec 8>"$WARP_LOCK_FILE" || return 1
    flock -n 8 || { ui_warn "已有 WARP 安装正在运行，请稍后重试。"; return 1; }
    local keyring="$WARP_APT_KEYRING" tmp
    local repo="$WARP_APT_REPO_FILE" keep=0
    if [ -e "$repo" ] || [ -L "$repo" ] || [ -e "$keyring" ] || [ -L "$keyring" ]; then
        ui_fail "已存在 Cloudflare 仓库或密钥，请先核对，未覆盖。"; return 1
    fi
    tmp=$(mktemp -d) || return 1
    trap 'rm -rf -- "$tmp"' EXIT
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 5 --max-time 30 -o "$tmp/pubkey" https://pkg.cloudflareclient.com/pubkey.gpg || return 1
    elif command -v wget >/dev/null 2>&1; then
        wget -q --https-only --max-redirect=0 --timeout=10 --tries=1 -O "$tmp/pubkey" https://pkg.cloudflareclient.com/pubkey.gpg || return 1
    else
        ui_fail "需要 curl 或 wget 下载 Cloudflare 签名密钥。"
        return 1
    fi
    # 官方下载是 ASCII armor，必须转换后才能作为 .gpg keyring 使用。
    gpg --batch --yes --dearmor --output "$tmp/keyring.gpg" "$tmp/pubkey" || return 1
    trap 'if [ "$keep" = 0 ]; then rm -f -- "$repo" "$keyring"; fi; rm -rf -- "$tmp"' EXIT
    install -m 0644 "$tmp/keyring.gpg" "$keyring" || return 1
    printf 'deb [signed-by=%s] https://pkg.cloudflareclient.com/ %s main\n' "$keyring" "$codename" \
        > "$repo" || return 1
    apt-get update -o APT::Update::Error-Mode=any -o Acquire::Retries=2 || return 1
    apt-get install -y --no-remove cloudflare-warp || {
        ui_fail "官方 WARP 安装失败，请检查该发行版代号是否受支持。"
        return 1
    }
    # Retain only a repository that installed the package successfully; the
    # EXIT trap removes our new source/keyring on every earlier failure.
    keep=1
    detect_warp
)

warp_install() {
    if detect_warp; then
        ui_ok "已检测到 WARP 客户端: $WARP_BIN"
        return 0
    fi
    echo "选择 WARP 客户端:"
    echo "  [1] 官方 cloudflare-warp (需要注册/登录)"
    echo "  [2] 跳过安装"
    read -r wchoice || return 1
    case "$wchoice" in
        1) warp_install_official ;;
        2) ui_warn "已跳过 WARP 安装。"; return 1 ;;
        *) ui_warn "无效选择，已跳过。"; return 1 ;;
    esac
}

warp_status() {
    if detect_warp; then
        ui_info "客户端: $WARP_BIN"
        case "$WARP_BIN" in
            *warp-cli*) (set -o pipefail; "$WARP_BIN" status 2>/dev/null | sed -n '1,5p') || ui_warn "无法读取状态。" ;;
            *warp-go)   ui_info "warp-go 运行后由用户自管。" ;;
        esac
    else
        ui_warn "未安装 WARP 客户端。"
    fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
[ "$(id -u)" -eq 0 ] || { ui_fail "请以 root 运行本脚本。"; exit 1; }
while true; do
    clear
    echo -e "${BOLD}${CYAN}WARP + GitHub 加速源 自动配置中心${RESET}"
    ui_line
    ui_warn "加速源能改变下载的脚本内容。请只选用你信任的服务。"
    echo " [1] 配置 GitHub 加速源 (默认列表)"
    echo " [2] 自动测速并写入加速源"
    echo " [3] 设置首选自定义加速源"
    echo " [4] 查看当前加速源"
    echo " [5] 安装 WARP 官方客户端"
    echo " [6] 查看 WARP 状态"
    ui_line
    echo " [q] 返回主菜单"
    ui_line
    if ! IFS= read -r v5_choice; then
        clear 2>/dev/null || true
        exit 0
    fi
    case "$v5_choice" in
        1) write_mirror_list && ui_ok "已写入默认加速源列表 (${SEC_GITHUB_ACCEL_FILE})。"; sleep 1 ;;
        2) auto_pick_mirror; sleep 1 ;;
        3) add_custom_mirror; sleep 1 ;;
        4) show_mirrors; echo; echo "按任意键返回..."; read -n 1 -s -r ;;
        5) warp_install; sleep 1 ;;
        6) warp_status; sleep 1 ;;
        q|Q) exit 0 ;;
        *) ui_warn "无效选择"; sleep 1 ;;
    esac
done

fi
