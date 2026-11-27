#!/usr/bin/env bash
# ==============================================================================
# Script: 05-configure-router.sh
# Safety: Safe on existing lab (Verify-and-Skip / Idempotent).
#         Verifies existing router, router ports, and switch router-ports
#         without deleting or overwriting existing configuration.
# Target OS: Ubuntu 24.04 LTS
# Run on: ovn1 ONLY (10.97.0.176)
# Purpose: Create OVN logical router lr-a and connect Tenant A logical switches
#          ls-a (10.10.1.0/24) and ls-a2 (10.10.3.0/24).
#          Tenant B (ls-b) is intentionally NOT connected to lr-a.
#
# Usage:
#   sudo bash scripts/05-configure-router.sh
# ==============================================================================

set -euo pipefail

# --- Configuration variables --------------------------------------------------
CENTRAL_IP="10.97.0.176"
ROUTER_NAME="lr-a"

# --- Consistent logging helpers -----------------------------------------------
log_info()  { printf '[INFO]  %s\n' "$*"; }
log_ok()    { printf '[OK]    %s\n' "$*"; }
log_error() { printf '[ERROR] %s\n' "$*" >&2; }

# --- Pre-flight checks --------------------------------------------------------
if [[ "${EUID}" -ne 0 ]]; then
    log_error "This script must be run as root (use sudo)."
    exit 1
fi

for cmd in ovn-nbctl ip; do
    command -v "$cmd" >/dev/null 2>&1 || { log_error "Required command not found: $cmd"; exit 1; }
done

if ! ip -4 -o addr show | awk '{print $4}' | cut -d/ -f1 | grep -Fxq "$CENTRAL_IP"; then
    log_error "This script must run on ovn1 (${CENTRAL_IP}) only."
    exit 1
fi

for sw in ls-a ls-a2; do
    if ! ovn-nbctl ls-list | grep -q "(${sw})"; then
        log_error "Required logical switch '${sw}' does not exist. Run 04-create-topology.sh --scope ovn first."
        exit 1
    fi
done

# --- Create logical router lr-a -----------------------------------------------
if ovn-nbctl lr-list | grep -q "(${ROUTER_NAME})"; then
    log_ok "Logical router already exists: ${ROUTER_NAME}"
else
    log_info "Creating logical router: ${ROUTER_NAME}"
    ovn-nbctl lr-add "$ROUTER_NAME"
    log_ok "Created logical router: ${ROUTER_NAME}"
fi

# --- Helper: Connect a logical switch to lr-a ---------------------------------
ensure_router_attachment() {
    local lrp_name="$1"
    local lrp_mac="$2"
    local lrp_cidr="$3"
    local sw_name="$4"
    local lsp_name="$5"

    # 1. Logical Router Port (LRP)
    if ovn-nbctl lrp-list "$ROUTER_NAME" | grep -q "(${lrp_name})"; then
        local current_mac current_nets
        current_mac="$(ovn-nbctl get Logical_Router_Port "$lrp_name" mac | tr -d '"')"
        current_nets="$(ovn-nbctl get Logical_Router_Port "$lrp_name" networks | tr -d '[]"')"
        if [[ "$current_mac" == "$lrp_mac" && "$current_nets" == *"$lrp_cidr"* ]]; then
            log_ok "Router port already exists and verified on ${ROUTER_NAME}: ${lrp_name} (${lrp_mac}, ${lrp_cidr})"
        else
            log_error "Router port ${lrp_name} mismatch (mac=${current_mac}, networks=${current_nets}). Refusing to overwrite."
            exit 1
        fi
    else
        log_info "Creating router port ${lrp_name} (${lrp_mac}, ${lrp_cidr})"
        ovn-nbctl lrp-add "$ROUTER_NAME" "$lrp_name" "$lrp_mac" "$lrp_cidr"
        log_ok "Created router port ${lrp_name}"
    fi

    # 2. Peer Logical Switch Port (LSP) of type 'router'
    # Setting type=router and options:router-port links the switch port directly
    # to the logical router port so ovn-northd can program L3 forwarding flows.
    if ovn-nbctl lsp-list "$sw_name" | grep -q "(${lsp_name})"; then
        local current_type current_peer
        current_type="$(ovn-nbctl get Logical_Switch_Port "$lsp_name" type | tr -d '"')"
        current_peer="$(ovn-nbctl --if-exists get Logical_Switch_Port "$lsp_name" options:router-port | tr -d '"')"
        if [[ "$current_type" == "router" && "$current_peer" == "$lrp_name" ]]; then
            log_ok "Switch router-port already exists and verified on ${sw_name}: ${lsp_name} -> ${lrp_name}"
        else
            log_error "Switch port ${lsp_name} on ${sw_name} mismatch (type=${current_type}, router-port=${current_peer}). Refusing to overwrite."
            exit 1
        fi
    else
        log_info "Connecting ${sw_name} (${lsp_name}) to ${ROUTER_NAME} (${lrp_name})"
        ovn-nbctl lsp-add "$sw_name" "$lsp_name"
        ovn-nbctl lsp-set-type "$lsp_name" router
        ovn-nbctl lsp-set-addresses "$lsp_name" "$lrp_mac"
        ovn-nbctl lsp-set-options "$lsp_name" "router-port=${lrp_name}"
        log_ok "Connected ${sw_name} <-> ${ROUTER_NAME} via ${lsp_name} / ${lrp_name}"
    fi
}

# Connect ls-a (10.10.1.0/24) to lr-a
ensure_router_attachment "lrp-a"  "00:00:00:aa:01:01" "10.10.1.1/24" "ls-a"  "lsp-a-router"

# Connect ls-a2 (10.10.3.0/24) to lr-a
ensure_router_attachment "lrp-a2" "00:00:00:aa:03:01" "10.10.3.1/24" "ls-a2" "lsp-a2-router"

log_info "Current OVN Northbound topology:"
ovn-nbctl show

log_ok "05-configure-router.sh completed successfully on ovn1."
