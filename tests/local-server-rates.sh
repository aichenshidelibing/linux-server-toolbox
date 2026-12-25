#!/usr/bin/env bash
set -euo pipefail
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf -- "$TMP"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
source "$ROOT/local-server.sh"
LS_PROC_ROOT="$TMP/proc"
mkdir -p "$LS_PROC_ROOT/net"

# The second sample arrives after two seconds despite a one-second sleep request.
ls_exec() {
    case "$1" in
        sleep)
            [ "$*" = 'sleep 1' ] || fail 'unexpected sample delay'
            printf '12.25 0.0\n' > "$LS_PROC_ROOT/uptime"
            cat "$TMP/second" > "$LS_PROC_ROOT/net/dev" ;;
        awk) command "$@" ;;
        *) fail "unexpected command: $1" ;;
    esac
}
printf '10.25 0.0\n' > "$LS_PROC_ROOT/uptime"
cat > "$LS_PROC_ROOT/net/dev" <<'EOF'
  eth0: 1024 1 0 0 0 0 0 0 2048 1 0 0 0 0 0 0
  veth0: 20 1 0 0 0 0 0 0 30 1 0 0 0 0 0 0
  gone: 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0
EOF
cat > "$TMP/second" <<'EOF'
  veth0: 25 2 0 0 0 0 0 0 10 1 0 0 0 0 0 0
  lo: 1048576 1 0 0 0 0 0 0 1048576 1 0 0 0 0 0 0
  eth0: 3072 9 2 3 0 0 0 0 6144 9 4 5 0 0 0 0
  bad: x 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0
EOF
out=$(ls_network_rates | awk '{$1=$1; print}')
[[ $out == *'eth0 1.00 KiB/s 2.00 KiB/s 3.00 KiB 6.00 KiB'* ]] || fail 'rates, interval or totals'
[[ $out == *'累计丢包（收/发）：3/5 累计错误（收/发）：2/4'* ]] || fail 'drop/error counters'
[[ $out == *'veth0 -- -- 25 B 10 B 计数回退'* ]] || fail 'counter reset'
[[ $out == *'lo -- -- 1.00 MiB 1.00 MiB 新增接口'* ]] || fail 'new interface'
[[ $out == *'gone 采样期间接口消失'* && $out != *bad* ]] || fail 'disappeared or malformed row'
if ls_network_rates >/dev/null 2>&1; then fail 'accepted zero interval'; fi
rm -- "$LS_PROC_ROOT/net/dev"
if ls_network_rates >/dev/null 2>&1; then fail 'accepted missing counters'; fi
printf 'PASS: local server network rates\n'
