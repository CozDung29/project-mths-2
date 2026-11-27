#!/usr/bin/env bash
# ==============================================================================
# Script: 99-cleanup-lab.sh
# Safety: DESTRUCTIVE / TEARDOWN ONLY (DISABLED BY DEFAULT)
#         DO NOT run on the existing working lab unless you intentionally want
#         to delete OVN logical objects, namespaces, and veth interfaces.
#
# Target OS: Ubuntu 24.04 LTS
# Purpose: Safely tear down the OVS + OVN lab only when explicitly unlocked via
#          --enable-cleanup AND interactive confirmation ("YES").
#
# Usage (DISABLED by default — without --enable-cleanup it exits immediately):
#   1. On ovn1 (remove OVN Northbound objects):
#        sudo bash scripts/99-cleanup-lab.sh --enable-cleanup --scope ovn
#   2. On ovn1 (remove local namespaces & br-int ports for a1, b1):
#        sudo bash scripts/99-cleanup-lab.sh --enable-cleanup --scope host --node ovn1
#   3. On ovn2 (remove local namespaces & br-int ports for a2, a3, b2):
#        sudo bash scripts/99-cleanup-lab.sh --enable-cleanup --scope host --node ovn2
# ==============================================================================

set -euo pipefail

# Disabled by default to protect the live lab from accidental execution.
CLEANUP_ENABLED="false"
SCOPE=""
NODE_NAME=""

log_info()  { printf '[INFO]  %s\n' "$*"; }
log_warn()  { printf '[WARN]  %s\n' "$*" >&2; }
log_error() { printf '[ERROR] %s\n' "$*" >&2; }

usage() {
    cat <<'EOF'
Usage:
  99-cleanup-lab.sh --enable-cleanup --scope ovn
  99-cleanup-lab.sh --enable-cleanup --scope host --node <ovn1|ovn2>

Safety Notice:
  Cleanup is DISABLED BY DEFAULT. You must pass --enable-cleanup and type YES
  at the confirmation prompt. Never run this on a live lab you wish to keep.
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --enable-cleanup)
            CLEANUP_ENABLED="true"
            shift
            ;;
        --scope)
            [[ $# -ge 2 ]] || { log_error "--scope requires an argument."; usage; exit 1; }
            SCOPE="$2"
            shift 2
            ;;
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

if [[ "$CLEANUP_ENABLED" != "true" ]]; then
    log_warn "Cleanup is DISABLED by default to protect your existing OVN/OVS lab."
    log_warn "No changes were made. Pass --enable-cleanup only if you intend to destroy the lab."
    exit 1
fi

if [[ "$SCOPE" != "ovn" && "$SCOPE" != "host" ]]; then
    log_error "Invalid or missing --scope. Must be 'ovn' or 'host'."
    usage
    exit 1
fi

if [[ "$SCOPE" == "host" && "$NODE_NAME" != "ovn1" && "$NODE_NAME" != "ovn2" ]]; then
    log_error "--scope host requires --node ovn1 or --node ovn2."
    usage
    exit 1
fi

if [[ "${EUID}" -ne 0 ]]; then
    log_error "This script must be run as root (use sudo)."
    exit 1
fi

# Require explicit interactive confirmation before any destructive command.
log_warn "WARNING: This will permanently DELETE OVN/OVS lab resources (scope=${SCOPE}${NODE_NAME:+, node=${NODE_NAME}})."
read -r -p "Type YES in uppercase to confirm destruction: " CONFIRM
if [[ "$CONFIRM" != "YES" ]]; then
    log_info "Aborted by user. No resources were modified."
    exit 1
fi

if [[ "$SCOPE" == "ovn" ]]; then
    if ! ip -4 -o addr show | awk '{print $4}' | cut -d/ -f1 | grep -Fxq "10.97.0.176"; then
        log_error "--scope ovn must run on ovn1 (10.97.0.176)."
        exit 1
    fi

    log_info "Removing OVN Northbound ACLs, router, and logical switches..."
    ovn-nbctl --if-exists acl-del ls-a2
    ovn-nbctl --if-exists lr-del lr-a
    ovn-nbctl --if-exists ls-del ls-a
    ovn-nbctl --if-exists ls-del ls-a2
    ovn-nbctl --if-exists ls-del ls-b
    log_info "OVN Northbound topology removed."
    exit 0
fi

# --scope host
remove_host_endpoint() {
    local ns_name="$1"
    local iface_id="$2"
    local ovs_if

    # Discover the actual OVS port bound to iface-id rather than assuming veth name.
    ovs_if="$(ovs-vsctl --bare --columns=name find Interface "external_ids:iface-id=${iface_id}" 2>/dev/null || true)"
    if [[ -n "$ovs_if" ]]; then
        log_info "Removing OVS port '${ovs_if}' (iface-id=${iface_id}) from br-int"
        ovs-vsctl --if-exists del-port br-int "$ovs_if"
    fi

    if ip netns list | awk '{print $1}' | grep -Fxq "$ns_name"; then
        log_info "Deleting network namespace '${ns_name}'"
        ip netns del "$ns_name"
    fi
}

if [[ "$NODE_NAME" == "ovn1" ]]; then
    if ! ip -4 -o addr show | awk '{print $4}' | cut -d/ -f1 | grep -Fxq "10.97.0.176"; then
        log_error "--node ovn1 must run on ovn1 (10.97.0.176)."
        exit 1
    fi
    remove_host_endpoint "ns-a1" "a1"
    remove_host_endpoint "ns-b1" "b1"
else
    if ! ip -4 -o addr show | awk '{print $4}' | cut -d/ -f1 | grep -Fxq "10.97.0.25"; then
        log_error "--node ovn2 must run on ovn2 (10.97.0.25)."
        exit 1
    fi
    remove_host_endpoint "ns-a2" "a2"
    remove_host_endpoint "ns-a3" "a3"
    remove_host_endpoint "ns-b2" "b2"
fi

log_info "Host cleanup completed on ${NODE_NAME}."
