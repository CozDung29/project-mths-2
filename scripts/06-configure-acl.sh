#!/usr/bin/env bash
# ==============================================================================
# Script: 06-configure-acl.sh
# Target OS: Ubuntu 24.04 LTS
# Run on: ovn1 ONLY (10.97.0.176)
# Purpose: Manage the OVN ACL on ls-a2 that drops TCP/8080 traffic to ls-a2
#          while allowing ICMP and other traffic.
#          Note: Tenant B (ls-b) isolation is structural (not connected to lr-a);
#          this ACL does NOT isolate Tenant B.
#
# Usage:
#   sudo bash scripts/06-configure-acl.sh --action status
#   sudo bash scripts/06-configure-acl.sh --action enable
#   sudo bash scripts/06-configure-acl.sh --action disable
# ==============================================================================

set -euo pipefail

# --- Configuration variables --------------------------------------------------
CENTRAL_IP="10.97.0.176"
TARGET_SWITCH="ls-a2"
ACL_DIRECTION="to-lport"
ACL_PRIORITY="100"
ACL_MATCH="ip4 && tcp && tcp.dst == 8080"
ACL_VERDICT="drop"

# --- Consistent logging helpers -----------------------------------------------
log_info()  { printf '[INFO]  %s\n' "$*"; }
log_ok()    { printf '[OK]    %s\n' "$*"; }
log_error() { printf '[ERROR] %s\n' "$*" >&2; }

usage() {
    cat <<'EOF'
Usage: 06-configure-acl.sh --action <status|enable|disable>

Options:
  --action status    Show current ACLs on ls-a2 without modifying anything
  --action enable    Add the TCP/8080 drop ACL on ls-a2 if not already present
  --action disable   Remove the TCP/8080 drop ACL on ls-a2 if present
  -h, --help         Show this help message
EOF
}

# --- Parse arguments ----------------------------------------------------------
ACTION=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --action)
            [[ $# -ge 2 ]] || { log_error "--action requires an argument."; usage; exit 1; }
            ACTION="$2"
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

if [[ "$ACTION" != "status" && "$ACTION" != "enable" && "$ACTION" != "disable" ]]; then
    log_error "Invalid or missing --action. Must be 'status', 'enable', or 'disable'."
    usage
    exit 1
fi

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

if ! ovn-nbctl ls-list | grep -q "(${TARGET_SWITCH})"; then
    log_error "Logical switch '${TARGET_SWITCH}' does not exist."
    exit 1
fi

acl_exists() {
    ovn-nbctl acl-list "$TARGET_SWITCH" | grep -Eq "${ACL_DIRECTION}[[:space:]]+${ACL_PRIORITY}[[:space:]]+\(${ACL_MATCH}\)[[:space:]]+${ACL_VERDICT}"
}

# --- Execute requested action -------------------------------------------------
case "$ACTION" in
    status)
        log_info "Current ACLs on ${TARGET_SWITCH}:"
        ovn-nbctl acl-list "$TARGET_SWITCH" || true
        ;;
    enable)
        if acl_exists; then
            log_ok "ACL already present on ${TARGET_SWITCH}: ${ACL_DIRECTION} ${ACL_PRIORITY} (${ACL_MATCH}) ${ACL_VERDICT}"
        else
            log_info "Adding ACL to ${TARGET_SWITCH}: ${ACL_DIRECTION} ${ACL_PRIORITY} (${ACL_MATCH}) ${ACL_VERDICT}"
            # 'to-lport' evaluates packets right before delivery to a logical port on ls-a2.
            # Only IPv4 TCP destination port 8080 is dropped; ICMP remains permitted.
            ovn-nbctl acl-add "$TARGET_SWITCH" "$ACL_DIRECTION" "$ACL_PRIORITY" "$ACL_MATCH" "$ACL_VERDICT"
            log_ok "ACL added to ${TARGET_SWITCH}."
        fi
        ;;
    disable)
        if acl_exists; then
            log_info "Removing ACL from ${TARGET_SWITCH}: ${ACL_DIRECTION} ${ACL_PRIORITY} (${ACL_MATCH})"
            # Delete only the matching rule so any other ACLs on ls-a2 are preserved.
            ovn-nbctl acl-del "$TARGET_SWITCH" "$ACL_DIRECTION" "$ACL_PRIORITY" "$ACL_MATCH"
            log_ok "ACL removed from ${TARGET_SWITCH}."
        else
            log_ok "ACL is already absent on ${TARGET_SWITCH}."
        fi
        ;;
esac

log_ok "06-configure-acl.sh (${ACTION}) completed successfully."
