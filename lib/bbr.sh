#!/usr/bin/env bash
# <SEC_SCRIPT_MARKER_v2.3>
# Adaptive BBR enablement only: no third-party kernel download or reboot.
BBR_SYSCTL_FILE="${BBR_SYSCTL_FILE:-/etc/sysctl.d/99-zz-sec-toolbox-bbr.conf}"
BBR_BACKUP_ROOT="${BBR_BACKUP_ROOT:-/var/backups/sec-toolbox/bbr}"
BBR_TOOL_PATH="${BBR_TOOL_PATH:-/usr/sbin:/sbin:/usr/bin:/bin}"
BBR_MODULE_ROOT="${BBR_MODULE_ROOT:-/lib/modules}"
BBR_BOOT_ROOT="${BBR_BOOT_ROOT:-/boot}"
BBR_PROC_ROOT="${BBR_PROC_ROOT:-/proc}"

# Non-login root shells can omit sbin. Resolve only the required tools.
bbr_find_tool() {
    local name="$1" directory candidate
    if command -v "$name" >/dev/null 2>&1; then command -v "$name"; return 0; fi
    local -a directories
    IFS=: read -r -a directories <<< "$BBR_TOOL_PATH"
    for directory in "${directories[@]}"; do
        [ -n "$directory" ] || continue
        candidate="$directory/$name"
        [ ! -x "$candidate" ] || { printf '%s\n' "$candidate"; return 0; }
    done
    return 1
}
bbr_run_tool() {
    local tool
    tool=$(bbr_find_tool "$1") || { printf '找不到命令: %s\n' "$1" >&2; return 127; }
    shift
    local -x PATH="${PATH:-/usr/bin:/bin}:/usr/sbin:/sbin"
    "$tool" "$@"
}
bbr_sysctl() { bbr_run_tool sysctl "$@"; }

bbr_install_tools() {
    [ "$#" -gt 0 ] || return 0
    local -x PATH="${PATH:-/usr/bin:/bin}:/usr/sbin:/sbin"
    case "${SEC_PLATFORM:-}" in debian|ubuntu) ;; *) ui_fail "缺少工具 $*；请通过本发行版包管理器安装后重试。"; return 1;; esac
    ui_info "安装 BBR 所需工具包: $*"
    if declare -F smart_install >/dev/null; then
        smart_install "$@" || return 1
    else
        bbr_run_tool apt-get update && bbr_run_tool apt-get install -y --no-install-recommends "$@" || return 1
    fi
    hash -r
}

bbr_kernel_config() {
    local kernel file
    kernel=$(uname -r) || return 1
    for file in "$BBR_BOOT_ROOT/config-$kernel" "$BBR_MODULE_ROOT/$kernel/config"; do
        [ -r "$file" ] || continue
        sed -n -e 's/^CONFIG_TCP_CONG_BBR=//p' -e '/^# CONFIG_TCP_CONG_BBR is not set$/s/.*/n/p' "$file"
        return 0
    done
    if [ -r "$BBR_PROC_ROOT/config.gz" ] && bbr_find_tool gzip >/dev/null; then
        bbr_run_tool gzip -cd "$BBR_PROC_ROOT/config.gz" | sed -n -e 's/^CONFIG_TCP_CONG_BBR=//p' -e '/^# CONFIG_TCP_CONG_BBR is not set$/s/.*/n/p'
    fi
}

bbr_explain_unavailable() {
    local kernel config
    kernel=$(uname -r)
    config=$(bbr_kernel_config || true)
    if [ "$config" = n ]; then
        ui_fail "运行中的内核 $kernel 明确未编译 CONFIG_TCP_CONG_BBR；发行版版本不能代替内核能力。"
    elif [ "$(cat "$BBR_PROC_ROOT/sys/kernel/modules_disabled" 2>/dev/null)" = 1 ]; then
        ui_fail "运行中的内核已禁止加载模块 (kernel.modules_disabled=1)，本次无法加载 BBR。"
    elif [ ! -d "$BBR_MODULE_ROOT/$kernel" ]; then
        ui_fail "缺少运行中内核 $kernel 的模块目录 $BBR_MODULE_ROOT/$kernel；可能升级后尚未启动对应内核。"
    else
        ui_fail "BBR 尚未注册；需检查当前内核模块、加载权限或签名，不能据此认定 Debian/Ubuntu 不支持。"
    fi
    [ -z "${BBR_MODULE_ERROR:-}" ] || printf '%s\n' "$BBR_MODULE_ERROR" >&2
    ui_warn "不会安装其他版本内核或自动重启；请根据上面的实际原因处理。"
}

# Repair only exact packages for the running ABI; never install a kernel
# metapackage or infer a newer kernel from the distribution version.
bbr_repair_current_modules() {
    local kernel package candidate installed
    local -x PATH="${PATH:-/usr/bin:/bin}:/usr/sbin:/sbin"
    local -a packages=() reinstall=()
    case "${SEC_PLATFORM:-}" in debian|ubuntu) ;; *) return 1;; esac
    [ "$(bbr_kernel_config || true)" != n ] || return 1
    [ "$(cat "$BBR_PROC_ROOT/sys/kernel/modules_disabled" 2>/dev/null)" != 1 ] || return 1
    # A reinstall cannot repair signature or privilege failures.
    if grep -Eiq 'operation not permitted|permission denied|key was rejected|required key not available|invalid module format|exec format error' <<< "${BBR_MODULE_ERROR:-}"; then return 1; fi
    kernel=$(uname -r) || return 1
    [[ "$kernel" =~ ^[0-9][a-zA-Z0-9.+_-]*$ ]] || return 1
    if [ "$SEC_PLATFORM" = debian ]; then
        packages=("linux-image-$kernel")
    else
        packages=("linux-modules-$kernel" "linux-modules-extra-$kernel")
    fi
    bbr_find_tool apt-cache >/dev/null && bbr_find_tool apt-get >/dev/null || return 1
    if declare -F apt_update_once >/dev/null; then apt_update_once || return 1
    else bbr_run_tool apt-get update || return 1; fi
    for package in "${packages[@]}"; do
        candidate=$(LC_ALL=C bbr_run_tool apt-cache policy "$package" 2>/dev/null | awk '$1=="Candidate:" {print $2; exit}')
        [ -n "$candidate" ] && [ "$candidate" != '(none)' ] || continue
        installed=$(bbr_run_tool dpkg-query -W -f='${Status}' "$package" 2>/dev/null || true)
        ui_warn "将通过 APT 修复运行中内核的精确包 $package；保留 APT 的包签名验证。"
        reinstall=()
        [ "$installed" != 'install ok installed' ] || reinstall=(--reinstall)
        bbr_run_tool apt-get install -y --no-install-recommends "${reinstall[@]}" "$package" || return 1
        bbr_find_tool depmod >/dev/null && bbr_run_tool depmod -a "$kernel" || true
        load_installed_bbr_modules || return 1
        bbr_available && return 0
    done
    return 1
}

prepare_bbr_kernel() {
    local kernel read_error
    local -a packages=()
    bbr_find_tool sysctl >/dev/null || packages+=(procps)
    bbr_find_tool modprobe >/dev/null || { bbr_available || packages+=(kmod); }
    bbr_install_tools "${packages[@]}" || return 1
    bbr_find_tool sysctl >/dev/null || { ui_fail 'procps 安装后仍找不到 sysctl，请检查安装日志。'; return 1; }
    if ! read_error=$(bbr_sysctl -n net.ipv4.tcp_available_congestion_control 2>&1); then
        ui_fail "无法读取内核 TCP 算法接口，请检查 procfs 和权限: $read_error"
        return 1
    fi
    load_installed_bbr_modules || return 1
    if ! bbr_available; then
        kernel=$(uname -r) || return 1
        if [ -d "$BBR_MODULE_ROOT/$kernel" ] && bbr_find_tool depmod >/dev/null; then
            bbr_run_tool depmod -a "$kernel" >/dev/null 2>&1 || true
            load_installed_bbr_modules || return 1
            bbr_available && return 0
        fi
        bbr_repair_current_modules || { bbr_explain_unavailable; return 1; }
    fi
}

bbr_available_algos() {
    local algos
    algos=$(bbr_sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null) || return 1
    printf '%s\n' "$algos" | tr '[:space:]' '\n' | sed '/^$/d' | sort -u
}
available_bbr_variants() {
    local algos variant
    algos=$(bbr_available_algos) || return 1
    for variant in bbr3 bbr2 bbr; do
        if grep -Fxq "$variant" <<< "$algos"; then printf '%s\n' "$variant"; fi
    done
}
bbr_available() { [ -n "$(available_bbr_variants)" ]; }

show_bbr_status() {
    ui_info "内核: $(uname -r)；当前算法: $(bbr_sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo 未知)"
    ui_info "已注册的 BBR 算法: $(available_bbr_variants | tr '\n' ' ')"
    ui_warn "算法名 bbr 不能可靠区分 v1/v2/v3；内核版本号也不能单独证明算法代际。"
}

load_installed_bbr_modules() {
    local module log
    BBR_MODULE_ERROR=""
    if ! bbr_find_tool modprobe >/dev/null; then
        bbr_available || BBR_MODULE_ERROR='找不到 modprobe；需要 kmod 工具包，并检查 /usr/sbin 或 /sbin。'
        return 0
    fi
    log=$(mktemp) || return 1
    for module in tcp_bbr tcp_bbr2 tcp_bbr3; do
        printf '[modprobe %s]\n' "$module" >> "$log"
        LC_ALL=C bbr_run_tool modprobe "$module" >> "$log" 2>&1 || true
    done
    LC_ALL=C bbr_run_tool modprobe sch_fq >> "$log" 2>&1 || true
    BBR_MODULE_ERROR=$(tail -n 16 "$log")
    rm -f "$log"
}

choose_bbr_algorithm() {
    local current variants
    current=$(bbr_sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null) || return 1
    variants=$(available_bbr_variants)
    case "$current" in
        bbr|bbr2|bbr3) grep -Fxq "$current" <<< "$variants" && { printf '%s\n' "$current"; return 0; } ;;
    esac
    [ -n "$variants" ] || return 1
    printf '%s\n' "${variants%%$'\n'*}"
}

bbr_persistence_conflicts() {
    local variant="$1" file
    BBR_CONFLICT_FILE=""
    for file in /etc/sysctl.conf /etc/sysctl.d/*.conf /run/sysctl.d/*.conf /usr/local/lib/sysctl.d/*.conf /usr/lib/sysctl.d/*.conf; do
        [ -f "$file" ] || continue
        [ "$file" = "$BBR_SYSCTL_FILE" ] && continue
        awk -v desired="$variant" '
            /^[ \t]*[#;]/ { next }
            { line=$0; sub(/[ \t]*[#;].*/,"",line); gsub(/\//,".",line); split(line,a,"="); gsub(/[ \t]/,"",a[1]); gsub(/[ \t]/,"",a[2]); sub(/^-/,"",a[1]);
              if ((a[1]=="net.ipv4.tcp_congestion_control" && a[2]!=desired) || (a[1]=="net.core.default_qdisc" && a[2]!="fq")) bad=1 }
            END { exit !bad }
        ' "$file" && { BBR_CONFLICT_FILE="$file"; return 0; }
    done
    return 1
}

rollback_bbr() {
    local backup="$1" old_algo="$2" old_qdisc="$3" failed=0
    bbr_sysctl -w "net.ipv4.tcp_congestion_control=$old_algo" >/dev/null 2>&1 || failed=1
    bbr_sysctl -w "net.core.default_qdisc=$old_qdisc" >/dev/null 2>&1 || failed=1
    if [ -f "$backup/config" ]; then cp -p "$backup/config" "$BBR_SYSCTL_FILE" || failed=1; else rm -f "$BBR_SYSCTL_FILE" || failed=1; fi
    [ "$failed" -eq 0 ] || { ui_fail "BBR 回滚不完整，请检查 $backup。"; return 1; }
}

enable_bbr_auto() {
    local variant old_algo old_qdisc backup tmp virt="" answer runtime_error
    if bbr_find_tool systemd-detect-virt >/dev/null; then virt=$(bbr_run_tool systemd-detect-virt --container 2>/dev/null || true); fi
    if [[ -n "$virt" && "$virt" != none ]]; then
        ui_fail "检测到容器 ($virt)，拒绝修改共享内核的 BBR；请在宿主机配置。"; return 1
    fi
    show_bbr_status
    ui_warn "将加载 BBR 并设置默认算法/fq；必要时安装 procps/kmod 或修复当前内核的精确模块包，不更换内核、不重启。"
    read -rp '输入 ENABLE BBR 确认: ' answer || return 1
    [ "$answer" = 'ENABLE BBR' ] || return 1
    prepare_bbr_kernel || return 1
    variant=$(choose_bbr_algorithm) || { bbr_explain_unavailable; return 1; }
    [ ! -L "$BBR_SYSCTL_FILE" ] || { ui_fail "BBR 配置为符号链接，请手动处理。"; return 1; }
    if [ -e "$BBR_SYSCTL_FILE" ] && { [ ! -f "$BBR_SYSCTL_FILE" ] ||
       ! grep -Fxq '# Managed by sec-toolbox; bbr name is not a version guarantee.' "$BBR_SYSCTL_FILE"; }; then
        ui_fail "现有配置非本工具托管，未覆盖: $BBR_SYSCTL_FILE"
        return 1
    fi
    if bbr_persistence_conflicts "$variant"; then ui_fail "BBR 已可用，但 ${BBR_CONFLICT_FILE:-已有 sysctl 文件} 包含冲突的算法/队列设置，未覆盖该配置。"; return 1; fi
    old_algo=$(bbr_sysctl -n net.ipv4.tcp_congestion_control) || return 1
    old_qdisc=$(bbr_sysctl -n net.core.default_qdisc) || { ui_fail '无法读取默认队列接口，未修改配置；请检查内核网络调度和权限。'; return 1; }
    [ ! -L "$BBR_BACKUP_ROOT" ] || return 1
    mkdir -p "$BBR_BACKUP_ROOT" "$(dirname "$BBR_SYSCTL_FILE")" || return 1
    chmod 700 "$BBR_BACKUP_ROOT" || return 1
    backup=$(mktemp -d "$BBR_BACKUP_ROOT/bbr_$(date +%Y%m%d_%H%M%S).XXXXXX") || return 1
    printf 'algorithm=%s\nqdisc=%s\n' "$old_algo" "$old_qdisc" > "$backup/runtime" || return 1
    [ ! -e "$BBR_SYSCTL_FILE" ] || cp -p "$BBR_SYSCTL_FILE" "$backup/config" || return 1
    tmp=$(mktemp "${BBR_SYSCTL_FILE}.XXXXXX") || return 1
    if ! printf '# Managed by sec-toolbox; bbr name is not a version guarantee.\nnet.core.default_qdisc = fq\nnet.ipv4.tcp_congestion_control = %s\n' "$variant" > "$tmp" || ! chmod 644 "$tmp" || ! mv -f "$tmp" "$BBR_SYSCTL_FILE"; then rm -f "$tmp"; return 1; fi
    runtime_error="$backup/apply.log"
    if ! bbr_sysctl -w net.core.default_qdisc=fq >"$runtime_error" 2>&1 || ! bbr_sysctl -w "net.ipv4.tcp_congestion_control=$variant" >>"$runtime_error" 2>&1 || [ "$(bbr_sysctl -n net.core.default_qdisc 2>/dev/null)" != fq ] || [ "$(bbr_sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)" != "$variant" ]; then
        rollback_bbr "$backup" "$old_algo" "$old_qdisc" || return 1
        ui_fail "BBR 配置失败，已恢复原配置；实际 sysctl 错误:"
        cat "$runtime_error" >&2
        return 1
    fi
    ui_ok "已启用当前内核算法 $variant；备份: $backup"
    ui_warn "default_qdisc 只设置默认值；可用 tc -s qdisc show 检查实际队列。"
}
