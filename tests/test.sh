#!/bin/sh
# Self-contained mocked regression tests. No OpenWrt installation is modified.

set -u

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SCRIPT=$ROOT/ps4_update_block.sh
TMP=${TMPDIR:-/tmp}/ps4-update-block-tests.$$
BIN=$TMP/bin
INIT=$TMP/init.d
STATE=$TMP/state
PASS=0
FAIL=0
LAST_RC=0
LAST_OUT=""

cleanup() {
    rm -rf "$TMP"
}
trap cleanup 0 1 2 15

mkdir -p "$BIN" "$INIT" "$STATE"
cp "$ROOT/tests/mock_uci.py" "$BIN/uci"
chmod +x "$BIN/uci"

cat >"$BIN/id" <<'EOF'
#!/bin/sh
[ "${1:-}" = "-u" ] && { echo 0; exit 0; }
exec /usr/bin/id "$@"
EOF
chmod +x "$BIN/id"

cat >"$INIT/dnsmasq" <<'EOF'
#!/bin/sh
printf '%s\n' restart >>"$MOCK_STATE_DIR/dnsmasq-restarts"
if [ -f "$MOCK_STATE_DIR/fail_dnsmasq_once" ]; then
    rm -f "$MOCK_STATE_DIR/fail_dnsmasq_once"
    exit 1
fi
exit 0
EOF
cat >"$INIT/firewall" <<'EOF'
#!/bin/sh
printf '%s\n' restart >>"$MOCK_STATE_DIR/firewall-restarts"
if [ -f "$MOCK_STATE_DIR/fail_firewall_once" ]; then
    rm -f "$MOCK_STATE_DIR/fail_firewall_once"
    exit 1
fi
exit 0
EOF
chmod +x "$INIT/dnsmasq" "$INIT/firewall"

export PATH="$BIN:$PATH"
export MOCK_STATE_DIR=$STATE
export PS4_INIT_DIR=$INIT
export PS4_LOCK_DIR=$TMP/lock

reset_state() {
    rm -f "$STATE"/*
    cat >"$STATE/committed.json" <<'EOF'
{"dhcp":{"order":["cfg000000"],"sections":{"cfg000000":{"type":"dnsmasq","options":{}}}},"firewall":{"order":[],"sections":{}}}
EOF
    cp "$STATE/committed.json" "$STATE/global.json"
    cp "$STATE/committed.json" "$STATE/global-base.json"
    unset PS4_DNSMASQ_TARGET 2>/dev/null || true
    rm -rf "$PS4_LOCK_DIR"
}

run_tool() {
    set +e
    LAST_OUT=$($SCRIPT "$@" 2>&1)
    LAST_RC=$?
    set -e
}

assert_rc() {
    EXPECTED=$1
    if [ "$LAST_RC" -ne "$EXPECTED" ]; then
        echo "    expected rc=$EXPECTED, got rc=$LAST_RC" >&2
        echo "    output: $LAST_OUT" >&2
        exit 1
    fi
}

assert_contains() {
    NEEDLE=$1
    case "$LAST_OUT" in
        *"$NEEDLE"*) return 0 ;;
        *) echo "    output did not contain: $NEEDLE" >&2; echo "    output: $LAST_OUT" >&2; exit 1 ;;
    esac
}

uci_get() {
    uci -q get "$1"
}

assert_missing() {
    if uci -q get "$1" >/dev/null 2>&1; then
        echo "    expected missing: $1" >&2
        exit 1
    fi
}

assert_eq() {
    EXPECTED=$1
    ACTUAL=$2
    if [ "$EXPECTED" != "$ACTUAL" ]; then
        echo "    expected '$EXPECTED', got '$ACTUAL'" >&2
        exit 1
    fi
}

count_restarts() {
    FILE=$1
    if [ -f "$STATE/$FILE" ]; then
        wc -l <"$STATE/$FILE" | tr -d ' '
    else
        echo 0
    fi
}

stage_and_commit() {
    PACKAGE=$1
    shift
    "$@"
    uci commit "$PACKAGE"
}

run_test() {
    NAME=$1
    shift
    printf '%-58s' "$NAME"
    if ( set -e; reset_state; "$@" ); then
        PASS=$((PASS + 1))
        echo "ok"
    else
        FAIL=$((FAIL + 1))
        echo "FAIL"
    fi
}

t_fresh_repeated_lifecycle() {
    run_tool on; assert_rc 0
    assert_eq "/playstation.net/" "$(uci_get 'dhcp.@dnsmasq[0].address')"
    assert_eq 1 "$(uci_get dhcp.ps4_update_block.owns_address)"
    assert_eq 1 "$(count_restarts dnsmasq-restarts)"
    run_tool on; assert_rc 0; assert_contains "already enabled-owned"
    assert_eq 1 "$(count_restarts dnsmasq-restarts)"
    run_tool status; assert_rc 0; assert_contains "enabled-owned"
    run_tool off; assert_rc 0
    assert_missing 'dhcp.@dnsmasq[0].address'
    assert_missing dhcp.ps4_update_block
    run_tool off; assert_rc 0; assert_contains "already disabled"
    assert_eq 2 "$(count_restarts dnsmasq-restarts)"
    run_tool status; assert_rc 1; assert_contains "disabled"
}

t_external_rule_preserved() {
    uci add_list 'dhcp.@dnsmasq[0].address=/example.test/192.0.2.1'
    uci add_list 'dhcp.@dnsmasq[0].address=/playstation.net/'
    uci commit dhcp
    run_tool status; assert_rc 2; assert_contains "enabled-external"
    run_tool on; assert_rc 0
    assert_eq 0 "$(uci_get dhcp.ps4_update_block.owns_address)"
    run_tool status; assert_rc 2
    run_tool off; assert_rc 0
    assert_eq "/example.test/192.0.2.1 /playstation.net/" "$(uci_get 'dhcp.@dnsmasq[0].address')"
    assert_missing dhcp.ps4_update_block
}

t_unrelated_change_during_operation() {
    touch "$STATE/inject_private_unrelated_dhcp"
    run_tool on; assert_rc 1; assert_contains "unrelated pending change"
    assert_missing dhcp.ps4_update_block
    assert_missing dhcp.intruder
    assert_missing 'dhcp.@dnsmasq[0].address'
}

t_concurrent_global_pending_survives() {
    touch "$STATE/inject_global_unrelated_dhcp"
    run_tool on; assert_rc 1; assert_contains "ordinary UCI deltas appeared"
    CHANGES=$(uci changes dhcp)
    case "$CHANGES" in
        *"dhcp.concurrent"*) ;;
        *) echo "    concurrent global UCI change was lost: $CHANGES" >&2; return 1 ;;
    esac
    assert_missing dhcp.ps4_update_block
}

t_private_commit_is_noop_like_real_uci() {
    PRIVATE="$TMP/direct-private"
    mkdir -p "$PRIVATE"
    uci -P "$PRIVATE" set 'dhcp.private_probe=mock'
    uci -P "$PRIVATE" commit dhcp
    assert_missing dhcp.private_probe
    assert_eq mock "$(uci -P "$PRIVATE" -q get dhcp.private_probe)"
}

t_private_uci_required() {
    touch "$STATE/no_p_support"
    run_tool on; assert_rc 1; assert_contains "does not support the required -P"
    assert_missing dhcp.ps4_update_block
}

t_target_snapshot_fails_safe_after_reorder() {
    run_tool on; assert_rc 0
    assert_eq cfg000000 "$(uci_get dhcp.ps4_update_block.target)"
    python3 - "$STATE/committed.json" "$STATE/global.json" "$STATE/global-base.json" <<'PY'
import json, shutil, sys
p = sys.argv[1]
with open(p, encoding='utf-8') as f:
    data = json.load(f)
pkg = data['dhcp']
original = pkg['sections'].pop('cfg000000')
pkg['sections']['cfg111111'] = original
pkg['order'] = ['cfg111111' if name == 'cfg000000' else name for name in pkg['order']]
pkg['sections']['cfg999999'] = {'type': 'dnsmasq', 'options': {}}
pkg['order'].insert(0, 'cfg999999')
with open(p, 'w', encoding='utf-8') as f:
    json.dump(data, f)
shutil.copyfile(p, sys.argv[2])
shutil.copyfile(p, sys.argv[3])
PY
    run_tool status; assert_rc 3; assert_contains "drift"
    PS4_DNSMASQ_TARGET=cfg000000 run_tool off; assert_rc 1; assert_contains "does not exist"
    assert_eq "/playstation.net/" "$(uci_get 'dhcp.cfg111111.address')"
}

t_marker_drift() {
    run_tool on; assert_rc 0
    uci set 'dhcp.ps4_update_block.rule=/wrong.example/'
    uci commit dhcp
    run_tool status; assert_rc 3; assert_contains "drift"
    run_tool off; assert_rc 1; assert_contains "refusing"
    assert_eq "/playstation.net/" "$(uci_get 'dhcp.@dnsmasq[0].address')"
}

t_marker_collision() {
    uci set 'dhcp.ps4_update_block=host'
    uci commit dhcp
    run_tool status; assert_rc 4; assert_contains "incompatible"
    run_tool on; assert_rc 1; assert_contains "collision"
    assert_eq host "$(uci_get dhcp.ps4_update_block)"
}

t_marker_corruption_preserves_rule() {
    uci add_list 'dhcp.@dnsmasq[0].address=/ps4.update.playstation.net/'
    uci set 'dhcp.ps4_update_block=ps4_update_block'
    uci set 'dhcp.ps4_update_block.schema=1'
    uci set 'dhcp.ps4_update_block.target=cfg000000'
    uci set 'dhcp.ps4_update_block.rule=/ps4.update.playstation.net/'
    uci set 'dhcp.ps4_update_block.owns_address=1'
    uci commit dhcp
    run_tool status; assert_rc 4; assert_contains "corrupt"
    run_tool on; assert_rc 1; assert_contains "corrupt"
    run_tool off; assert_rc 1; assert_contains "corrupt"
    assert_eq "/ps4.update.playstation.net/" "$(uci_get 'dhcp.@dnsmasq[0].address')"
    assert_eq "/ps4.update.playstation.net/" "$(uci_get dhcp.ps4_update_block.rule)"
}

t_pending_dhcp_changes() {
    uci set 'dhcp.@dnsmasq[0].domainneeded=1'
    run_tool on; assert_rc 1; assert_contains "pending changes"
    assert_missing dhcp.ps4_update_block
}

t_invalid_target_and_type() {
    PS4_DNSMASQ_TARGET='@dnsmasq[0];reboot' run_tool on
    assert_rc 1; assert_contains "invalid"
    uci set 'dhcp.notdns=host'; uci commit dhcp
    PS4_DNSMASQ_TARGET=notdns run_tool on
    assert_rc 1; assert_contains "not 'dnsmasq'"
}

t_lock_contention() {
    mkdir "$PS4_LOCK_DIR"
    run_tool on; assert_rc 1; assert_contains "another instance"
}

t_batch_intermediate_failure_is_detected_and_rolled_back() {
    printf '%s\n' set >"$STATE/fail_batch_command_once"
    run_tool on; assert_rc 1; assert_contains "incomplete"; assert_contains "rolled back"
    assert_missing dhcp.ps4_update_block
    assert_missing 'dhcp.@dnsmasq[0].address'
    assert_eq 1 "$(count_restarts dnsmasq-restarts)"
}

t_hidden_final_commit_failure_is_not_success() {
    printf '%s\n' commit >"$STATE/fail_batch_command_once"
    run_tool on; assert_rc 2; assert_contains "uncommitted ordinary UCI deltas"; assert_contains "not restarted"
    CHANGES=$(uci changes dhcp)
    case "$CHANGES" in
        *"address+="*"playstation.net"*"ps4_update_block"*) ;;
        *) echo "    expected pending partial deltas after hidden commit failure: $CHANGES" >&2; return 1 ;;
    esac
    assert_eq 0 "$(count_restarts dnsmasq-restarts)"
}

t_restart_failure_rolls_back_on() {
    touch "$STATE/fail_dnsmasq_once"
    run_tool on; assert_rc 1; assert_contains "rolled back"
    assert_missing dhcp.ps4_update_block
    assert_missing 'dhcp.@dnsmasq[0].address'
    assert_eq 2 "$(count_restarts dnsmasq-restarts)"
}

t_restart_failure_rolls_back_off() {
    run_tool on; assert_rc 0
    touch "$STATE/fail_dnsmasq_once"
    run_tool off; assert_rc 1; assert_contains "rolled back"
    assert_eq 1 "$(uci_get dhcp.ps4_update_block.owns_address)"
    assert_eq "/playstation.net/" "$(uci_get 'dhcp.@dnsmasq[0].address')"
}

t_hardening_lifecycle() {
    run_tool harden-status; assert_rc 1; assert_contains "disabled"
    run_tool harden-on 'AA:BB:CC:DD:EE:FF'; assert_rc 0
    assert_eq redirect "$(uci_get firewall.ps4_update_dns_hardening)"
    assert_eq aa:bb:cc:dd:ee:ff "$(uci_get firewall.ps4_update_dns_hardening.src_mac)"
    assert_eq 'tcp udp' "$(uci_get firewall.ps4_update_dns_hardening.proto)"
    run_tool harden-on 'aa:bb:cc:dd:ee:ff'; assert_rc 0; assert_contains "already hardened"
    run_tool harden-status; assert_rc 0; assert_contains "enabled"
    run_tool harden-off; assert_rc 0
    assert_missing firewall.ps4_update_dns_hardening
    run_tool harden-off; assert_rc 0; assert_contains "already disabled"
}

t_hardening_ip_and_collision() {
    run_tool harden-on '192.0.2.44/32'; assert_rc 0
    assert_eq 192.0.2.44/32 "$(uci_get firewall.ps4_update_dns_hardening.src_ip)"
    run_tool harden-off; assert_rc 0
    uci set 'firewall.ps4_update_dns_hardening=rule'; uci commit firewall
    run_tool harden-on '192.0.2.44'; assert_rc 1; assert_contains "collision"
    assert_eq rule "$(uci_get firewall.ps4_update_dns_hardening)"
}

t_hardening_drift_and_pending() {
    run_tool harden-on '2001:db8::44/128'; assert_rc 1; assert_contains "IPv6 is intentionally rejected"
    run_tool harden-on '192.0.2.44'; assert_rc 0
    uci set 'firewall.ps4_update_dns_hardening.dest_port=54'; uci commit firewall
    run_tool harden-status; assert_rc 3; assert_contains "drift"
    run_tool harden-off; assert_rc 1; assert_contains "drifted"
    reset_state
    uci set 'firewall.defaults=defaults'
    run_tool harden-on '192.0.2.44'; assert_rc 1; assert_contains "pending changes"
}

t_firewall_restart_failure_rolls_back() {
    touch "$STATE/fail_firewall_once"
    run_tool harden-on '192.0.2.44'; assert_rc 1; assert_contains "rolled back"
    assert_missing firewall.ps4_update_dns_hardening
    assert_eq 2 "$(count_restarts firewall-restarts)"
}

t_aggressive_rule_only() {
    run_tool on; assert_rc 0
    VALUE=$(uci_get 'dhcp.@dnsmasq[0].address')
    assert_eq "/playstation.net/" "$VALUE"
}

run_test "fresh/repeated on, status, off" t_fresh_repeated_lifecycle
run_test "pre-existing identical rule is preserved" t_external_rule_preserved
run_test "unrelated private delta before commit is refused" t_unrelated_change_during_operation
run_test "concurrent global pending UCI change survives" t_concurrent_global_pending_survives
run_test "private -P commit is a successful no-op" t_private_commit_is_noop_like_real_uci
run_test "private UCI savedir support is required" t_private_uci_required
run_test "cfg identity snapshot fails safe after reorder" t_target_snapshot_fails_safe_after_reorder
run_test "marker drift is reported and preserved" t_marker_drift
run_test "marker type collision is refused" t_marker_collision
run_test "corrupt marker fails safe" t_marker_corruption_preserves_rule
run_test "pending DHCP changes abort mutation" t_pending_dhcp_changes
run_test "invalid/mistyped dnsmasq target is rejected" t_invalid_target_and_type
run_test "mkdir lock contention is rejected" t_lock_contention
run_test "hidden batch command failure is detected/rolled back" t_batch_intermediate_failure_is_detected_and_rolled_back
run_test "hidden final commit failure cannot report success" t_hidden_final_commit_failure_is_not_success
run_test "dnsmasq restart failure rolls back enable" t_restart_failure_rolls_back_on
run_test "dnsmasq restart failure rolls back disable" t_restart_failure_rolls_back_off
run_test "hardening MAC lifecycle and repetition" t_hardening_lifecycle
run_test "hardening IP lifecycle and collision" t_hardening_ip_and_collision
run_test "hardening rejects IPv6 and detects drift/pending" t_hardening_drift_and_pending
run_test "firewall restart failure rolls back hardening" t_firewall_restart_failure_rolls_back
run_test "runtime rule is the aggressive PlayStation suffix" t_aggressive_rule_only

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
