#!/bin/sh
# Manage an aggressive PS4 system and game-update DNS block on OpenWrt.
# BusyBox ash-compatible /bin/sh. No eval is used.

set -f

TOOL_NAME="ps4-update-block"
DHCP_PACKAGE="dhcp"
FIREWALL_PACKAGE="firewall"
DNS_RULE="/playstation.net/"
MARKER_SECTION="ps4_update_block"
MARKER_TYPE="ps4_update_block"
MARKER_SCHEMA="2"
FIREWALL_SECTION="ps4_update_dns_hardening"
FIREWALL_NAME="PS4 force classic DNS"
DNSMASQ_TARGET=${PS4_DNSMASQ_TARGET:-@dnsmasq[0]}
LOCK_DIR=${PS4_LOCK_DIR:-/var/lock/ps4-update-block.lock}
INIT_DIR=${PS4_INIT_DIR:-/etc/init.d}
LOCK_HELD=0
UCI_SAVEDIR=""

say() {
    printf '%s\n' "$*"
}

err() {
    printf '%s: %s\n' "$TOOL_NAME" "$*" >&2
}

release_lock() {
    if [ "$LOCK_HELD" -eq 1 ]; then
        if ! rm -rf "$LOCK_DIR" 2>/dev/null; then
            err "warning: could not remove lock directory $LOCK_DIR"
        fi
        LOCK_HELD=0
        UCI_SAVEDIR=""
    fi
}

trap 'release_lock' 0
trap 'release_lock; exit 1' 1 2 15

usage() {
    cat <<'EOF'
Usage:
  ps4_update_block.sh on
  ps4_update_block.sh off
  ps4_update_block.sh status
  ps4_update_block.sh harden-on <MAC-or-IPv4/CIDR>
  ps4_update_block.sh harden-off
  ps4_update_block.sh harden-status
  ps4_update_block.sh help

Environment:
  PS4_DNSMASQ_TARGET  dnsmasq section (default: @dnsmasq[0]); either
                      @dnsmasq[N] or a simple named UCI section.
EOF
}

need_command() {
    if ! command -v "$1" >/dev/null 2>&1; then
        err "required command not found: $1"
        return 1
    fi
    return 0
}

require_root() {
    if ! need_command id; then
        return 1
    fi
    ROOT_ID=$(id -u 2>/dev/null) || {
        err "could not determine the current user"
        return 1
    }
    if [ "$ROOT_ID" != "0" ]; then
        err "must be run as root"
        return 1
    fi
    return 0
}

validate_paths() {
    case "$LOCK_DIR" in
        /*) ;;
        *) err "lock directory must be an absolute path"; return 1 ;;
    esac
    case "$INIT_DIR" in
        /*) ;;
        *) err "init-script directory must be an absolute path"; return 1 ;;
    esac
    case "$LOCK_DIR$INIT_DIR" in
        *[!A-Za-z0-9_./-]*) err "invalid character in a configured path"; return 1 ;;
    esac
    return 0
}

validate_dnsmasq_target() {
    case "$DNSMASQ_TARGET" in
        @dnsmasq\[*\])
            TARGET_INDEX=${DNSMASQ_TARGET#@dnsmasq\[}
            TARGET_INDEX=${TARGET_INDEX%\]}
            case "$TARGET_INDEX" in
                ''|*[!0-9]*)
                    err "invalid PS4_DNSMASQ_TARGET: $DNSMASQ_TARGET"
                    return 1
                    ;;
            esac
            REQUESTED_TARGET="@dnsmasq[$TARGET_INDEX]"
            ;;
        '')
            err "PS4_DNSMASQ_TARGET must not be empty"
            return 1
            ;;
        *[!A-Za-z0-9_]*)
            err "invalid PS4_DNSMASQ_TARGET: use @dnsmasq[N] or a simple named section"
            return 1
            ;;
        *)
            REQUESTED_TARGET=$DNSMASQ_TARGET
            ;;
    esac
    return 0
}

resolve_dnsmasq_target() {
    TARGET_SHOW=$(puci -q show "$DHCP_PACKAGE.$REQUESTED_TARGET" 2>/dev/null) || {
        err "dnsmasq target does not exist: $REQUESTED_TARGET"
        return 1
    }
    TARGET_FIRST_LINE=${TARGET_SHOW%%
*}
    TARGET_LEFT=${TARGET_FIRST_LINE%%=*}
    TARGET_TYPE=${TARGET_FIRST_LINE#*=}
    case "$TARGET_LEFT" in
        "$DHCP_PACKAGE".*) CANONICAL_TARGET=${TARGET_LEFT#"$DHCP_PACKAGE".} ;;
        *) err "could not resolve durable UCI section ID for $REQUESTED_TARGET"; return 1 ;;
    esac
    case "$CANONICAL_TARGET" in
        ''|@*|*[!A-Za-z0-9_]*)
            err "invalid durable UCI section ID resolved for $REQUESTED_TARGET"
            return 1
            ;;
    esac
    if [ "$TARGET_TYPE" != "dnsmasq" ]; then
        err "selected target is type '$TARGET_TYPE', not 'dnsmasq': $REQUESTED_TARGET"
        return 1
    fi
    DNS_SECTION_TYPE=$(puci -q get "$DHCP_PACKAGE.$CANONICAL_TARGET" 2>/dev/null) || {
        err "resolved dnsmasq section disappeared: $CANONICAL_TARGET"
        return 1
    }
    if [ "$DNS_SECTION_TYPE" != "dnsmasq" ]; then
        err "resolved target is not dnsmasq: $CANONICAL_TARGET"
        return 1
    fi
    return 0
}

acquire_lock() {
    if ! mkdir "$LOCK_DIR" 2>/dev/null; then
        err "another instance may be running (lock: $LOCK_DIR)"
        return 1
    fi
    LOCK_HELD=1
    return 0
}

puci() {
    uci -P "$UCI_SAVEDIR" "$@"
}

init_private_uci() {
    PRIVATE_PACKAGE=$1
    UCI_SAVEDIR="$LOCK_DIR/uci"
    if ! mkdir "$UCI_SAVEDIR" 2>/dev/null; then
        err "could not create private UCI savedir: $UCI_SAVEDIR"
        return 1
    fi
    if ! puci -q changes "$PRIVATE_PACKAGE" >/dev/null 2>&1; then
        err "this UCI does not support the required -P private savedir option"
        return 1
    fi
    return 0
}

package_is_clean() {
    CLEAN_PACKAGE=$1
    CLEAN_OUTPUT=$(uci changes "$CLEAN_PACKAGE" 2>/dev/null) || {
        err "could not inspect pending UCI changes for $CLEAN_PACKAGE"
        return 1
    }
    if [ -n "$CLEAN_OUTPUT" ]; then
        err "refusing to continue: UCI package '$CLEAN_PACKAGE' has pending changes"
        return 1
    fi
    return 0
}

commit_private_changes() {
    COMMIT_PACKAGE=$1
    COMMIT_PARTIAL=0
    COMMIT_FILE="$LOCK_DIR/$COMMIT_PACKAGE.batch"
    if ! package_is_clean "$COMMIT_PACKAGE"; then
        err "refusing final commit because ordinary UCI deltas appeared"
        return 1
    fi
    case "$COMMIT_PACKAGE" in
        "$DHCP_PACKAGE") dhcp_changes_are_scoped || return 1 ;;
        "$FIREWALL_PACKAGE") firewall_changes_are_scoped || return 1 ;;
        *) err "unsupported package for private commit: $COMMIT_PACKAGE"; return 1 ;;
    esac
    COMMIT_CHANGES=$VALIDATED_CHANGES
    if [ -z "$COMMIT_CHANGES" ]; then
        err "no private UCI changes are available to commit"
        return 1
    fi
    : >"$COMMIT_FILE" || return 1
    COMMIT_OLD_IFS=$IFS
    IFS='
'
    for COMMIT_LINE in $COMMIT_CHANGES; do
        case "$COMMIT_LINE" in
            -*=*)
                err "unsupported removed-option delta: $COMMIT_LINE"
                IFS=$COMMIT_OLD_IFS
                return 1
                ;;
            -*) printf 'delete %s\n' "${COMMIT_LINE#-}" >>"$COMMIT_FILE" || return 1 ;;
            *'+='*)
                COMMIT_KEY=${COMMIT_LINE%%+=*}
                COMMIT_VALUE=${COMMIT_LINE#*+=}
                printf 'add_list %s=%s\n' "$COMMIT_KEY" "$COMMIT_VALUE" >>"$COMMIT_FILE" || return 1
                ;;
            *'-='*)
                COMMIT_KEY=${COMMIT_LINE%%-=*}
                COMMIT_VALUE=${COMMIT_LINE#*-=}
                printf 'del_list %s=%s\n' "$COMMIT_KEY" "$COMMIT_VALUE" >>"$COMMIT_FILE" || return 1
                ;;
            *=*) printf 'set %s\n' "$COMMIT_LINE" >>"$COMMIT_FILE" || return 1 ;;
            *)
                err "unsupported private UCI delta: $COMMIT_LINE"
                IFS=$COMMIT_OLD_IFS
                return 1
                ;;
        esac
    done
    IFS=$COMMIT_OLD_IFS
    printf 'commit %s\n' "$COMMIT_PACKAGE" >>"$COMMIT_FILE" || return 1
    if ! uci batch <"$COMMIT_FILE"; then
        rm -f "$COMMIT_FILE" 2>/dev/null
        err "real UCI batch commit failed for $COMMIT_PACKAGE; inspect 'uci changes $COMMIT_PACKAGE'"
        return 1
    fi
    rm -f "$COMMIT_FILE" 2>/dev/null
    POST_BATCH_CHANGES=$(uci changes "$COMMIT_PACKAGE" 2>/dev/null) || {
        err "could not verify ordinary UCI delta state after batch"
        COMMIT_PARTIAL=1
        return 1
    }
    if [ -n "$POST_BATCH_CHANGES" ]; then
        err "batch ended with uncommitted ordinary UCI deltas; refusing to treat the operation as durable"
        COMMIT_PARTIAL=1
        return 1
    fi
    if ! puci revert "$COMMIT_PACKAGE" >/dev/null 2>&1; then
        err "committed $COMMIT_PACKAGE but could not reset the private validation view"
        return 1
    fi
    return 0
}

pending_changes_are_scoped() {
    SCOPE_PACKAGE=$1
    SCOPE_ALLOWED=$2
    SCOPE_OUTPUT=$(puci changes "$SCOPE_PACKAGE" 2>/dev/null) || {
        err "could not re-check pending UCI changes for $SCOPE_PACKAGE"
        return 1
    }
    VALIDATED_CHANGES=$SCOPE_OUTPUT
    if [ -z "$SCOPE_OUTPUT" ]; then
        err "expected staged $SCOPE_PACKAGE changes, but UCI reports none"
        return 1
    fi
    SCOPE_OLD_IFS=$IFS
    IFS='
'
    for SCOPE_LINE in $SCOPE_OUTPUT; do
        SCOPE_KEY=${SCOPE_LINE%%=*}
        case "$SCOPE_KEY" in
            *+) SCOPE_KEY=${SCOPE_KEY%+} ;;
            *-) SCOPE_KEY=${SCOPE_KEY%-} ;;
        esac
        SCOPE_KEY=${SCOPE_KEY#-}
        case " $SCOPE_ALLOWED " in
            *" $SCOPE_KEY "*) ;;
            *)
                IFS=$SCOPE_OLD_IFS
                err "refusing to commit unrelated pending change: $SCOPE_KEY"
                return 1
                ;;
        esac
    done
    IFS=$SCOPE_OLD_IFS
    return 0
}

dhcp_changes_are_scoped() {
    DHCP_ALLOWED="$DHCP_PACKAGE.$CANONICAL_TARGET.address $DHCP_PACKAGE.$MARKER_SECTION $DHCP_PACKAGE.$MARKER_SECTION.schema $DHCP_PACKAGE.$MARKER_SECTION.target $DHCP_PACKAGE.$MARKER_SECTION.rule $DHCP_PACKAGE.$MARKER_SECTION.owns_address"
    pending_changes_are_scoped "$DHCP_PACKAGE" "$DHCP_ALLOWED"
}

firewall_changes_are_scoped() {
    FIREWALL_ALLOWED="$FIREWALL_PACKAGE.$FIREWALL_SECTION $FIREWALL_PACKAGE.$FIREWALL_SECTION.name $FIREWALL_PACKAGE.$FIREWALL_SECTION.src $FIREWALL_PACKAGE.$FIREWALL_SECTION.src_dport $FIREWALL_PACKAGE.$FIREWALL_SECTION.proto $FIREWALL_PACKAGE.$FIREWALL_SECTION.target $FIREWALL_PACKAGE.$FIREWALL_SECTION.dest_port $FIREWALL_PACKAGE.$FIREWALL_SECTION.family $FIREWALL_PACKAGE.$FIREWALL_SECTION.src_mac $FIREWALL_PACKAGE.$FIREWALL_SECTION.src_ip"
    pending_changes_are_scoped "$FIREWALL_PACKAGE" "$FIREWALL_ALLOWED"
}

validate_dns_environment() {
    if ! require_root || ! need_command uci || ! need_command mkdir || ! need_command rmdir || ! need_command rm; then
        return 1
    fi
    if ! validate_paths || ! validate_dnsmasq_target; then
        return 1
    fi
    if [ ! -x "$INIT_DIR/dnsmasq" ]; then
        err "dnsmasq init script is missing or not executable: $INIT_DIR/dnsmasq"
        return 1
    fi
    if ! acquire_lock || ! init_private_uci "$DHCP_PACKAGE"; then
        return 1
    fi
    if ! resolve_dnsmasq_target; then
        return 1
    fi
    return 0
}

validate_firewall_environment() {
    if ! require_root || ! need_command uci || ! need_command mkdir || ! need_command rmdir || ! need_command rm; then
        return 1
    fi
    if ! validate_paths; then
        return 1
    fi
    if [ ! -x "$INIT_DIR/firewall" ]; then
        err "firewall init script is missing or not executable: $INIT_DIR/firewall"
        return 1
    fi
    if ! acquire_lock || ! init_private_uci "$FIREWALL_PACKAGE"; then
        return 1
    fi
    return 0
}

count_dns_rule() {
    RULE_COUNT=0
    RULE_OTHER_VALUES=""
    if RULE_VALUES=$(puci -q get "$DHCP_PACKAGE.$CANONICAL_TARGET.address" 2>/dev/null); then
        for RULE_VALUE in $RULE_VALUES; do
            if [ "$RULE_VALUE" = "$DNS_RULE" ]; then
                RULE_COUNT=$((RULE_COUNT + 1))
            else
                RULE_OTHER_VALUES="$RULE_OTHER_VALUES|$RULE_VALUE"
            fi
        done
    fi
    return 0
}

inspect_marker() {
    MARKER_STATE="absent"
    MARKER_OWNS=""
    if ! MARKER_FOUND_TYPE=$(puci -q get "$DHCP_PACKAGE.$MARKER_SECTION" 2>/dev/null); then
        return 0
    fi
    if [ "$MARKER_FOUND_TYPE" != "$MARKER_TYPE" ]; then
        MARKER_STATE="collision"
        return 0
    fi
    MARKER_FOUND_SCHEMA=$(puci -q get "$DHCP_PACKAGE.$MARKER_SECTION.schema" 2>/dev/null) || {
        MARKER_STATE="corrupt"
        return 0
    }
    MARKER_FOUND_TARGET=$(puci -q get "$DHCP_PACKAGE.$MARKER_SECTION.target" 2>/dev/null) || {
        MARKER_STATE="corrupt"
        return 0
    }
    MARKER_FOUND_RULE=$(puci -q get "$DHCP_PACKAGE.$MARKER_SECTION.rule" 2>/dev/null) || {
        MARKER_STATE="corrupt"
        return 0
    }
    MARKER_FOUND_OWNS=$(puci -q get "$DHCP_PACKAGE.$MARKER_SECTION.owns_address" 2>/dev/null) || {
        MARKER_STATE="corrupt"
        return 0
    }
    if [ "$MARKER_FOUND_SCHEMA" != "$MARKER_SCHEMA" ]; then
        MARKER_STATE="corrupt"
        return 0
    fi
    case "$MARKER_FOUND_OWNS" in
        0|1) ;;
        *) MARKER_STATE="corrupt"; return 0 ;;
    esac
    MARKER_SHOW=$(puci -q show "$DHCP_PACKAGE.$MARKER_SECTION" 2>/dev/null) || {
        MARKER_STATE="corrupt"
        return 0
    }
    MARKER_LINE_COUNT=0
    MARKER_OLD_IFS=$IFS
    IFS='
'
    for MARKER_LINE in $MARKER_SHOW; do
        MARKER_LINE_COUNT=$((MARKER_LINE_COUNT + 1))
    done
    IFS=$MARKER_OLD_IFS
    if [ "$MARKER_LINE_COUNT" -ne 5 ]; then
        MARKER_STATE="corrupt"
        return 0
    fi
    MARKER_OWNS=$MARKER_FOUND_OWNS
    if [ "$MARKER_FOUND_TARGET" != "$CANONICAL_TARGET" ] || [ "$MARKER_FOUND_RULE" != "$DNS_RULE" ]; then
        MARKER_STATE="drift"
        return 0
    fi
    MARKER_STATE="valid"
    return 0
}

create_marker() {
    CREATE_OWNS=$1
    puci set "$DHCP_PACKAGE.$MARKER_SECTION=$MARKER_TYPE" || return 1
    puci set "$DHCP_PACKAGE.$MARKER_SECTION.schema=$MARKER_SCHEMA" || return 1
    puci set "$DHCP_PACKAGE.$MARKER_SECTION.target=$CANONICAL_TARGET" || return 1
    puci set "$DHCP_PACKAGE.$MARKER_SECTION.rule=$DNS_RULE" || return 1
    puci set "$DHCP_PACKAGE.$MARKER_SECTION.owns_address=$CREATE_OWNS" || return 1
    return 0
}

verify_marker() {
    VERIFY_OWNS=$1
    inspect_marker
    [ "$MARKER_STATE" = "valid" ] && [ "$MARKER_OWNS" = "$VERIFY_OWNS" ]
}

revert_uncommitted() {
    REVERT_PACKAGE=$1
    if ! puci revert "$REVERT_PACKAGE" >/dev/null 2>&1; then
        err "rollback failed while reverting uncommitted $REVERT_PACKAGE changes"
        return 1
    fi
    return 0
}

restart_dnsmasq() {
    "$INIT_DIR/dnsmasq" restart
}

restart_firewall() {
    "$INIT_DIR/firewall" restart
}

verify_dns_on_prestate() {
    inspect_marker
    count_dns_rule
    [ "$MARKER_STATE" = "absent" ] && [ "$RULE_COUNT" -eq "$DNS_PRE_RULE_COUNT" ] && [ "$RULE_OTHER_VALUES" = "$DNS_PRE_OTHER_VALUES" ]
}

rollback_dns_on_committed() {
    ROLLBACK_CHANGED=0
    inspect_marker
    count_dns_rule
    case "$MARKER_STATE" in
        absent) ;;
        valid)
            if [ "$MARKER_OWNS" != "$DNS_ON_OWNS" ]; then
                err "rollback refused: marker ownership changed unexpectedly"
                return 1
            fi
            puci delete "$DHCP_PACKAGE.$MARKER_SECTION" || return 1
            ROLLBACK_CHANGED=1
            ;;
        corrupt)
            if [ "${MARKER_FOUND_TYPE:-}" != "$MARKER_TYPE" ]; then
                err "rollback refused: corrupt marker is not tool-owned"
                return 1
            fi
            puci delete "$DHCP_PACKAGE.$MARKER_SECTION" || return 1
            ROLLBACK_CHANGED=1
            ;;
        collision|drift)
            err "rollback refused: marker changed unexpectedly"
            return 1
            ;;
    esac
    if [ "$DNS_ON_ADDED_RULE" -eq 1 ]; then
        case "$RULE_COUNT" in
            0) ;;
            1) puci del_list "$DHCP_PACKAGE.$CANONICAL_TARGET.address=$DNS_RULE" || return 1; ROLLBACK_CHANGED=1 ;;
            *) err "rollback refused: matching DNS rule count changed unexpectedly"; return 1 ;;
        esac
    fi
    if [ "$ROLLBACK_CHANGED" -eq 0 ]; then
        verify_dns_on_prestate
        return $?
    fi
    if ! dhcp_changes_are_scoped || ! commit_private_changes "$DHCP_PACKAGE"; then
        err "rollback could not safely commit restored DHCP configuration"
        puci revert "$DHCP_PACKAGE" >/dev/null 2>&1
        return 1
    fi
    if ! verify_dns_on_prestate; then
        err "rollback verification did not match the original DHCP state"
        return 1
    fi
    restart_dnsmasq || { err "rollback restored UCI but dnsmasq failed to restart"; return 1; }
    return 0
}

verify_dns_on_committed() {
    inspect_marker
    count_dns_rule
    [ "$MARKER_STATE" = "valid" ] &&
    [ "$MARKER_OWNS" = "$DNS_ON_OWNS" ] &&
    [ "$RULE_OTHER_VALUES" = "$DNS_PRE_OTHER_VALUES" ] || return 1
    if [ "$DNS_ON_ADDED_RULE" -eq 1 ]; then
        [ "$RULE_COUNT" -eq 1 ]
    else
        [ "$RULE_COUNT" -eq "$DNS_PRE_RULE_COUNT" ]
    fi
}

verify_dns_off_prestate() {
    inspect_marker
    count_dns_rule
    [ "$MARKER_STATE" = "valid" ] && [ "$MARKER_OWNS" = "$DNS_OFF_OWNS" ] && [ "$RULE_COUNT" -eq "$DNS_PRE_RULE_COUNT" ] && [ "$RULE_OTHER_VALUES" = "$DNS_PRE_OTHER_VALUES" ]
}

verify_dns_off_committed() {
    inspect_marker
    count_dns_rule
    [ "$MARKER_STATE" = "absent" ] &&
    [ "$RULE_OTHER_VALUES" = "$DNS_PRE_OTHER_VALUES" ] || return 1
    if [ "$DNS_OFF_OWNS" = "1" ]; then
        [ "$RULE_COUNT" -eq 0 ]
    else
        [ "$RULE_COUNT" -eq "$DNS_PRE_RULE_COUNT" ]
    fi
}

rollback_dns_off_committed() {
    ROLLBACK_CHANGED=0
    inspect_marker
    count_dns_rule
    case "$MARKER_STATE" in
        absent) create_marker "$DNS_OFF_OWNS" || return 1; ROLLBACK_CHANGED=1 ;;
        valid)
            [ "$MARKER_OWNS" = "$DNS_OFF_OWNS" ] || { err "rollback refused: marker ownership changed"; return 1; }
            ;;
        corrupt)
            if [ "${MARKER_FOUND_TYPE:-}" != "$MARKER_TYPE" ]; then
                err "rollback refused: corrupt marker is not tool-owned"
                return 1
            fi
            puci delete "$DHCP_PACKAGE.$MARKER_SECTION" || return 1
            create_marker "$DNS_OFF_OWNS" || return 1
            ROLLBACK_CHANGED=1
            ;;
        collision|drift) err "rollback refused: marker changed unexpectedly"; return 1 ;;
    esac
    if [ "$DNS_OFF_REMOVED_RULE" -eq 1 ]; then
        case "$RULE_COUNT" in
            0) puci add_list "$DHCP_PACKAGE.$CANONICAL_TARGET.address=$DNS_RULE" || return 1; ROLLBACK_CHANGED=1 ;;
            1) ;;
            *) err "rollback refused: matching DNS rule count changed unexpectedly"; return 1 ;;
        esac
    fi
    if [ "$ROLLBACK_CHANGED" -eq 0 ]; then
        verify_dns_off_prestate
        return $?
    fi
    if ! dhcp_changes_are_scoped || ! commit_private_changes "$DHCP_PACKAGE"; then
        err "rollback could not safely commit restored DHCP configuration"
        puci revert "$DHCP_PACKAGE" >/dev/null 2>&1
        return 1
    fi
    if ! verify_dns_off_prestate; then
        err "rollback verification did not match the original DHCP state"
        return 1
    fi
    restart_dnsmasq || { err "rollback restored UCI but dnsmasq failed to restart"; return 1; }
    return 0
}

dns_status() {
    if ! validate_dns_environment; then
        return 4
    fi
    if ! package_is_clean "$DHCP_PACKAGE"; then
        say "error: dhcp has pending UCI changes"
        return 4
    fi
    inspect_marker
    count_dns_rule
    case "$MARKER_STATE" in
        absent)
            if [ "$RULE_COUNT" -eq 0 ]; then
                say "disabled: no managed marker or matching DNS rule"
                return 1
            fi
            say "enabled-external: matching DNS rule exists without this tool's marker"
            return 2
            ;;
        collision)
            say "error: marker name is occupied by incompatible section type '$MARKER_FOUND_TYPE'"
            return 4
            ;;
        corrupt)
            say "error: corrupt marker is missing or has invalid schema fields; external rules were not changed"
            return 4
            ;;
        drift)
            say "drift: marker target or rule differs from this invocation"
            return 3
            ;;
        valid)
            if [ "$MARKER_OWNS" = "1" ] && [ "$RULE_COUNT" -eq 1 ]; then
                say "enabled-owned: matching DNS rule is owned by this tool"
                return 0
            fi
            if [ "$MARKER_OWNS" = "0" ] && [ "$RULE_COUNT" -ge 1 ]; then
                say "enabled-external: matching pre-existing DNS rule is preserved"
                return 2
            fi
            say "drift: marker ownership and DNS rule state do not agree"
            return 3
            ;;
    esac
    say "error: unknown marker state"
    return 4
}

dns_on() {
    if ! validate_dns_environment || ! package_is_clean "$DHCP_PACKAGE"; then
        return 1
    fi
    inspect_marker
    count_dns_rule
    case "$MARKER_STATE" in
        valid)
            if [ "$MARKER_OWNS" = "1" ] && [ "$RULE_COUNT" -eq 1 ]; then
                say "already enabled-owned"
                return 0
            fi
            if [ "$MARKER_OWNS" = "0" ] && [ "$RULE_COUNT" -ge 1 ]; then
                say "already enabled-external"
                return 0
            fi
            err "refusing to enable: marker and DNS rule have drifted"
            return 1
            ;;
        absent) ;;
        collision)
            err "refusing incompatible marker collision at $DHCP_PACKAGE.$MARKER_SECTION"
            return 1
            ;;
        corrupt)
            err "refusing to change DNS: marker is corrupt; matching rules are preserved"
            return 1
            ;;
        drift)
            err "refusing to change DNS: marker target/rule does not match this invocation"
            return 1
            ;;
    esac

    DNS_PRE_RULE_COUNT=$RULE_COUNT
    DNS_PRE_OTHER_VALUES=$RULE_OTHER_VALUES
    DNS_ON_ADDED_RULE=0
    if [ "$RULE_COUNT" -eq 0 ]; then
        DNS_ON_OWNS=1
        if ! puci add_list "$DHCP_PACKAGE.$CANONICAL_TARGET.address=$DNS_RULE"; then
            err "failed to stage the DNS rule"
            revert_uncommitted "$DHCP_PACKAGE"
            return 1
        fi
        DNS_ON_ADDED_RULE=1
    else
        DNS_ON_OWNS=0
    fi
    if ! create_marker "$DNS_ON_OWNS"; then
        err "failed to stage the ownership marker"
        if ! revert_uncommitted "$DHCP_PACKAGE" || ! verify_dns_on_prestate; then
            err "partial-state error: could not verify rollback"
            return 2
        fi
        return 1
    fi
    count_dns_rule
    if ! verify_marker "$DNS_ON_OWNS" || [ "$RULE_COUNT" -lt 1 ] || [ "$RULE_OTHER_VALUES" != "$DNS_PRE_OTHER_VALUES" ]; then
        err "staged DHCP configuration failed verification"
        if ! revert_uncommitted "$DHCP_PACKAGE" || ! verify_dns_on_prestate; then
            err "partial-state error: could not verify rollback"
            return 2
        fi
        return 1
    fi
    if ! dhcp_changes_are_scoped || ! commit_private_changes "$DHCP_PACKAGE"; then
        err "failed to safely commit DHCP configuration"
        if [ "${COMMIT_PARTIAL:-0}" -eq 1 ]; then
            err "partial-state error: ordinary UCI deltas remain uncommitted; service was not restarted"
            return 2
        fi
        if ! revert_uncommitted "$DHCP_PACKAGE" || ! verify_dns_on_prestate; then
            err "partial-state error: commit may have changed DHCP state"
            return 2
        fi
        return 1
    fi
    if ! verify_dns_on_committed; then
        err "committed DHCP state does not match the validated enable operation; attempting rollback"
        if rollback_dns_on_committed; then
            err "enable commit was incomplete and was rolled back"
            return 1
        fi
        err "partial-state error: incomplete enable commit could not be rolled back"
        return 2
    fi
    if ! restart_dnsmasq; then
        err "dnsmasq restart failed; attempting best-effort semantic rollback"
        if rollback_dns_on_committed; then
            err "enable failed and was rolled back"
            return 1
        fi
        err "partial-state error: enable failed and rollback was incomplete"
        return 2
    fi
    say "enabled: $DNS_RULE on $CANONICAL_TARGET (owns_address=$DNS_ON_OWNS)"
    return 0
}

dns_off() {
    if ! validate_dns_environment || ! package_is_clean "$DHCP_PACKAGE"; then
        return 1
    fi
    inspect_marker
    count_dns_rule
    case "$MARKER_STATE" in
        absent)
            if [ "$RULE_COUNT" -gt 0 ]; then
                say "already unmanaged: matching external DNS rule was preserved"
            else
                say "already disabled"
            fi
            return 0
            ;;
        collision)
            err "refusing incompatible marker collision at $DHCP_PACKAGE.$MARKER_SECTION"
            return 1
            ;;
        corrupt)
            err "refusing to disable: marker is corrupt; matching rules are preserved"
            return 1
            ;;
        drift)
            err "refusing to disable: marker target/rule does not match this invocation"
            return 1
            ;;
        valid) ;;
    esac
    if [ "$MARKER_OWNS" = "1" ] && [ "$RULE_COUNT" -ne 1 ]; then
        err "refusing to disable: owned marker and DNS rule have drifted"
        return 1
    fi
    if [ "$MARKER_OWNS" = "0" ] && [ "$RULE_COUNT" -lt 1 ]; then
        err "refusing to disable: external marker and DNS rule have drifted"
        return 1
    fi

    DNS_OFF_OWNS=$MARKER_OWNS
    DNS_PRE_RULE_COUNT=$RULE_COUNT
    DNS_PRE_OTHER_VALUES=$RULE_OTHER_VALUES
    DNS_OFF_REMOVED_RULE=0
    if [ "$MARKER_OWNS" = "1" ]; then
        if ! puci del_list "$DHCP_PACKAGE.$CANONICAL_TARGET.address=$DNS_RULE"; then
            err "failed to stage removal of the owned DNS rule"
            revert_uncommitted "$DHCP_PACKAGE"
            return 1
        fi
        DNS_OFF_REMOVED_RULE=1
    fi
    if ! puci delete "$DHCP_PACKAGE.$MARKER_SECTION"; then
        err "failed to stage marker removal"
        if ! revert_uncommitted "$DHCP_PACKAGE" || ! verify_dns_off_prestate; then
            err "partial-state error: could not verify rollback"
            return 2
        fi
        return 1
    fi
    inspect_marker
    count_dns_rule
    if [ "$MARKER_STATE" != "absent" ] || [ "$RULE_OTHER_VALUES" != "$DNS_PRE_OTHER_VALUES" ] || { [ "$DNS_OFF_OWNS" = "1" ] && [ "$RULE_COUNT" -ne 0 ]; } || { [ "$DNS_OFF_OWNS" = "0" ] && [ "$RULE_COUNT" -lt 1 ]; }; then
        err "staged DHCP disable failed verification"
        if ! revert_uncommitted "$DHCP_PACKAGE" || ! verify_dns_off_prestate; then
            err "partial-state error: could not verify rollback"
            return 2
        fi
        return 1
    fi
    if ! dhcp_changes_are_scoped || ! commit_private_changes "$DHCP_PACKAGE"; then
        err "failed to safely commit DHCP configuration"
        if [ "${COMMIT_PARTIAL:-0}" -eq 1 ]; then
            err "partial-state error: ordinary UCI deltas remain uncommitted; service was not restarted"
            return 2
        fi
        if ! revert_uncommitted "$DHCP_PACKAGE" || ! verify_dns_off_prestate; then
            err "partial-state error: commit may have changed DHCP state"
            return 2
        fi
        return 1
    fi
    if ! verify_dns_off_committed; then
        err "committed DHCP state does not match the validated disable operation; attempting rollback"
        if rollback_dns_off_committed; then
            err "disable commit was incomplete and was rolled back"
            return 1
        fi
        err "partial-state error: incomplete disable commit could not be rolled back"
        return 2
    fi
    if ! restart_dnsmasq; then
        err "dnsmasq restart failed; attempting best-effort semantic rollback"
        if rollback_dns_off_committed; then
            err "disable failed and was rolled back"
            return 1
        fi
        err "partial-state error: disable failed and rollback was incomplete"
        return 2
    fi
    if [ "$DNS_OFF_OWNS" = "1" ]; then
        say "disabled: owned DNS rule and marker removed"
    else
        say "disabled: marker removed; external DNS rule preserved"
    fi
    return 0
}

validate_hardening_source() {
    case "$1" in
        ''|*[!A-Fa-f0-9:./]*)
            err "invalid hardening source: expected a MAC address or IPv4 address/CIDR"
            return 1
            ;;
    esac
    if ! need_command awk; then
        return 1
    fi
    SOURCE_RESULT=$(printf '%s\n' "$1" | awk '
function digits(s) { return s ~ /^[0-9]+$/ }
function ipv4(a, x,n,i) {
    n=split(a,x,"."); if (n != 4) return 0
    for (i=1;i<=4;i++) if (!digits(x[i]) || x[i] < 0 || x[i] > 255) return 0
    return 1
}
{
    s=$0
    n=split(s,m,":")
    if (n == 6) {
        ok=1
        for (i=1;i<=6;i++) if (m[i] !~ /^[0-9A-Fa-f][0-9A-Fa-f]$/) ok=0
        if (ok) { print "mac:" tolower(s); exit 0 }
    }
    slash=index(s,"/")
    if (slash) {
        a=substr(s,1,slash-1); prefix=substr(s,slash+1)
        if (index(prefix,"/") || !digits(prefix)) exit 1
    } else { a=s; prefix="" }
    if (ipv4(a)) {
        if (prefix != "" && prefix > 32) exit 1
        print "ip:" s; exit 0
    }
    exit 1
}' 2>/dev/null) || {
        err "invalid hardening source: expected a MAC address or IPv4 address/CIDR; IPv6 is intentionally rejected"
        return 1
    }
    HARDEN_KIND=${SOURCE_RESULT%%:*}
    HARDEN_SOURCE=${SOURCE_RESULT#*:}
    if [ -z "$HARDEN_KIND" ] || [ -z "$HARDEN_SOURCE" ]; then
        err "invalid hardening source"
        return 1
    fi
    return 0
}

inspect_firewall_section() {
    FW_STATE="absent"
    FW_SOURCE=""
    FW_KIND=""
    if ! FW_TYPE=$(puci -q get "$FIREWALL_PACKAGE.$FIREWALL_SECTION" 2>/dev/null); then
        return 0
    fi
    if [ "$FW_TYPE" != "redirect" ]; then
        FW_STATE="collision"
        return 0
    fi
    FW_GOT_NAME=$(puci -q get "$FIREWALL_PACKAGE.$FIREWALL_SECTION.name" 2>/dev/null) || { FW_STATE="drift"; return 0; }
    FW_GOT_SRC=$(puci -q get "$FIREWALL_PACKAGE.$FIREWALL_SECTION.src" 2>/dev/null) || { FW_STATE="drift"; return 0; }
    FW_GOT_DPORT=$(puci -q get "$FIREWALL_PACKAGE.$FIREWALL_SECTION.src_dport" 2>/dev/null) || { FW_STATE="drift"; return 0; }
    FW_GOT_PROTO=$(puci -q get "$FIREWALL_PACKAGE.$FIREWALL_SECTION.proto" 2>/dev/null) || { FW_STATE="drift"; return 0; }
    FW_GOT_TARGET=$(puci -q get "$FIREWALL_PACKAGE.$FIREWALL_SECTION.target" 2>/dev/null) || { FW_STATE="drift"; return 0; }
    FW_GOT_DEST_PORT=$(puci -q get "$FIREWALL_PACKAGE.$FIREWALL_SECTION.dest_port" 2>/dev/null) || { FW_STATE="drift"; return 0; }
    FW_GOT_FAMILY=$(puci -q get "$FIREWALL_PACKAGE.$FIREWALL_SECTION.family" 2>/dev/null) || { FW_STATE="drift"; return 0; }
    if [ "$FW_GOT_NAME" != "$FIREWALL_NAME" ] || [ "$FW_GOT_SRC" != "lan" ] || [ "$FW_GOT_DPORT" != "53" ] || [ "$FW_GOT_PROTO" != "tcp udp" ] || [ "$FW_GOT_TARGET" != "DNAT" ] || [ "$FW_GOT_DEST_PORT" != "53" ] || [ "$FW_GOT_FAMILY" != "ipv4" ]; then
        FW_STATE="drift"
        return 0
    fi
    FW_MAC=$(puci -q get "$FIREWALL_PACKAGE.$FIREWALL_SECTION.src_mac" 2>/dev/null || true)
    FW_IP=$(puci -q get "$FIREWALL_PACKAGE.$FIREWALL_SECTION.src_ip" 2>/dev/null || true)
    if [ -n "$FW_MAC" ] && [ -z "$FW_IP" ]; then
        FW_KIND="mac"
        FW_SOURCE=$FW_MAC
    elif [ -n "$FW_IP" ] && [ -z "$FW_MAC" ]; then
        FW_KIND="ip"
        FW_SOURCE=$FW_IP
    else
        FW_STATE="drift"
        return 0
    fi
    FW_SHOW=$(puci -q show "$FIREWALL_PACKAGE.$FIREWALL_SECTION" 2>/dev/null) || { FW_STATE="drift"; return 0; }
    FW_LINE_COUNT=0
    OLD_IFS=$IFS
    IFS='
'
    for FW_LINE in $FW_SHOW; do
        FW_LINE_COUNT=$((FW_LINE_COUNT + 1))
    done
    IFS=$OLD_IFS
    if [ "$FW_LINE_COUNT" -ne 9 ]; then
        FW_STATE="drift"
        return 0
    fi
    FW_STATE="valid"
    return 0
}

create_firewall_section() {
    puci set "$FIREWALL_PACKAGE.$FIREWALL_SECTION=redirect" || return 1
    puci set "$FIREWALL_PACKAGE.$FIREWALL_SECTION.name=$FIREWALL_NAME" || return 1
    puci set "$FIREWALL_PACKAGE.$FIREWALL_SECTION.src=lan" || return 1
    puci set "$FIREWALL_PACKAGE.$FIREWALL_SECTION.src_dport=53" || return 1
    puci set "$FIREWALL_PACKAGE.$FIREWALL_SECTION.proto=tcp udp" || return 1
    puci set "$FIREWALL_PACKAGE.$FIREWALL_SECTION.target=DNAT" || return 1
    puci set "$FIREWALL_PACKAGE.$FIREWALL_SECTION.dest_port=53" || return 1
    puci set "$FIREWALL_PACKAGE.$FIREWALL_SECTION.family=ipv4" || return 1
    if [ "$HARDEN_KIND" = "mac" ]; then
        puci set "$FIREWALL_PACKAGE.$FIREWALL_SECTION.src_mac=$HARDEN_SOURCE" || return 1
    else
        puci set "$FIREWALL_PACKAGE.$FIREWALL_SECTION.src_ip=$HARDEN_SOURCE" || return 1
    fi
    return 0
}

verify_firewall_absent() {
    inspect_firewall_section
    [ "$FW_STATE" = "absent" ]
}

verify_firewall_prestate() {
    inspect_firewall_section
    [ "$FW_STATE" = "valid" ] && [ "$FW_KIND" = "$FW_PRE_KIND" ] && [ "$FW_SOURCE" = "$FW_PRE_SOURCE" ]
}

rollback_harden_on_committed() {
    inspect_firewall_section
    case "$FW_STATE" in
        absent) return 0 ;;
        valid)
            if [ "$FW_KIND" != "$HARDEN_KIND" ] || [ "$FW_SOURCE" != "$HARDEN_SOURCE" ]; then
                err "rollback refused: hardening target changed unexpectedly"
                return 1
            fi
            ;;
        drift)
            [ "${FW_TYPE:-}" = "redirect" ] || { err "rollback refused: partial section is not a redirect"; return 1; }
            ;;
        collision) err "rollback refused: hardening section type changed unexpectedly"; return 1 ;;
    esac
    if ! puci delete "$FIREWALL_PACKAGE.$FIREWALL_SECTION" || ! firewall_changes_are_scoped || ! commit_private_changes "$FIREWALL_PACKAGE"; then
        err "rollback could not safely remove/commit the hardening section"
        puci revert "$FIREWALL_PACKAGE" >/dev/null 2>&1
        return 1
    fi
    verify_firewall_absent || return 1
    restart_firewall || { err "rollback restored UCI but firewall failed to restart"; return 1; }
    return 0
}

rollback_harden_off_committed() {
    inspect_firewall_section
    case "$FW_STATE" in
        valid)
            [ "$FW_KIND" = "$FW_PRE_KIND" ] && [ "$FW_SOURCE" = "$FW_PRE_SOURCE" ]
            return $?
            ;;
        absent) ;;
        collision|drift) err "rollback refused: hardening section changed unexpectedly"; return 1 ;;
    esac
    HARDEN_KIND=$FW_PRE_KIND
    HARDEN_SOURCE=$FW_PRE_SOURCE
    if ! create_firewall_section || ! firewall_changes_are_scoped || ! commit_private_changes "$FIREWALL_PACKAGE"; then
        err "rollback could not safely restore/commit the hardening section"
        puci revert "$FIREWALL_PACKAGE" >/dev/null 2>&1
        return 1
    fi
    verify_firewall_prestate || return 1
    restart_firewall || { err "rollback restored UCI but firewall failed to restart"; return 1; }
    return 0
}

harden_status() {
    if ! validate_firewall_environment; then return 4; fi
    if ! package_is_clean "$FIREWALL_PACKAGE"; then
        say "error: firewall has pending UCI changes"
        return 4
    fi
    inspect_firewall_section
    case "$FW_STATE" in
        absent) say "disabled: no managed classic-DNS redirect"; return 1 ;;
        valid) say "enabled: classic DNS redirect for $FW_KIND $FW_SOURCE"; return 0 ;;
        collision) say "drift: hardening section name is occupied by type '$FW_TYPE'"; return 3 ;;
        drift) say "drift: hardening section does not match the deterministic schema"; return 3 ;;
    esac
    say "error: unknown firewall state"
    return 4
}

harden_on() {
    if ! validate_hardening_source "$1"; then return 1; fi
    if ! validate_firewall_environment || ! package_is_clean "$FIREWALL_PACKAGE"; then return 1; fi
    inspect_firewall_section
    case "$FW_STATE" in
        valid)
            if [ "$FW_KIND" = "$HARDEN_KIND" ] && [ "$FW_SOURCE" = "$HARDEN_SOURCE" ]; then
                say "already hardened for $FW_KIND $FW_SOURCE"
                return 0
            fi
            err "hardening section already targets $FW_KIND $FW_SOURCE; run harden-off first"
            return 1
            ;;
        absent) ;;
        collision|drift)
            err "refusing hardening section collision/drift at $FIREWALL_PACKAGE.$FIREWALL_SECTION"
            return 1
            ;;
    esac
    if ! create_firewall_section; then
        err "failed to stage firewall hardening"
        if ! revert_uncommitted "$FIREWALL_PACKAGE" || ! verify_firewall_absent; then
            err "partial-state error: could not verify firewall rollback"
            return 2
        fi
        return 1
    fi
    inspect_firewall_section
    if [ "$FW_STATE" != "valid" ] || [ "$FW_KIND" != "$HARDEN_KIND" ] || [ "$FW_SOURCE" != "$HARDEN_SOURCE" ]; then
        err "staged firewall hardening failed verification"
        if ! revert_uncommitted "$FIREWALL_PACKAGE" || ! verify_firewall_absent; then
            err "partial-state error: could not verify firewall rollback"
            return 2
        fi
        return 1
    fi
    if ! firewall_changes_are_scoped || ! commit_private_changes "$FIREWALL_PACKAGE"; then
        err "failed to safely commit firewall hardening"
        if [ "${COMMIT_PARTIAL:-0}" -eq 1 ]; then
            err "partial-state error: ordinary UCI deltas remain uncommitted; firewall was not restarted"
            return 2
        fi
        if ! revert_uncommitted "$FIREWALL_PACKAGE" || ! verify_firewall_absent; then
            err "partial-state error: firewall commit may have changed state"
            return 2
        fi
        return 1
    fi
    inspect_firewall_section
    if [ "$FW_STATE" != "valid" ] || [ "$FW_KIND" != "$HARDEN_KIND" ] || [ "$FW_SOURCE" != "$HARDEN_SOURCE" ]; then
        err "committed firewall state does not match the validated hardening operation; attempting rollback"
        if rollback_harden_on_committed; then
            err "incomplete hardening commit was rolled back"
            return 1
        fi
        err "partial-state error: incomplete hardening commit could not be rolled back"
        return 2
    fi
    if ! restart_firewall; then
        err "firewall restart failed; attempting best-effort semantic rollback"
        if rollback_harden_on_committed; then
            err "hardening failed and was rolled back"
            return 1
        fi
        err "partial-state error: hardening failed and rollback was incomplete"
        return 2
    fi
    say "hardening enabled for $HARDEN_KIND $HARDEN_SOURCE (TCP+UDP port 53 only)"
    return 0
}

harden_off() {
    if ! validate_firewall_environment || ! package_is_clean "$FIREWALL_PACKAGE"; then return 1; fi
    inspect_firewall_section
    case "$FW_STATE" in
        absent) say "hardening already disabled"; return 0 ;;
        valid) ;;
        collision|drift)
            err "refusing to remove colliding/drifted hardening section"
            return 1
            ;;
    esac
    FW_PRE_KIND=$FW_KIND
    FW_PRE_SOURCE=$FW_SOURCE
    if ! puci delete "$FIREWALL_PACKAGE.$FIREWALL_SECTION"; then
        err "failed to stage hardening removal"
        puci revert "$FIREWALL_PACKAGE" >/dev/null 2>&1
        return 1
    fi
    if ! verify_firewall_absent; then
        err "staged hardening removal failed verification"
        if ! revert_uncommitted "$FIREWALL_PACKAGE" || ! verify_firewall_prestate; then
            err "partial-state error: could not verify firewall rollback"
            return 2
        fi
        return 1
    fi
    if ! firewall_changes_are_scoped || ! commit_private_changes "$FIREWALL_PACKAGE"; then
        err "failed to safely commit hardening removal"
        if [ "${COMMIT_PARTIAL:-0}" -eq 1 ]; then
            err "partial-state error: ordinary UCI deltas remain uncommitted; firewall was not restarted"
            return 2
        fi
        if ! revert_uncommitted "$FIREWALL_PACKAGE" || ! verify_firewall_prestate; then
            err "partial-state error: firewall commit may have changed state"
            return 2
        fi
        return 1
    fi
    if ! verify_firewall_absent; then
        err "committed firewall state does not match the validated hardening removal; attempting rollback"
        if rollback_harden_off_committed; then
            err "incomplete hardening removal was rolled back"
            return 1
        fi
        err "partial-state error: incomplete hardening removal could not be rolled back"
        return 2
    fi
    if ! restart_firewall; then
        err "firewall restart failed; attempting best-effort semantic rollback"
        if rollback_harden_off_committed; then
            err "hardening removal failed and was rolled back"
            return 1
        fi
        err "partial-state error: hardening removal failed and rollback was incomplete"
        return 2
    fi
    say "hardening disabled"
    return 0
}

COMMAND=${1:-help}
case "$COMMAND" in
    help|-h|--help)
        [ "$#" -eq 1 ] || { usage >&2; exit 64; }
        usage
        exit 0
        ;;
    on)
        [ "$#" -eq 1 ] || { usage >&2; exit 64; }
        dns_on
        exit $?
        ;;
    off)
        [ "$#" -eq 1 ] || { usage >&2; exit 64; }
        dns_off
        exit $?
        ;;
    status)
        [ "$#" -eq 1 ] || { usage >&2; exit 64; }
        dns_status
        exit $?
        ;;
    harden-on)
        [ "$#" -eq 2 ] || { usage >&2; exit 64; }
        harden_on "$2"
        exit $?
        ;;
    harden-off)
        [ "$#" -eq 1 ] || { usage >&2; exit 64; }
        harden_off
        exit $?
        ;;
    harden-status)
        [ "$#" -eq 1 ] || { usage >&2; exit 64; }
        harden_status
        exit $?
        ;;
    *)
        err "unknown command: $COMMAND"
        usage >&2
        exit 64
        ;;
esac
