#!/usr/bin/env bash
# <SEC_SCRIPT_MARKER_v2.3>
# Adaptive BBR enablement only: no third-party kernel download or reboot.
BBR_SYSCTL_FILE="${BBR_SYSCTL_FILE:-/etc/sysctl.d/99-zz-sec-toolbox-bbr.conf}"
BBR_BACKUP_ROOT="${BBR_BACKUP_ROOT:-/var/backups/sec-toolbox/bbr}"
BBR_TOOL_PATH="${BBR_TOOL_PATH:-/usr/sbin:/sbin:/usr/bin:/bin}"
BBR_MODULE_ROOT="${BBR_MODULE_ROOT:-/lib/modules}"
BBR_BOOT_ROOT="${BBR_BOOT_ROOT:-/boot}"
BBR_PROC_ROOT="${BBR_PROC_ROOT:-/proc}"
BBR_SYSCTL_DIRS="${BBR_SYSCTL_DIRS:-/etc/sysctl.d:/run/sysctl.d:/usr/local/lib/sysctl.d:/usr/lib/sysctl.d:/lib/sysctl.d}"
BBR_SYSCTL_LEGACY_FILE="${BBR_SYSCTL_LEGACY_FILE:-/etc/sysctl.conf}"
BBR_LOCK_FILE="${BBR_LOCK_FILE:-/run/lock/sec-toolbox-bbr.lock}"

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
    local variants
    ui_info "内核: $(uname -r)；当前算法: $(bbr_sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo 未知)"
    if variants=$(available_bbr_variants); then
        variants=${variants//$'\n'/ }
        ui_info "已注册的 BBR 算法: ${variants:-暂无}"
    else ui_warn '无法读取内核已注册的 TCP 算法。'; fi
    ui_warn "算法名 bbr 不能可靠区分 v1/v2/v3；内核版本号也不能单独证明算法代际。"
}

load_installed_bbr_modules() {
    local module log
    BBR_MODULE_ERROR=""
    BBR_FQ_MODULE_ERROR=""
    if ! bbr_find_tool modprobe >/dev/null; then
        BBR_FQ_MODULE_ERROR='找不到 modprobe；需要 kmod 工具包，并检查 /usr/sbin 或 /sbin。'
        bbr_available || BBR_MODULE_ERROR="$BBR_FQ_MODULE_ERROR"
        return 0
    fi
    log=$(mktemp) || return 1
    for module in tcp_bbr tcp_bbr2 tcp_bbr3; do
        printf '[modprobe %s]\n' "$module" >> "$log"
        LC_ALL=C bbr_run_tool modprobe "$module" >> "$log" 2>&1 || true
    done
    BBR_MODULE_ERROR=$(tail -n 16 "$log")
    # A built-in fq can work even when modprobe fails. Only report this
    # separately if setting the default queue actually fails.
    if ! LC_ALL=C bbr_run_tool modprobe sch_fq > "$log" 2>&1; then
        BBR_FQ_MODULE_ERROR=$(tail -n 16 "$log")
    fi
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

# Same basenames are masked by the first directory; the remaining files are
# applied in filename order. Include a planned managed file before it exists.
bbr_config_files() {
    local planned="${1:-}" directory file name
    local -a directories=()
    local -A selected=()
    IFS=: read -r -a directories <<< "$BBR_SYSCTL_DIRS"
    for directory in "${directories[@]}"; do
        [ -n "$directory" ] || continue
        for file in "$directory"/*.conf "$BBR_SYSCTL_FILE"; do
            [ "${file%/*}" = "$directory" ] || continue
            if [ ! -e "$file" ] && [ ! -L "$file" ]; then
                [ -n "$planned" ] && [ "$file" = "$BBR_SYSCTL_FILE" ] || continue
            fi
            name=${file##*/}
            [[ "$file" != *$'\n'* && "$file" != *$'\t'* ]] || return 1
            [ -z "${selected[$name]+present}" ] || continue
            selected["$name"]="$file"
        done
    done
    [ "${#selected[@]}" -gt 0 ] || return 0
    while IFS= read -r name; do printf '%s\n' "${selected[$name]}"; done < <(printf '%s\n' "${!selected[@]}" | LC_ALL=C sort)
}

bbr_read_assignments() {
    local file="$1" profile="${2:-boot}"
    # A /dev/null symlink masks a vendor file without providing assignments.
    if [ -L "$file" ] && [ "$(readlink -f -- "$file")" = /dev/null ]; then return 0; fi
    [ -f "$file" ] && [ -r "$file" ] || { printf '无法读取 sysctl 配置: %s\n' "$file" >&2; return 1; }
    LC_ALL=C awk -v profile="$profile" '
        function normalized_key(key, dot, slash, result, i, char) {
            dot=index(key,"."); slash=index(key,"/")
            # The first separator controls dot/slash swapping, just as sysctl
            # does. A dot after the first slash is a literal filename byte.
            if (dot && (!slash || dot<slash)) {
                result=""
                for (i=1; i<=length(key); i++) {
                    char=substr(key,i,1)
                    result=result (char=="." ? "/" : (char=="/" ? "." : char))
                }
                key=result
            }
            gsub(/\/+/,"/",key); sub(/^\//,"",key); sub(/\/$/,"",key)
            if (key=="net/ipv4/tcp_congestion_control") return "net.ipv4.tcp_congestion_control"
            if (key=="net/core/default_qdisc") return "net.core.default_qdisc"
            return ""
        }
        /^[ \t]*[#;]/ { next }
        {
            text=$0
            equal=index(text,"=")
            if (equal) { key=substr(text,1,equal-1); value=substr(text,equal+1) }
            else {
                # systemd negative exact matches cancel a previous assignment.
                if (profile!="boot" || text !~ /^[ \t]*-/) next
                key=text; value=""
            }
            gsub(/^[ \t]+|[ \t\r]+$/,"",key)
            gsub(/^[ \t]+|[ \t\r]+$/,"",value)
            gsub(/\t/," ",value)
            sub(/^-/ ,"",key)
            if (profile=="boot") sub(/^[ \t]+/,"",key)
            key=normalized_key(key)
            if (key=="net.ipv4.tcp_congestion_control" || key=="net.core.default_qdisc")
                printf "%s\t%s\t%s:%d\n", key,value,FILENAME,FNR
        }
    ' "$file"
}

# boot: systemd-sysctl/sysctl.d; system: procps sysctl --system additionally
# reads sysctl.conf last. Model both without ever reapplying unrelated settings.
bbr_effective_settings() {
    local profile="$1" planned="${2:-}" files file records="" part
    case "$profile" in boot|system) ;; *) return 1;; esac
    files=$(bbr_config_files "$planned") || return 1
    while IFS= read -r file; do
        [ -n "$file" ] || continue
        if [ -n "$planned" ] && [ "$file" = "$BBR_SYSCTL_FILE" ]; then
            part=$(printf 'net.core.default_qdisc\tfq\t%s:2\nnet.ipv4.tcp_congestion_control\t%s\t%s:3' "$file" "$planned" "$file")
        else
            part=$(bbr_read_assignments "$file" "$profile") || return 1
        fi
        records+="$part"$'\n'
    done <<< "$files"
    if [ "$profile" = system ] && { [ -e "$BBR_SYSCTL_LEGACY_FILE" ] || [ -L "$BBR_SYSCTL_LEGACY_FILE" ]; }; then
        part=$(bbr_read_assignments "$BBR_SYSCTL_LEGACY_FILE" system) || return 1
        records+="$part"$'\n'
    fi
    printf '%s' "$records" | awk -F '\t' '
        NF>=3 { value[$1]=$2; source[$1]=$3 }
        END {
            key="net.ipv4.tcp_congestion_control"; printf "%s\t%s\t%s\n",key,value[key],(key in source ? source[key] : "未配置")
            key="net.core.default_qdisc"; printf "%s\t%s\t%s\n",key,value[key],(key in source ? source[key] : "未配置")
        }
    '
}

bbr_persistence_conflicts() {
    local variant="$1" profile settings bad
    BBR_CONFLICT_DETAILS=""
    for profile in boot system; do
        settings=$(bbr_effective_settings "$profile" "$variant") || return 2
        bad=$(printf '%s\n' "$settings" | awk -F '\t' -v desired="$variant" '
            ($1=="net.ipv4.tcp_congestion_control" && $2!=desired) ||
            ($1=="net.core.default_qdisc" && $2!="fq") { printf "%s = %s (%s)\n",$1,($2=="" ? "未配置" : $2),$3 }
        ')
        if [ -n "$bad" ]; then
            BBR_CONFLICT_DETAILS+="[$profile] $bad"$'\n'
        fi
    done
    [ -n "$BBR_CONFLICT_DETAILS" ] || return 1
    return 0
}

bbr_settings_healthy() {
    local current qdisc variants profile settings
    current=$(bbr_sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null) || return 1
    case "$current" in bbr|bbr2|bbr3) ;; *) return 1;; esac
    variants=$(available_bbr_variants) || return 1
    grep -Fxq "$current" <<< "$variants" || return 1
    qdisc=$(bbr_sysctl -n net.core.default_qdisc 2>/dev/null) || return 1
    [ "$qdisc" = fq ] || return 1
    for profile in boot system; do
        settings=$(bbr_effective_settings "$profile") || return 1
        printf '%s\n' "$settings" | awk -F '\t' -v desired="$current" '
            $1=="net.ipv4.tcp_congestion_control" && $2==desired { cc=1 }
            $1=="net.core.default_qdisc" && $2=="fq" { fq=1 }
            END { exit !(cc && fq) }
        ' || return 1
    done
}

# Read both ends of a fresh connection without forcing TCP_CONGESTION.
# A route or application may override the default on other connections.
bbr_probe_loopback() {
    bbr_run_tool python3 -I -S - <<'PY'
import socket

def algorithm(sock):
    raw = sock.getsockopt(socket.IPPROTO_TCP, socket.TCP_CONGESTION, 16)
    return raw.split(b"\0", 1)[0].decode("ascii")

with socket.socket() as listener, socket.socket() as client:
    listener.settimeout(1)
    client.settimeout(1)
    listener.bind(("127.0.0.1", 0))
    listener.listen(1)
    client.connect(listener.getsockname())
    server, peer = listener.accept()
    with server:
        if peer != client.getsockname():
            raise SystemExit(1)
        print(algorithm(client), algorithm(server))
PY
}

bbr_report_loopback() {
    local expected="$1" result client server
    if ! bbr_find_tool python3 >/dev/null; then
        ui_warn '回环未验证，缺少可选工具 python3。'
        return 0
    fi
    if ! result=$(bbr_probe_loopback 2>/dev/null) || [[ ! "$result" =~ ^([a-zA-Z0-9_-]+)\ ([a-zA-Z0-9_-]+)$ ]]; then
        ui_warn '回环未验证，无法建立本机连接或读取 TCP 算法。请检查 lo 接口和本机回环访问权限。'
        return 0
    fi
    client="${BASH_REMATCH[1]}" server="${BASH_REMATCH[2]}"
    ui_info "本机新建 TCP 连接（127.0.0.1）发起端 $client，接收端 $server。"
    if [ -z "$expected" ]; then
        ui_warn '无法读取默认算法，未能比对回环结果。'
    elif [ "$client" != "$expected" ] || [ "$server" != "$expected" ]; then
        ui_warn "回环实测与默认算法不一致（预期 $expected），请检查本机路由是否指定了其他拥塞控制算法。"
    elif [[ "$expected" =~ ^bbr[23]?$ ]]; then
        ui_ok "回环实测通过，连接两端均使用 $expected。"
    else
        ui_warn "本机新连接使用 $expected，尚未使用 BBR。"
    fi
}

# Keep the report bounded even when a router has many route tables.
bbr_report_routes() {
    local expected="$1" family overrides
    [ -n "$expected" ] || return 0
    if ! bbr_find_tool ip >/dev/null; then
        ui_warn '缺少 ip（iproute2），未检查路由是否指定其他 TCP 算法。'
        return 0
    fi
    for family in 4 6; do
        if ! overrides=$(
            set -o pipefail
            bbr_run_tool ip "-$family" -o route show table all 2>/dev/null | awk -v expected="$expected" '
                / congctl / {
                    for (i=2; i<NF; i++) {
                        if ($i!="congctl" || $(i-1)=="dev" || $(i-1)=="table") continue
                        algo = $(i+1)=="lock" ? $(i+2) : $(i+1)
                        if (algo!="" && algo!=expected && ++n<=8) print "  " $0
                        break
                    }
                }
                END { if (n>8) printf "  ... 另有 %d 条\n", n-8 }
            '
        ); then
            ui_warn "无法检查 IPv$family 路由的 TCP 算法。"
        elif [ -n "$overrides" ]; then
            ui_warn "以下 IPv$family 路由指定了不同于默认值 $expected 的算法，匹配的连接可能受影响。"
            printf '%s\n' "$overrides"
        fi
    done
}

bbr_diagnose() {
    local profile settings current qdisc config queues
    ui_info 'BBR 检查（只读，不安装软件、不加载模块、不修改参数）'
    show_bbr_status
    config=$(bbr_kernel_config || true)
    [ -z "$config" ] || ui_info "内核 CONFIG_TCP_CONG_BBR: $config"
    current=$(bbr_sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)
    qdisc=$(bbr_sysctl -n net.core.default_qdisc 2>/dev/null || true)
    ui_info "新建 TCP 连接的默认算法: ${current:-无法读取}；默认队列: ${qdisc:-无法读取}"
    bbr_report_loopback "$current"
    bbr_report_routes "$current"
    for profile in boot system; do
        if settings=$(bbr_effective_settings "$profile"); then
            ui_info "持久配置 [$profile]（值及最终来源；boot=开机，system=sysctl --system）:"
            printf '%s\n' "$settings" | awk -F '\t' '{ printf "  %s = %s  [%s]\n",$1,($2=="" ? "未配置" : $2),$3 }'
        else
            ui_warn "无法完整读取 [$profile] 配置，请先处理上面的文件错误。"
        fi
    done
    if bbr_settings_healthy; then ui_ok 'BBR 默认算法、fq 默认值与持久配置一致。'
    else ui_warn 'BBR 运行值或持久配置尚未通过检查，可选择“启用/修复”查看原因并处理。'; fi
    if bbr_find_tool tc >/dev/null; then
        if queues=$(bbr_run_tool tc qdisc show 2>&1); then
            ui_info '实际接口队列:'
            printf '%s\n' "${queues:-未列出队列}" | awk '
                $1=="qdisc" && $4=="dev" && ($6=="root" || $6=="parent") { NF=($6=="root" ? 6 : 7) }
                { print "  " $0 }
            '
        else ui_warn "无法读取实际队列: $queues"; fi
    else ui_warn '缺少 tc（iproute2），暂时无法读取实际接口队列。'; fi
    ui_warn 'mq 多队列需看叶子队列；虚拟接口可能是 noqueue，不能仅凭根队列名称认定 BBR 失败。'
    ui_warn '默认值不追溯修改已有连接；已有监听器也可能沿用原算法。现有网卡队列不会被本工具替换。'
    return 0
}

bbr_settings_menu() {
    local choice
    while true; do
        printf '\nBBR 设置\n  1) 检查默认值、持久配置和网卡队列，实测本机新连接（只读）\n  2) 启用/修复 BBR 默认设置\n  0) 返回\n'
        read -rp '请选择: ' choice || return 0
        case "$choice" in
            1) bbr_diagnose ;;
            2) enable_bbr_auto || true ;;
            0|q|Q) return 0 ;;
            *) ui_warn '请输入 1、2 或 0。' ;;
        esac
    done
}

rollback_bbr() {
    local backup="$1" old_algo="$2" old_qdisc="$3" stage="${4:-config}" failed=0 restore_tmp=""
    if [ "$stage" != qdisc ]; then
        bbr_sysctl -w "net.ipv4.tcp_congestion_control=$old_algo" >/dev/null 2>&1 || failed=1
        [ "$(bbr_sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)" = "$old_algo" ] || failed=1
    fi
    bbr_sysctl -w "net.core.default_qdisc=$old_qdisc" >/dev/null 2>&1 || failed=1
    [ "$(bbr_sysctl -n net.core.default_qdisc 2>/dev/null)" = "$old_qdisc" ] || failed=1
    if [ "$stage" = config ] && [ -f "$backup/config" ]; then
        restore_tmp=$(mktemp "${BBR_SYSCTL_FILE}.restore.XXXXXX") || failed=1
        if [ -n "$restore_tmp" ]; then
            if ! cp -p -- "$backup/config" "$restore_tmp" || ! mv -fT -- "$restore_tmp" "$BBR_SYSCTL_FILE"; then failed=1; fi
            rm -f -- "$restore_tmp" || failed=1
        fi
    elif [ "$stage" = config ]; then rm -f -- "$BBR_SYSCTL_FILE" || failed=1; fi
    [ "$failed" -eq 0 ] || { ui_fail "BBR 回滚不完整，请检查 $backup。"; return 1; }
}

enable_bbr_auto() (
    local variant old_algo old_qdisc backup tmp="" virt="" answer runtime_error conflict_result lock_fd stage=""
    # A subshell keeps these traps and the lock private to this operation.
    bbr_apply_setting() {
        local key="$1" value="$2" old="$3" previous="$stage" actual
        # Arm before writing so a signal during sysctl also triggers rollback.
        stage="$4"
        if ! bbr_sysctl -w "$key=$value"; then
            # Only a rejected write with an unchanged value can be skipped.
            if actual=$(bbr_sysctl -n "$key") && [ "$actual" = "$old" ]; then stage="$previous"; fi
            return 1
        fi
        actual=$(bbr_sysctl -n "$key") || return 1
        [ "$actual" = "$value" ] || { printf '%s expected %s, got %s\n' "$key" "$value" "$actual"; return 1; }
    }
    bbr_finish_transaction() {
        local result=$?
        trap - EXIT
        trap '' HUP INT TERM
        [ -z "$tmp" ] || rm -f -- "$tmp" || result=1
        if [ -n "$stage" ]; then
            if rollback_bbr "$backup" "$old_algo" "$old_qdisc" "$stage"; then
                ui_warn "BBR 操作未完成，已恢复运行值和原配置；日志及备份: $backup"
            else result=1; fi
        fi
        exit "$result"
    }
    trap bbr_finish_transaction EXIT
    trap 'ui_warn "BBR 操作收到 HUP，正在回滚。"; exit 129' HUP
    trap 'ui_warn "BBR 操作收到 INT，正在回滚。"; exit 130' INT
    trap 'ui_warn "BBR 操作收到 TERM，正在回滚。"; exit 143' TERM
    if bbr_find_tool systemd-detect-virt >/dev/null; then virt=$(bbr_run_tool systemd-detect-virt --container 2>/dev/null || true); fi
    if [[ -n "$virt" && "$virt" != none ]]; then
        ui_fail "检测到容器 ($virt)，拒绝修改共享内核的 BBR；请在宿主机配置。"; return 1
    fi
    show_bbr_status
    ui_warn "将加载 BBR 并设置默认算法/fq；必要时安装 procps/kmod 或修复当前内核的精确模块包，不更换内核、不重启。"
    read -rp '输入 ENABLE BBR 确认: ' answer || return 1
    [ "$answer" = 'ENABLE BBR' ] || return 1
    bbr_find_tool flock >/dev/null || { ui_fail '缺少 flock（util-linux），无法安全串行执行 BBR 设置。'; return 1; }
    [ ! -L "$BBR_LOCK_FILE" ] && { [ ! -e "$BBR_LOCK_FILE" ] || [ -f "$BBR_LOCK_FILE" ]; } || return 1
    mkdir -p -- "${BBR_LOCK_FILE%/*}" || return 1
    exec {lock_fd}>"$BBR_LOCK_FILE" || return 1
    bbr_run_tool flock -n "$lock_fd" || { ui_fail '另一个 BBR 设置任务正在运行，请等待完成。'; return 1; }
    prepare_bbr_kernel || return 1
    variant=$(choose_bbr_algorithm) || { bbr_explain_unavailable; return 1; }
    [ ! -L "$BBR_SYSCTL_FILE" ] || { ui_fail "BBR 配置为符号链接，请手动处理。"; return 1; }
    if [ -e "$BBR_SYSCTL_FILE" ] && { [ ! -f "$BBR_SYSCTL_FILE" ] ||
       ! grep -Fxq '# Managed by sec-toolbox; bbr name is not a version guarantee.' "$BBR_SYSCTL_FILE"; }; then
        ui_fail "现有配置非本工具托管，未覆盖: $BBR_SYSCTL_FILE"
        return 1
    fi
    if bbr_persistence_conflicts "$variant"; then
        ui_fail '内核已支持 BBR，但以下最终生效的外部配置会覆盖本次设置:'
        printf '%s' "$BBR_CONFLICT_DETAILS" >&2
        ui_warn '请检查所列文件的对应行；本工具不会覆盖外部配置。处理后可重新选择启用/修复。'
        return 1
    else
        conflict_result=$?
        [ "$conflict_result" = 1 ] || { ui_fail '无法完整检查持久配置，未修改运行值。'; return 1; }
    fi
    old_algo=$(bbr_sysctl -n net.ipv4.tcp_congestion_control) || return 1
    old_qdisc=$(bbr_sysctl -n net.core.default_qdisc) || { ui_fail '无法读取默认队列接口，未修改配置；请检查内核网络调度和权限。'; return 1; }
    [ ! -L "$BBR_BACKUP_ROOT" ] || return 1
    mkdir -p "$BBR_BACKUP_ROOT" "$(dirname "$BBR_SYSCTL_FILE")" || return 1
    chmod 700 "$BBR_BACKUP_ROOT" || return 1
    backup=$(mktemp -d "$BBR_BACKUP_ROOT/bbr_$(date +%Y%m%d_%H%M%S).XXXXXX") || return 1
    printf 'algorithm=%s\nqdisc=%s\n' "$old_algo" "$old_qdisc" > "$backup/runtime" || return 1
    [ ! -e "$BBR_SYSCTL_FILE" ] || cp -p "$BBR_SYSCTL_FILE" "$backup/config" || return 1
    tmp=$(mktemp "${BBR_SYSCTL_FILE}.XXXXXX") || return 1
    if ! printf '# Managed by sec-toolbox; bbr name is not a version guarantee.\nnet.core.default_qdisc = fq\nnet.ipv4.tcp_congestion_control = %s\n' "$variant" > "$tmp" || ! chmod 644 "$tmp"; then return 1; fi
    runtime_error="$backup/apply.log"
    if ! bbr_apply_setting net.core.default_qdisc fq "$old_qdisc" qdisc >"$runtime_error" 2>&1; then
        ui_fail '内核已注册 BBR，但默认队列 fq 写入或读回失败。请检查队列支持和修改权限。'
        if [ -n "${BBR_FQ_MODULE_ERROR:-}" ]; then
            printf '[modprobe sch_fq]\n%s\n' "$BBR_FQ_MODULE_ERROR" >> "$runtime_error"
        fi
        cat "$runtime_error" >&2
        return 1
    fi
    if ! bbr_apply_setting net.ipv4.tcp_congestion_control "$variant" "$old_algo" algorithm >>"$runtime_error" 2>&1; then
        ui_fail "默认 TCP 算法 $variant 写入或读回失败。实际 sysctl 日志如下。"
        cat "$runtime_error" >&2
        return 1
    fi
    stage=config
    mv -fT -- "$tmp" "$BBR_SYSCTL_FILE" || return 1
    tmp=""
    bbr_settings_healthy || { ui_fail '提交后的运行值与持久配置验证失败，正在恢复。'; return 1; }
    stage=""
    ui_ok "默认算法 $variant、默认队列 fq 及持久配置验证通过。备份位于 $backup"
    bbr_report_loopback "$variant"
    bbr_report_routes "$variant"
    ui_warn '公网连接可能受应用或路由设置影响，已有连接和监听器也可能沿用原算法。'
)
