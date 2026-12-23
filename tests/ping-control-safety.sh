#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")/.." && pwd)
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
source "$SCRIPT_DIR/ping-control.sh"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
pass() { printf 'PASS: %s\n' "$*"; }

# An unrelated line after a marker must survive UFW cleanup unchanged.
ufw() { printf '%s\n' "$*" >> "$TMP_DIR/ufw.log"; return 0; }
UFW_RULES="$TMP_DIR/before.rules"
cat > "$UFW_RULES" <<'EOF'
*filter
:ufw-before-input - [0:0]
# DISABLE_PING
-A ufw-before-input -p tcp --dport 22 -j ACCEPT
# unrelated DISABLE_PING note
-A ufw-before-input -p tcp --dport 443 -j ACCEPT
-A ufw-before-input -p icmp --icmp-type echo-request -j DROP
COMMIT
EOF
cp "$UFW_RULES" "$TMP_DIR/ufw.original"
apply_ufw_ping allow > "$TMP_DIR/ufw.out" 2>&1 || fail 'UFW allow operation failed'
cmp -s "$UFW_RULES" "$TMP_DIR/ufw.original" || fail 'UFW allow changed unrelated lines'
grep -Fq '未由本工具标记的 UFW Ping 规则' "$TMP_DIR/ufw.out" || fail 'UFW did not warn about the preserved unmarked rule'
apply_ufw_ping block >/dev/null 2>&1 || fail 'UFW block operation failed'
[[ $(awk -v rule="$UFW_PING_RULE" '$0 == rule { n++ } END { print n+0 }' "$UFW_RULES") -eq 2 ]] || fail 'UFW block did not add one managed rule beside the external rule'
[[ $(grep '^-A ufw-before-input' "$UFW_RULES" | head -n 1) == "$UFW_PING_RULE" ]] || fail 'orphan UFW marker moved DROP below an unrelated rule'
apply_ufw_ping allow >/dev/null 2>&1 || fail 'UFW cleanup operation failed'
[[ $(awk -v rule="$UFW_PING_RULE" '$0 == rule { n++ } END { print n+0 }' "$UFW_RULES") -eq 1 ]] || fail 'UFW cleanup removed an external rule or retained its managed rule'
grep -Fxq '# DISABLE_PING' "$UFW_RULES" || fail 'UFW cleanup removed an unrelated marker'
pass 'UFW only removes its exact marker and rule pair'

# Earlier versions could place the managed pair below an ACCEPT rule.
# Reapplying must move it ahead of every input rule and deduplicate old pairs.
cat > "$UFW_RULES" <<'EOF'
*filter
:ufw-before-input - [0:0]
-A ufw-before-input -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
# DISABLE_PING
-A ufw-before-input -p icmp --icmp-type echo-request -j DROP
-A ufw-before-input -p icmp --icmp-type echo-request -j ACCEPT
# DISABLE_PING
-A ufw-before-input -p icmp --icmp-type echo-request -j DROP
COMMIT
EOF
apply_ufw_ping block >/dev/null 2>&1 || fail 'legacy UFW block migration failed'
[[ $(grep -cFx -- "$UFW_PING_RULE" "$UFW_RULES") -eq 1 ]] || fail 'legacy managed UFW rules were duplicated'
[[ $(grep '^-A ufw-before-input' "$UFW_RULES" | head -n 1) == "$UFW_PING_RULE" ]] || fail 'legacy UFW DROP was not moved before ACCEPT'
cp "$UFW_RULES" "$TMP_DIR/ufw.migrated"
apply_ufw_ping block >/dev/null 2>&1 || fail 'migrated UFW block reapply failed'
cmp -s "$UFW_RULES" "$TMP_DIR/ufw.migrated" || fail 'migrated UFW block is not idempotent'
apply_ufw_ping allow >/dev/null 2>&1 || fail 'migrated UFW allow failed'
! grep -qFx -- "$UFW_PING_RULE" "$UFW_RULES" || fail 'migrated UFW cleanup retained a managed DROP'
grep -Fxq -- '-A ufw-before-input -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT' "$UFW_RULES" || fail 'migration removed an unrelated ACCEPT'
pass 'UFW migrates and deduplicates legacy managed rules before ACCEPT'

# nftables cleanup deletes only this tool's tagged rules and preserves the
# shared table, chain, unrelated rules, and untagged Ping rules.
NFT_LISTING='table inet sec_toolbox {
 chain input {
  ip protocol tcp accept comment "foreign service" # handle 10
  icmp type echo-request drop comment "SEC_TOOLBOX_DISABLE_PING_V1" # handle 11
  icmpv6 type echo-request drop comment "SEC_TOOLBOX_DISABLE_PING_V1" # handle 12
  ip protocol udp drop # handle 13
  icmp type echo-request drop # handle 14
 }
}'
NFT_LOG=''
nft() {
    NFT_LOG="$NFT_LOG $*"
    if [[ "$1" == -a && "$2" == list && "$3" == chain ]]; then
        printf '%s\n' "$NFT_LISTING"
        return 0
    fi
    if [[ "$1" == delete && "$2" == rule && "$6" == handle ]]; then
        local target="$7"
        NFT_LISTING=$(printf '%s\n' "$NFT_LISTING" | awk -v h="$target" '$0 !~ ("# handle " h "$")')
        return 0
    fi
    return 1
}
apply_nft_allow > "$TMP_DIR/nft.out" 2>&1 || fail 'nft allow operation failed'
grep -Fq '# handle 10' <<< "$NFT_LISTING" || fail 'nft cleanup removed a foreign service rule'
grep -Fq '# handle 13' <<< "$NFT_LISTING" || fail 'nft cleanup removed a foreign UDP rule'
grep -Fq '# handle 14' <<< "$NFT_LISTING" || fail 'nft cleanup removed an untagged Ping rule'
! grep -Eq '# handle (11|12)$' <<< "$NFT_LISTING" || fail 'nft cleanup retained tagged Ping rules'
[[ $(grep -Ec '^ chain input' <<< "$NFT_LISTING") -eq 1 ]] || fail 'nft cleanup removed the shared chain'
! grep -Eq 'delete table|delete chain' <<< "$NFT_LOG" || fail 'nft cleanup attempted to delete shared nftables objects'
[[ $(grep -Eo 'delete rule inet sec_toolbox input handle (11|12)' <<< "$NFT_LOG" | wc -l) -eq 2 ]] || fail 'nft cleanup targeted unexpected nft handles'
grep -Fq '未带本工具标记的 nftables Ping 规则' "$TMP_DIR/nft.out" || fail 'nft cleanup did not warn about an untagged rule'
pass 'nftables cleanup removes only tagged rules and retains shared objects'

# iptables cleanup deletes tagged rules while leaving another owner's rule.
IPTABLES_PLAIN=0
IPTABLES_TAGGED=0
IPTABLES_LOG=''
iptables() {
    IPTABLES_LOG="$IPTABLES_LOG $*"
    case "$1" in
        -C)
            if [[ " $* " == *' --comment SEC_TOOLBOX_DISABLE_PING_V1 '* ]]; then
                [[ "$IPTABLES_TAGGED" -eq 1 ]]
            else
                [[ "$IPTABLES_PLAIN" -eq 1 || "$IPTABLES_TAGGED" -eq 1 ]]
            fi
            ;;
        -I) IPTABLES_TAGGED=1 ;;
        -D)
            if [[ " $* " == *' --comment SEC_TOOLBOX_DISABLE_PING_V1 '* && "$IPTABLES_TAGGED" -eq 1 ]]; then
                IPTABLES_TAGGED=0
            else
                return 1
            fi
            ;;
        *) return 1 ;;
    esac
}
apply_iptables_block >/dev/null 2>&1 || fail 'iptables block operation failed'
[[ "$IPTABLES_TAGGED" -eq 1 ]] || fail 'iptables block did not add a tagged rule'
IPTABLES_PLAIN=1
apply_iptables_allow > "$TMP_DIR/iptables.out" 2>&1 || fail 'iptables allow operation failed'
[[ "$IPTABLES_PLAIN" -eq 1 && "$IPTABLES_TAGGED" -eq 0 ]] || fail 'iptables cleanup changed the wrong rule'
grep -Fq '未带本工具标记的 iptables Ping 规则' "$TMP_DIR/iptables.out" || fail 'iptables cleanup did not warn about the preserved rule'
pass 'iptables cleanup removes only its tagged rule'
IPTABLES_TAGGED=0
IPTABLES_PLAIN=1
iptables_insert_count=$(grep -o -- ' -I INPUT ' <<< "$IPTABLES_LOG" | wc -l)
apply_iptables_block >/dev/null 2>&1 || fail 'iptables block failed with an existing external DROP rule'
[[ "$IPTABLES_TAGGED" -eq 0 ]] || fail 'iptables added a duplicate tagged rule beside an existing DROP'
[[ "$(grep -o -- ' -I INPUT ' <<< "$IPTABLES_LOG" | wc -l)" -eq "$iptables_insert_count" ]] || fail 'iptables inserted a redundant rule'
pass 'iptables reuses an existing untagged DROP rule'

(
    PING_SYSCTL_FILE=$TMP_DIR/ping.conf
    runtime=0
    sysctl() {
        case "$1" in
            -n) printf '%s\n' "$runtime" ;;
            -w) runtime=${2#*=} ;;
            *) fail 'unrelated sysctl settings reloaded' ;;
        esac
    }
    apply_ping_kernel 1
    [[ $runtime == 1 && -f $PING_SYSCTL_FILE ]] || fail 'kernel block not persisted'
    apply_ping_kernel 0
    [[ $runtime == 0 && ! -e $PING_SYSCTL_FILE ]] || fail 'kernel allow did not clean up'
    printf '# administrator settings\n' > "$PING_SYSCTL_FILE"
    if apply_ping_kernel 1 >/dev/null; then fail 'unmanaged kernel file replaced'; fi
    if apply_ping_kernel 0 >/dev/null; then fail 'unmanaged kernel file removed'; fi
    grep -Fxq '# administrator settings' "$PING_SYSCTL_FILE" || fail 'foreign sysctl changed'
    add_item 内核层 test test false
    apply_action 1 || fail 'unchanged policy reapplied'
)
pass 'kernel changes touch only the Ping key and preserve administrator files'

# EOF must leave the menu cleanly instead of repeating the prompt forever.
mkdir -p "$TMP_DIR/menu-bin"
cat > "$TMP_DIR/menu-bin/id" <<'EOF'
#!/usr/bin/env bash
printf '0\n'
EOF
chmod +x "$TMP_DIR/menu-bin/id"
for command_name in firewall-cmd ufw nft iptables; do
    cat > "$TMP_DIR/menu-bin/$command_name" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
    chmod +x "$TMP_DIR/menu-bin/$command_name"
done
menu_output=$(TERM=dumb PATH="$TMP_DIR/menu-bin:$PATH" timeout 3 bash "$SCRIPT_DIR/ping-control.sh" </dev/null 2>&1) || fail 'ping-control did not exit successfully on EOF'
[[ $(printf '%s\n' "$menu_output" | grep -c '请输入编号翻转或指令') -eq 1 ]] || fail 'EOF did not return after one menu prompt'
pass 'menu exits cleanly on EOF'
