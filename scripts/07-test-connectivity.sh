#!/usr/bin/env bash
# ==============================================================================
# Script: 07-test-connectivity.sh
# Safety: Safe on existing lab (Read-Only Verification).
#         Inspects actual ACL state automatically without assuming or modifying it.
# Target OS: Ubuntu 24.04 LTS
# Run on: ovn1 ONLY (10.97.0.176)
# Purpose: Validate OVN control plane (chassis, Geneve encap, logical switches,
#          logical router, port bindings) and data plane (A1->A2, B1->B2,
#          A1->A3 via lr-a, and HTTP TCP/8080 behavior matching actual ACL state).
#
# Pre-requisites for HTTP test:
#   On ovn2, run the test HTTP server in ns-a3:
#     sudo ip netns exec ns-a3 python3 -m http.server 8080 --bind 10.10.3.10
#
# Usage:
#   sudo bash scripts/07-test-connectivity.sh
#   sudo bash scripts/07-test-connectivity.sh --acl-state disabled
#   sudo bash scripts/07-test-connectivity.sh --acl-state enabled
# ==============================================================================

set -euo pipefail

# --- Configuration variables --------------------------------------------------
CENTRAL_IP="10.97.0.176"
A2_IP="10.10.1.11"
A3_IP="10.10.3.10"
B2_IP="10.10.2.11"
HTTP_PORT="8080"

PASS_COUNT=0
FAIL_COUNT=0

# --- Consistent logging helpers -----------------------------------------------
log_info() { printf '[INFO]  %s\n' "$*"; }
log_pass() { printf '[PASS]  %s\n' "$*"; PASS_COUNT=$((PASS_COUNT + 1)); }
log_fail() { printf '[FAIL]  %s\n' "$*" >&2; FAIL_COUNT=$((FAIL_COUNT + 1)); }

usage() {
    cat <<'EOF'
Usage: 07-test-connectivity.sh [--acl-state <enabled|disabled>]

Options:
  --acl-state enabled    Assert ls-a2 TCP/8080 ACL is present; verify HTTP times out and ICMP works
  --acl-state disabled   Assert ls-a2 TCP/8080 ACL is absent; verify HTTP succeeds and ICMP works
  (omitted)              Inspect actual ls-a2 ACL state automatically without assuming or changing it
  -h, --help             Show this help message
EOF
}

# --- Parse arguments ----------------------------------------------------------
EXPECTED_ACL_STATE="auto"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --acl-state)
            [[ $# -ge 2 ]] || { log_info "--acl-state requires an argument."; usage; exit 1; }
            EXPECTED_ACL_STATE="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            printf '[ERROR] Unknown argument: %s\n' "$1" >&2
            usage
            exit 1
            ;;
    esac
done

if [[ "$EXPECTED_ACL_STATE" != "auto" && "$EXPECTED_ACL_STATE" != "enabled" && "$EXPECTED_ACL_STATE" != "disabled" ]]; then
    printf '[ERROR] Invalid --acl-state. Must be enabled or disabled.\n' >&2
    usage
    exit 1
fi

# --- Pre-flight checks --------------------------------------------------------
if [[ "${EUID}" -ne 0 ]]; then
    printf '[ERROR] This script must be run as root (use sudo).\n' >&2
    exit 1
fi

for cmd in ovn-nbctl ovn-sbctl ip ping curl; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        printf '[ERROR] Required command not found: %s\n' "$cmd" >&2
        exit 1
    fi
done

if ! ip -4 -o addr show | awk '{print $4}' | cut -d/ -f1 | grep -Fxq "$CENTRAL_IP"; then
    printf '[ERROR] This script must run on ovn1 (%s) only.\n' "$CENTRAL_IP" >&2
    exit 1
fi

log_info "Expected initial ACL state on ls-a2: ${EXPECTED_ACL_STATE} (this script will NOT modify ACLs)."

# --- 1. Control-plane checks: Chassis & Geneve in Southbound DB ---------------
SB_OUTPUT="$(ovn-sbctl show)"
for chassis in ovn1 ovn2; do
    if printf '%s\n' "$SB_OUTPUT" | grep -Eq "Chassis \"?${chassis}\"?"; then
        log_pass "Chassis '${chassis}' registered in Southbound DB."
    else
        log_fail "Chassis '${chassis}' NOT found in Southbound DB."
    fi
done

if printf '%s\n' "$SB_OUTPUT" | grep -q "Encap geneve"; then
    log_pass "Geneve encapsulation configured in Southbound DB."
else
    log_fail "Geneve encapsulation NOT found in Southbound DB."
fi

# --- 2. Control-plane checks: Switches & Router in Northbound DB --------------
NB_OUTPUT="$(ovn-nbctl show)"
for sw in ls-a ls-a2 ls-b; do
    if printf '%s\n' "$NB_OUTPUT" | grep -q "(${sw})"; then
        log_pass "Logical switch '${sw}' exists."
    else
        log_fail "Logical switch '${sw}' NOT found."
    fi
done

if printf '%s\n' "$NB_OUTPUT" | grep -q "(lr-a)"; then
    log_pass "Logical router 'lr-a' exists."
else
    log_fail "Logical router 'lr-a' NOT found."
fi

# --- 3. Port binding & UP state checks ----------------------------------------
check_port_binding() {
    local port="$1"
    local expected_chassis="$2"
    local up_state
    local chassis_uuid
    local chassis_name

    # Query Northbound DB for port operational 'up' state (set when ovn-controller binds the port).
    up_state="$(ovn-nbctl --bare --columns=up find Logical_Switch_Port name="$port" 2>/dev/null || true)"
    if [[ "$up_state" == "true" ]]; then
        log_pass "Logical port '${port}' is up=true."
    else
        log_fail "Logical port '${port}' is not up (up='${up_state:-empty}')."
    fi

    # Query Southbound DB Port_Binding to confirm which chassis UUID owns this logical port.
    chassis_uuid="$(ovn-sbctl --bare --columns=chassis find Port_Binding logical_port="$port" 2>/dev/null || true)"
    if [[ -z "$chassis_uuid" ]]; then
        log_fail "Logical port '${port}' is not bound to any chassis."
        return
    fi

    chassis_name="$(ovn-sbctl --bare --columns=name find Chassis _uuid="$chassis_uuid" 2>/dev/null || true)"
    if [[ "$chassis_name" == "$expected_chassis" ]]; then
        log_pass "Logical port '${port}' bound to expected chassis '${expected_chassis}'."
    else
        log_fail "Logical port '${port}' bound to '${chassis_name:-unknown}' (expected '${expected_chassis}')."
    fi
}

check_port_binding "a1" "ovn1"
check_port_binding "b1" "ovn1"
check_port_binding "a2" "ovn2"
check_port_binding "a3" "ovn2"
check_port_binding "b2" "ovn2"

# --- 4. Inspect actual ACL state on ls-a2 (never assumes or modifies it) ------
ACL_LIST="$(ovn-nbctl acl-list ls-a2 || true)"
if printf '%s\n' "$ACL_LIST" | grep -Eq "to-lport[[:space:]]+100[[:space:]]+\(ip4 && tcp && tcp.dst == 8080\)[[:space:]]+drop"; then
    ACTUAL_ACL_STATE="enabled"
else
    ACTUAL_ACL_STATE="disabled"
fi

log_info "Detected actual ACL state on ls-a2: ${ACTUAL_ACL_STATE}"
if [[ "$EXPECTED_ACL_STATE" == "auto" ]]; then
    EXPECTED_ACL_STATE="$ACTUAL_ACL_STATE"
    log_pass "Inspected ls-a2 ACL state: '${ACTUAL_ACL_STATE}'."
elif [[ "$ACTUAL_ACL_STATE" == "$EXPECTED_ACL_STATE" ]]; then
    log_pass "ls-a2 ACL state matches expected '${EXPECTED_ACL_STATE}'."
else
    log_fail "ls-a2 ACL state is '${ACTUAL_ACL_STATE}', expected '${EXPECTED_ACL_STATE}'."
fi

# --- 5. Data-plane ICMP connectivity tests ------------------------------------
if ip netns exec ns-a1 ping -c 3 -W 2 "$A2_IP" >/dev/null 2>&1; then
    log_pass "ICMP A1 (ns-a1) -> A2 (${A2_IP}) across ovn1<->ovn2 succeeded."
else
    log_fail "ICMP A1 (ns-a1) -> A2 (${A2_IP}) failed."
fi

if ip netns exec ns-b1 ping -c 3 -W 2 "$B2_IP" >/dev/null 2>&1; then
    log_pass "ICMP B1 (ns-b1) -> B2 (${B2_IP}) across ovn1<->ovn2 succeeded."
else
    log_fail "ICMP B1 (ns-b1) -> B2 (${B2_IP}) failed."
fi

if ip netns exec ns-a1 ping -c 3 -W 2 "$A3_IP" >/dev/null 2>&1; then
    log_pass "ICMP A1 (ns-a1) -> A3 (${A3_IP}) through lr-a succeeded."
else
    log_fail "ICMP A1 (ns-a1) -> A3 (${A3_IP}) through lr-a failed."
fi

# --- 6. Data-plane HTTP TCP/8080 test (A1 -> A3:8080) -------------------------
if [[ "$EXPECTED_ACL_STATE" == "disabled" ]]; then
    if ip netns exec ns-a1 curl -fsS --connect-timeout 3 --max-time 5 "http://${A3_IP}:${HTTP_PORT}/" >/dev/null 2>&1; then
        log_pass "HTTP A1 -> A3 (${A3_IP}:${HTTP_PORT}) succeeded with ACL disabled."
    else
        log_fail "HTTP A1 -> A3 (${A3_IP}:${HTTP_PORT}) failed with ACL disabled (verify HTTP server is running in ns-a3 on ovn2)."
    fi
else
    set +e
    ip netns exec ns-a1 curl -fsS --connect-timeout 3 --max-time 5 "http://${A3_IP}:${HTTP_PORT}/" >/dev/null 2>&1
    CURL_RC=$?
    set -e
    if [[ "$CURL_RC" -ne 0 ]]; then
        log_pass "HTTP A1 -> A3 (${A3_IP}:${HTTP_PORT}) blocked as expected with ACL enabled (curl exit=${CURL_RC})."
    else
        log_fail "HTTP A1 -> A3 (${A3_IP}:${HTTP_PORT}) unexpectedly succeeded with ACL enabled."
    fi
fi

# --- Summary ------------------------------------------------------------------
printf '\nSummary: %d passed, %d failed.\n' "$PASS_COUNT" "$FAIL_COUNT"
if [[ "$FAIL_COUNT" -ne 0 ]]; then
    exit 1
fi
