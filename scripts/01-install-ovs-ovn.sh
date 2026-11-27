#!/usr/bin/env bash
# ==============================================================================
# Script: 01-install-ovs-ovn.sh
# Target OS: Ubuntu 24.04 LTS (ovn1 and ovn2)
# Purpose: Install and verify Open vSwitch (OVS) and Open Virtual Network (OVN)
#          packages in an idempotent manner without modifying existing databases.
#
# Usage:
#   On ovn1 (10.97.0.176 - Central + Chassis):
#     sudo bash scripts/01-install-ovs-ovn.sh --role central
#
#   On ovn2 (10.97.0.25 - Chassis only):
#     sudo bash scripts/01-install-ovs-ovn.sh --role chassis
# ==============================================================================

set -euo pipefail

# --- Consistent logging helpers -----------------------------------------------
log_info()  { printf '[INFO]  %s\n' "$*"; }
log_ok()    { printf '[OK]    %s\n' "$*"; }
log_warn()  { printf '[WARN]  %s\n' "$*" >&2; }
log_error() { printf '[ERROR] %s\n' "$*" >&2; }

usage() {
    cat <<'EOF'
Usage: 01-install-ovs-ovn.sh --role <central|chassis>

Options:
  --role central   Install OVS + OVN Host + OVN Central (run on ovn1)
  --role chassis   Install OVS + OVN Host only (run on ovn2)
  -h, --help       Show this help message
EOF
}

# --- Parse arguments ----------------------------------------------------------
NODE_ROLE=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --role)
            [[ $# -ge 2 ]] || { log_error "--role requires an argument."; usage; exit 1; }
            NODE_ROLE="$2"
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

if [[ "$NODE_ROLE" != "central" && "$NODE_ROLE" != "chassis" ]]; then
    log_error "Invalid or missing --role. Must be 'central' (ovn1) or 'chassis' (ovn2)."
    usage
    exit 1
fi

# --- Pre-flight checks --------------------------------------------------------
# Package installation and systemd service management require root privileges.
if [[ "${EUID}" -ne 0 ]]; then
    log_error "This script must be run as root (use sudo)."
    exit 1
fi

for cmd in apt-get dpkg-query systemctl; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        log_error "Required command not found: $cmd"
        exit 1
    fi
done

if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    source /etc/os-release
    log_info "Detected OS: ${PRETTY_NAME:-unknown}"
    if [[ "${VERSION_ID:-}" != "24.04" ]]; then
        log_warn "Expected Ubuntu 24.04, found '${VERSION_ID:-unknown}'. Continuing anyway."
    fi
fi

# --- Package list by VM role --------------------------------------------------
# openvswitch-switch: OVS kernel/userspace switch daemon (ovs-vswitchd, ovsdb-server)
# ovn-host:           OVN chassis controller daemon (ovn-controller)
# ovn-central:        OVN Northbound DB, Southbound DB, and ovn-northd (ovn1 only)
PACKAGES=("openvswitch-switch" "ovn-host")
SERVICES=("openvswitch-switch" "ovn-host")

if [[ "$NODE_ROLE" == "central" ]]; then
    PACKAGES+=("ovn-central")
    SERVICES+=("ovn-central")
fi

# --- Idempotent package installation ------------------------------------------
MISSING_PACKAGES=()
for pkg in "${PACKAGES[@]}"; do
    if dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q '^install ok installed$'; then
        log_ok "Package already installed: $pkg"
    else
        MISSING_PACKAGES+=("$pkg")
    fi
done

if [[ "${#MISSING_PACKAGES[@]}" -gt 0 ]]; then
    log_info "Updating apt package index..."
    apt-get update -qq
    log_info "Installing missing packages: ${MISSING_PACKAGES[*]}"
    DEBIAN_FRONTEND=noninteractive apt-get install -y "${MISSING_PACKAGES[@]}"
    log_ok "Installed packages: ${MISSING_PACKAGES[*]}"
else
    log_ok "All required packages for role '$NODE_ROLE' are already installed."
fi

# --- Enable and start required systemd services -------------------------------
for svc in "${SERVICES[@]}"; do
    if ! systemctl is-enabled --quiet "$svc"; then
        log_info "Enabling systemd service: $svc"
        systemctl enable "$svc"
    fi
    if systemctl is-active --quiet "$svc"; then
        log_ok "Service is active: $svc"
    else
        log_info "Starting systemd service: $svc"
        systemctl start "$svc"
        if systemctl is-active --quiet "$svc"; then
            log_ok "Service started: $svc"
        else
            log_error "Service failed to start: $svc"
            exit 1
        fi
    fi
done

# --- Validate installed binaries and versions ---------------------------------
for bin in ovs-vsctl ovn-controller; do
    if ! command -v "$bin" >/dev/null 2>&1; then
        log_error "Expected binary not found after install: $bin"
        exit 1
    fi
done

log_info "Open vSwitch version:"
ovs-vsctl --version | head -n 2

log_info "OVN Controller version:"
ovn-controller --version | head -n 2

if [[ "$NODE_ROLE" == "central" ]]; then
    for bin in ovn-nbctl ovn-sbctl; do
        if ! command -v "$bin" >/dev/null 2>&1; then
            log_error "Expected central binary not found after install: $bin"
            exit 1
        fi
    done
    log_info "OVN Northbound CLI version:"
    ovn-nbctl --version | head -n 2
fi

log_ok "01-install-ovs-ovn.sh completed successfully for role '$NODE_ROLE'."
