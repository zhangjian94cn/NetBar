#!/bin/zsh
set -euo pipefail

SSH=/usr/bin/ssh
PLUTIL=/usr/bin/plutil
IFCONFIG=/sbin/ifconfig
PING=/sbin/ping
CURL=/usr/bin/curl
ROOT_DIR="${0:A:h:h}"
PROFILE="$ROOT_DIR/Sources/NetBar/Resources/MiniLinkHelper/MacMiniLinkProfile.plist"
profile_value() { "$PLUTIL" -extract "$1" raw -o - "$PROFILE"; }
REMOTE_HOST="$(profile_value managementMiniAddress)"
LOCAL_ALIAS="$(profile_value managementLocalAddress)"
REMOTE_USER="$(profile_value miniSSHUser)"
HOST_ALIAS="$(profile_value sshHostKeyAlias)"
LOCAL_HELPER=/Library/PrivilegedHelperTools/com.zjah.NetBarRouteSafetyHelper
HELPER=/Library/PrivilegedHelperTools/com.zjah.NetBarMiniLinkHelper

fail() {
    print -u2 -- "$1"
    exit 1
}

remote() {
    "$SSH" \
        -o BatchMode=yes \
        -o ConnectTimeout=5 \
        -o StrictHostKeyChecking=yes \
        -o HostKeyAlias="$HOST_ALIAS" \
        "$REMOTE_USER@$REMOTE_HOST" "$@"
}

json_value() {
    local key="$1" json="$2"
    print -rn -- "$json" | "$PLUTIL" -extract "$key" raw -o - -- -
}

sharing_facts_consistency() {
    local launch_output live_process live_forwarding helper_process helper_forwarding conflict
    helper_json="$(remote /usr/bin/sudo -n "$HELPER" status)" || fail "Mini Helper v5 status unavailable"
    [[ "$(json_value protocolVersion "$helper_json")" == "5" ]] || fail "Mini Helper protocol is not v5"
    launch_output="$(remote /bin/launchctl print system/com.apple.NetworkSharing 2>/dev/null || true)"
    [[ "$launch_output" == *"state = running"* && "$launch_output" == *"/usr/libexec/InternetSharing"* ]] \
        && live_process=true || live_process=false
    live_forwarding="$(remote /usr/sbin/sysctl -n net.inet.ip.forwarding 2>/dev/null || true)"
    [[ "$live_forwarding" == 0 || "$live_forwarding" == 1 ]] || fail "kernel forwarding unavailable"
    local observed epoch age
    observed="$(json_value guardianObservedAt "$helper_json")" || fail "Guardian timestamp missing"
    [[ "$observed" == "$(json_value guardian.observedAt "$helper_json")" ]] || fail "Guardian timestamp mismatch"
    epoch="$(/bin/date -ju -f '%Y-%m-%dT%H:%M:%SZ' "$observed" '+%s')" || fail "invalid Guardian timestamp"
    age=$(( $(/bin/date +%s) - epoch ))
    (( age >= -5 && age <= 45 )) || fail "Guardian observation stale or clock skewed"
    helper_process="$(json_value sharingProcessRunning "$helper_json")"
    helper_forwarding="$(json_value forwardingEnabled "$helper_json")"
    conflict="$(json_value evidenceConflict "$helper_json")"
    [[ "$helper_process" == "$live_process" ]] || fail "sharing process evidence mismatch"
    [[ "$helper_forwarding" == "$([[ "$live_forwarding" == "1" ]] && print true || print false)" ]] \
        || fail "kernel forwarding evidence mismatch"
    [[ "$helper_process" == "$(json_value guardian.sharingRunning "$helper_json")" &&
       "$helper_forwarding" == "$(json_value guardian.forwardingEnabled "$helper_json")" &&
       "$(json_value upstreamActive "$helper_json")" == "$(json_value guardian.carrierActive "$helper_json")" &&
       "$(json_value dhcpServerEnabled "$helper_json")" == "$(json_value guardian.dhcpServerEnabled "$helper_json")" &&
       "$(json_value sharingIntentEnabled "$helper_json")" == "$(json_value guardian.sharingIntentEnabled "$helper_json")" ]] \
        || fail "Guardian and live sharing facts disagree"
    [[ "$conflict" == "false" ]] || fail "Helper reports remote evidence conflict"
    print -- "sharing-facts-consistency: PASS process=$helper_process forwarding=$helper_forwarding"
}

mini_end_to_end_readiness() {
    sharing_facts_consistency
    local bridge_output success=false target http_code local_json gateway address key
    local_json="$(/usr/bin/sudo -n "$LOCAL_HELPER" status)" || fail "MacBook route helper unavailable"
    [[ "$(json_value protocolVersion "$local_json")" == 5 &&
       "$(json_value pendingTransaction "$local_json")" == false &&
       "$(json_value managementAddressReady "$local_json")" == true &&
       "$(json_value bridgeUsesDHCP "$local_json")" == true ]] || fail "MacBook route helper is not ready"
    [[ "$(json_value guardian.state "$helper_json")" == ready ]] || fail "Mini Guardian not ready"
    for key in configured upstreamActive sharingConfigured sharingIntentEnabled dhcpServerEnabled sharingProcessRunning forwardingEnabled; do
        [[ "$(json_value "$key" "$helper_json")" == true ]] || fail "Mini $key is not enabled"
    done
    gateway="$(/usr/sbin/ipconfig getoption bridge0 router)" || fail "bridge0 DHCP router missing"
    address="$(/usr/sbin/ipconfig getifaddr bridge0)" || fail "bridge0 DHCP address missing"
    [[ "$gateway" == "$(json_value serviceIPv4 "$helper_json")" && "$gateway" != "$REMOTE_HOST" &&
       "$address" != "$LOCAL_ALIAS" && "$address" != "$gateway" ]] || fail "DHCP lease does not match Mini sharing"
    bridge_output="$($IFCONFIG bridge0 2>/dev/null || true)"
    [[ "$bridge_output" == *"status: active"* ]] || fail "bridge0 carrier inactive"
    [[ "$bridge_output" == *"inet $LOCAL_ALIAS "* && "$bridge_output" == *"inet $address "* ]] || fail "bridge0 alias or lease missing"
    "$PING" -b bridge0 -S "$LOCAL_ALIAS" -c 1 -W 700 "$REMOTE_HOST" >/dev/null \
        || fail "Mac mini peer unreachable"
    for target in \
        https://www.apple.com/library/test/success.html \
        https://cp.cloudflare.com/generate_204; do
        http_code="$($CURL -q -4 -sS -o /dev/null -w '%{http_code}' \
            --connect-timeout 2 --max-time 4 --max-redirs 0 \
            --interface bridge0 --noproxy '*' "$target" 2>/dev/null || true)"
        if [[ ( "$target" == */generate_204 && "$http_code" == 204 ) || ( "$target" == */success.html && "$http_code" == 200 ) ]]; then
            success=true
            break
        fi
    done
    [[ "$success" == "true" ]] \
        || fail "MacBook bound TCP/TLS egress unavailable through bridge0 (ICMP is not used as readiness evidence)"
    print -- "mini-end-to-end-readiness: PASS peer=true boundTLS=true"
}

network_trace_replay() {
    local output
    output="$(cd "$ROOT_DIR" && /bin/bash scripts/ci-checks.sh direct-tests --filter \
        'testTwoFailedAutomaticReturnsWithinTenMinutesOpenCircuitForTenMinutes|testStormKeepsOnlyLatestPendingAndCancelsOldGeneration|testConfirmedForwardingLoss|testBlockedHelperDoesNotTryEveryWiFiOrBlameTheList|testBoundAccessAloneCannotQualifyInactiveMiniForAutomaticReturn')" \
        || { print -u2 -- "$output"; fail "network trace replay failed"; }
    local name
    for name in testTwoFailedAutomaticReturns testStormKeepsOnlyLatest testConfirmedForwardingLossRescues \
        testConfirmedForwardingLossWins testBlockedHelperDoesNotTry testBoundAccessAlone; do
        [[ "$output" == *"$name"* ]] || fail "missing replay case: $name"
    done
    print -- "network-trace-replay: PASS forwarding loss, blocked helper, return qualification and event coalescing"
}

[[ "$#" -eq 1 ]] || fail "usage: network-readiness-diagnostics.sh sharing-facts-consistency|mini-end-to-end-readiness|network-trace-replay"
case "$1" in
    sharing-facts-consistency) sharing_facts_consistency ;;
    mini-end-to-end-readiness) mini_end_to_end_readiness ;;
    network-trace-replay) network_trace_replay ;;
    *) fail "unsupported diagnostic command" ;;
esac
