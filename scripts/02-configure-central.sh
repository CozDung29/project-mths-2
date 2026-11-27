#!/usr/bin/env bash
# ==============================================================================
# Script: 02-configure-central.sh
# Target OS: Ubuntu 24.04 LTS
# Run on: ovn1 ONLY (10.97.0.176)
# Purpose: Configure OVN Central (Northbound DB and Southbound DB) to listen
#          on TCP ports 6641 and 6642 at 10.97.0.176 so both ovn1 and ovn2
#          chassis can connect. Safe to re-run; does not reset OVN databases.
#
# Usage:
#   sudo bash scripts/02-configure-central.sh
# ==============================================================================

set -euo pipefail

# --- Configuration variables --------------------------------------------------
CENTRAL_IP="10.97.0.176"
NB_PORT="6641"
SB_PORT="6642"
NB_LISTEN="ptcp:${NB_PORT}:${CENTRAL_IP}"
SB_LISTEN="ptcp:${SB_PORT}:${CENTRAL_IP}"
NB_REMOTE="tcp:${CENTRAL_IP}:${NB_PORT}"
SB_REMOTE="tcp:${CENTRAL_IP}:${SB_PORT}"

# --- Consistent logging helpers -----------------------------------------------
log_info()  { printf '[INFO]  %s\n' "$*"; }
log_ok()    { printf '[OK]    %s\n' "$*"; }
log_warn()  { printf '[WARN]  %s\n' "$*" >&2; }
log_error() { printf '[ERROR] %s\n' "$*" >&2; }

# --- Pre-flight checks --------------------------------------------------------
if [[ "${EUID}" -ne 0 ]]; then
    log_error "This script must be run as root (use sudo)."
    exit 1
fi

for cmd in ovn-nbctl ovn-sbctl systemctl ip ss; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        log_error "Required command not found: $cmd"
        exit 1
    fi
done

# Guard against accidentally running the Central script on ovn2.
if ! ip -4 -o addr show | awk '{print $4}' | cut -d/ -f1 | grep -Fxq "$CENTRAL_IP"; then
    log_error "IP ${CENTRAL_IP} not found on this host. This script must run on ovn1 only."
    exit 1
fi
log_ok "Verified host owns central IP ${CENTRAL_IP} (ovn1)."

if ! systemctl is-active --quiet ovn-central; then
    log_error "Service 'ovn-central' is not active. Run 01-install-ovs-ovn.sh --role central first."
    exit 1
fi
log_ok "Service 'ovn-central' is active."

# --- Configure Northbound DB listener (tcp:10.97.0.176:6641) ------------------
CURRENT_NB_CONN="$(ovn-nbctl get-connection || true)"
if printf '%s\n' "$CURRENT_NB_CONN" | grep -Fq "$NB_LISTEN"; then
    log_ok "OVN Northbound DB already listening on ${NB_LISTEN}."
elif [[ -n "$CURRENT_NB_CONN" ]]; then
    log_warn "OVN Northbound DB has existing connection(s): ${CURRENT_NB_CONN}"
    log_warn "Leaving existing connection(s) unchanged to avoid overwriting live configuration."
else
    log_info "Configuring OVN Northbound DB listener: ${NB_LISTEN}"
    ovn-nbctl set-connection "$NB_LISTEN"
    log_ok "Configured OVN Northbound DB listener: ${NB_LISTEN}"
fi

# --- Configure Southbound DB listener (tcp:10.97.0.176:6642) ------------------
CURRENT_SB_CONN="$(ovn-sbctl get-connection || true)"
if printf '%s\n' "$CURRENT_SB_CONN" | grep -Fq "$SB_LISTEN"; then
    log_ok "OVN Southbound DB already listening on ${SB_LISTEN}."
elif [[ -n "$CURRENT_SB_CONN" ]]; then
    log_warn "OVN Southbound DB has existing connection(s): ${CURRENT_SB_CONN}"
    log_warn "Leaving existing connection(s) unchanged to avoid overwriting live configuration."
else
    log_info "Configuring OVN Southbound DB listener: ${SB_LISTEN}"
    ovn-sbctl set-connection "$SB_LISTEN"
    log_ok "Configured OVN Southbound DB listener: ${SB_LISTEN}"
fi

# --- Verify listening sockets and DB reachability -----------------------------
for port in "$NB_PORT" "$SB_PORT"; do
    if ss -tln | grep -qE ":${port}[[:space:]]"; then
        log_ok "TCP port ${port} is listening."
    else
        log_error "TCP port ${port} is NOT listening."
        exit 1
    fi
done

log_info "Verifying OVN Northbound DB connectivity via ${NB_REMOTE}..."
ovn-nbctl --db="$NB_REMOTE" show >/dev/null
log_ok "OVN Northbound DB reachable at ${NB_REMOTE}."

log_info "Verifying OVN Southbound DB connectivity via ${SB_REMOTE}..."
ovn-sbctl --db="$SB_REMOTE" show >/dev/null
log_ok "OVN Southbound DB reachable at ${SB_REMOTE}."

log_ok "02-configure-central.sh completed successfully on ovn1."
