#!/usr/bin/env bash
# ==============================================================================
# Script: 03-configure-chassis.sh
# Target OS: Ubuntu 24.04 LTS
# Run on: BOTH ovn1 (10.97.0.176) and ovn2 (10.97.0.25)
# Purpose: Configure local Open vSwitch external_ids so ovn-controller registers
#          this VM as an OVN chassis with Geneve encapsulation pointing to
#          the Southbound DB on ovn1 (tcp:10.97.0.176:6642).
#
# Usage:
#   On ovn1: sudo bash scripts/03-configure-chassis.sh --node ovn1
#   On ovn2: sudo bash scripts/03-configure-chassis.sh --node ovn2
# ==============================================================================

set -euo pipefail

# --- Configuration variables --------------------------------------------------
SB_REMOTE="tcp:10.97.0.176:6642"
ENCAP_TYPE="geneve"

# --- Consistent logging helpers -----------------------------------------------
log_info()  { printf '[INFO]  %s\n' "$*"; }
log_ok()    { printf '[OK]    %s\n' "$*"; }
log_warn()  { printf '[WARN]  %s\n' "$*" >&2; }
log_error() { printf '[ERROR] %s\n' "$*" >&2; }

usage() {
    cat <<'EOF'
Usage: 03-configure-chassis.sh --node <ovn1|ovn2>

Options:
  --node ovn1   Configure ovn1 chassis (system-id=ovn1, encap-ip=10.97.0.176)
  --node ovn2   Configure ovn2 chassis (system-id=ovn2, encap-ip=10.97.0.25)
  -h, --help    Show this help message
EOF
}

# --- Parse arguments ----------------------------------------------------------
NODE_NAME=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --node)
            [[ $# -ge 2 ]] || { log_error "--node requires an argument."; usage; exit 1; }
            NODE_NAME="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            log_error "Unknown argument: $1"
            usage
            exit 1
            ;;
    esac
done

case "$NODE_NAME" in
    ovn1)
        SYSTEM_ID="ovn1"
        ENCAP_IP="10.97.0.176"
        ;;
    ovn2)
        SYSTEM_ID="ovn2"
        ENCAP_IP="10.97.0.25"
        ;;
    *)
        log_error "Invalid or missing --node. Must be 'ovn1' or 'ovn2'."
        usage
        exit 1
        ;;
esac

# --- Pre-flight checks --------------------------------------------------------
if [[ "${EUID}" -ne 0 ]]; then
    log_error "This script must be run as root (use sudo)."
    exit 1
fi

for cmd in ovs-vsctl systemctl ip; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        log_error "Required command not found: $cmd"
        exit 1
    fi
done

# Verify this VM actually owns the expected encapsulation IP.
if ! ip -4 -o addr show | awk '{print $4}' | cut -d/ -f1 | grep -Fxq "$ENCAP_IP"; then
    log_error "Expected IP ${ENCAP_IP} for ${NODE_NAME} was not found on this host."
    exit 1
fi
log_ok "Verified host IP ${ENCAP_IP} for node ${NODE_NAME}."

for svc in openvswitch-switch ovn-host; do
    if ! systemctl is-active --quiet "$svc"; then
        log_error "Service '${svc}' is not active. Run 01-install-ovs-ovn.sh first."
        exit 1
    fi
    log_ok "Service is active: ${svc}"
done

# --- Idempotent OVS external_ids helper ---------------------------------------
ensure_external_id() {
    local key="$1"
    local expected="$2"
    local current

    current="$(ovs-vsctl --if-exists get Open_vSwitch . "external_ids:${key}" | tr -d '"')"
    if [[ "$current" == "$expected" ]]; then
        log_ok "external_ids:${key} already set to '${expected}'."
    elif [[ -n "$current" ]]; then
        log_error "external_ids:${key} is '${current}' (expected '${expected}'). Refusing to overwrite automatically."
        exit 1
    else
        log_info "Setting external_ids:${key}=${expected}"
        ovs-vsctl set Open_vSwitch . "external_ids:${key}=${expected}"
        log_ok "Set external_ids:${key}=${expected}"
    fi
}

# --- Configure OVN chassis parameters in OVS DB -------------------------------
# system-id:      Unique chassis name registered in OVN Southbound DB
# ovn-remote:     Southbound DB TCP endpoint on ovn1
# ovn-encap-ip:   Underlay IP used as Geneve tunnel source/destination
# ovn-encap-type: Tunnel encapsulation protocol (geneve)
ensure_external_id "system-id" "$SYSTEM_ID"
ensure_external_id "ovn-remote" "$SB_REMOTE"
ensure_external_id "ovn-encap-ip" "$ENCAP_IP"
ensure_external_id "ovn-encap-type" "$ENCAP_TYPE"

# --- Verify integration bridge br-int exists ----------------------------------
# ovn-controller creates br-int automatically once connected to Southbound DB.
for _ in $(seq 1 10); do
    if ovs-vsctl br-exists br-int; then
        break
    fi
    sleep 1
done

if ovs-vsctl br-exists br-int; then
    log_ok "OVS integration bridge 'br-int' exists."
else
    log_error "OVS integration bridge 'br-int' did not appear. Check ovn-controller logs."
    exit 1
fi

log_info "Current OVS external_ids:"
ovs-vsctl get Open_vSwitch . external_ids

log_ok "03-configure-chassis.sh completed successfully on ${NODE_NAME}."
