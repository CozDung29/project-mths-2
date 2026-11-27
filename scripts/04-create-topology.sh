#!/usr/bin/env bash
# ==============================================================================
# Script: 04-create-topology.sh
# Safety: Safe on existing lab (Verify-and-Skip / Idempotent).
#         Inspects existing OVN ports, namespaces, and OVS iface-id bindings
#         before creating anything; never deletes or resets existing resources.
# Target OS: Ubuntu 24.04 LTS
# Purpose: Create OVN logical switches and logical switch ports (on ovn1),
#          and create Linux network namespaces + veth pairs attached to br-int
#          with matching iface-id external_ids (on ovn1 and ovn2).
#
# Execution order:
#   1. On ovn1 (OVN Northbound logical topology):
#        sudo bash scripts/04-create-topology.sh --scope ovn
#   2. On ovn1 (local endpoints A1, B1):
#        sudo bash scripts/04-create-topology.sh --scope host --node ovn1
#   3. On ovn2 (local endpoints A2, A3, B2):
#        sudo bash scripts/04-create-topology.sh --scope host --node ovn2
# ==============================================================================

set -euo pipefail

# --- Consistent logging helpers -----------------------------------------------
log_info()  { printf '[INFO]  %s\n' "$*"; }
log_ok()    { printf '[OK]    %s\n' "$*"; }
log_warn()  { printf '[WARN]  %s\n' "$*" >&2; }
log_error() { printf '[ERROR] %s\n' "$*" >&2; }

usage() {
    cat <<'EOF'
Usage:
  04-create-topology.sh --scope ovn
  04-create-topology.sh --scope host --node <ovn1|ovn2>

Options:
  --scope ovn          Create OVN logical switches and ports (run on ovn1 only)
  --scope host         Create Linux namespaces, veth pairs, and OVS br-int ports
  --node <ovn1|ovn2>   Target VM when using --scope host
  -h, --help           Show this help message
EOF
}

# --- Parse arguments ----------------------------------------------------------
SCOPE=""
NODE_NAME=""
while [[ $# -gt 0 ]]; do
    case "$1" in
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

# --- Pre-flight checks --------------------------------------------------------
if [[ "${EUID}" -ne 0 ]]; then
    log_error "This script must be run as root (use sudo)."
    exit 1
fi

# --- Helper: Create OVN logical switch and port idempotently ------------------
ensure_logical_switch() {
    local sw="$1"
    if ovn-nbctl ls-list | grep -q "(${sw})"; then
        log_ok "Logical switch already exists: ${sw}"
    else
        log_info "Creating logical switch: ${sw}"
        ovn-nbctl ls-add "$sw"
        log_ok "Created logical switch: ${sw}"
    fi
}

ensure_logical_port() {
    local sw="$1"
    local port="$2"
    local mac="$3"
    local ip_addr="$4"
    local expected_addr="${mac} ${ip_addr}"

    if ovn-nbctl lsp-list "$sw" | grep -q "(${port})"; then
        local current_addr
        current_addr="$(ovn-nbctl get Logical_Switch_Port "$port" addresses | tr -d '[]"')"
        if [[ "$current_addr" == *"$mac"* && "$current_addr" == *"$ip_addr"* ]]; then
            log_ok "Logical port already exists and verified on ${sw}: ${port} (${current_addr})"
        else
            log_error "Logical port ${port} on ${sw} has addresses '${current_addr}' (expected '${expected_addr}'). Refusing to overwrite."
            exit 1
        fi
    else
        log_info "Creating logical port ${port} on ${sw} (${expected_addr})"
        # Create the logical switch port and bind its static MAC + IPv4 address.
        ovn-nbctl lsp-add "$sw" "$port"
        ovn-nbctl lsp-set-addresses "$port" "$expected_addr"
        log_ok "Created logical port ${port} on ${sw}"
    fi
}

# --- Helper: Create namespace + veth + br-int OVS port idempotently -----------
ensure_host_endpoint() {
    local ns_name="$1"
    local ovs_if="$2"
    local ns_if="$3"
    local mac="$4"
    local ip_cidr="$5"
    local iface_id="$6"
    local default_gw="${7:-}"
    local existing_ovs_if

    # Check if an OVS interface is already bound to this iface-id (preserves custom veth names on live lab).
    existing_ovs_if="$(ovs-vsctl --bare --columns=name find Interface "external_ids:iface-id=${iface_id}" 2>/dev/null || true)"
    if [[ -n "$existing_ovs_if" ]] && ip netns list | awk '{print $1}' | grep -Fxq "$ns_name"; then
        if ip netns exec "$ns_name" ip -4 addr show | grep -Fq "$ip_cidr" \
            && ip netns exec "$ns_name" ip link show | grep -iq "$mac"; then
            if [[ -z "$default_gw" ]] || ip netns exec "$ns_name" ip route show default | grep -Fq "via ${default_gw}"; then
                log_ok "Existing endpoint verified: ${ns_name} (${ip_cidr}, ${mac}) <-> br-int port ${existing_ovs_if} (iface-id=${iface_id})"
                return 0
            fi
        fi
        log_warn "Existing endpoint ${ns_name} / ${existing_ovs_if} found; please verify IP/MAC/route manually. Skipping creation."
        return 0
    fi

    # 1. Network namespace
    if ip netns list | awk '{print $1}' | grep -Fxq "$ns_name"; then
        log_ok "Namespace already exists: ${ns_name}"
    else
        log_info "Creating network namespace: ${ns_name}"
        ip netns add "$ns_name"
        log_ok "Created network namespace: ${ns_name}"
    fi

    # Ensure loopback interface is up inside the namespace
    ip netns exec "$ns_name" ip link set lo up

    # 2. veth pair (create only if neither end exists)
    if ip link show "$ovs_if" >/dev/null 2>&1; then
        log_ok "Host veth interface already exists: ${ovs_if}"
    elif ip netns exec "$ns_name" ip link show "$ns_if" >/dev/null 2>&1; then
        log_ok "Namespace interface already exists: ${ns_name}/${ns_if}"
    else
        log_info "Creating veth pair ${ovs_if} <-> ${ns_if} (in ${ns_name})"
        ip link add "$ovs_if" type veth peer name "$ns_if"
        ip link set "$ns_if" netns "$ns_name"
    fi

    # Bring up host-side veth
    ip link set "$ovs_if" up

    # 3. Configure MAC, IP, and optional default route inside namespace
    if ! ip netns exec "$ns_name" ip link show "$ns_if" | grep -iq "$mac"; then
        ip netns exec "$ns_name" ip link set "$ns_if" down
        ip netns exec "$ns_name" ip link set "$ns_if" address "$mac"
    fi
    ip netns exec "$ns_name" ip link set "$ns_if" up

    if ip netns exec "$ns_name" ip -4 addr show dev "$ns_if" | grep -Fq "${ip_cidr}"; then
        log_ok "IP ${ip_cidr} already assigned in ${ns_name}/${ns_if}"
    else
        log_info "Assigning IP ${ip_cidr} to ${ns_name}/${ns_if}"
        ip netns exec "$ns_name" ip addr add "$ip_cidr" dev "$ns_if"
    fi

    if [[ -n "$default_gw" ]]; then
        if ip netns exec "$ns_name" ip route show default | grep -Fq "via ${default_gw}"; then
            log_ok "Default route via ${default_gw} already present in ${ns_name}"
        else
            log_info "Adding default route via ${default_gw} in ${ns_name}"
            ip netns exec "$ns_name" ip route add default via "$default_gw"
        fi
    fi

    # 4. Attach host veth to OVS br-int and bind external_ids:iface-id
    if ovs-vsctl port-to-br "$ovs_if" >/dev/null 2>&1; then
        local current_iface_id
        current_iface_id="$(ovs-vsctl --if-exists get Interface "$ovs_if" external_ids:iface-id | tr -d '"')"
        if [[ "$current_iface_id" == "$iface_id" ]]; then
            log_ok "OVS port already attached: ${ovs_if} (iface-id=${iface_id})"
        else
            log_error "OVS port ${ovs_if} exists with iface-id='${current_iface_id:-unset}' (expected '${iface_id}')."
            exit 1
        fi
    else
        log_info "Adding ${ovs_if} to br-int with iface-id=${iface_id}"
        ovs-vsctl add-port br-int "$ovs_if" -- set Interface "$ovs_if" "external_ids:iface-id=${iface_id}"
        log_ok "Attached ${ovs_if} to br-int (iface-id=${iface_id})"
    fi
}

# --- Execution by scope -------------------------------------------------------
if [[ "$SCOPE" == "ovn" ]]; then
    for cmd in ovn-nbctl ip; do
        command -v "$cmd" >/dev/null 2>&1 || { log_error "Required command not found: $cmd"; exit 1; }
    done
    if ! ip -4 -o addr show | awk '{print $4}' | cut -d/ -f1 | grep -Fxq "10.97.0.176"; then
        log_error "--scope ovn must run on ovn1 (10.97.0.176)."
        exit 1
    fi

    # Tenant A logical switches
    ensure_logical_switch "ls-a"
    ensure_logical_switch "ls-a2"
    # Tenant B logical switch (intentionally isolated from lr-a)
    ensure_logical_switch "ls-b"

    # Tenant A logical ports
    ensure_logical_port "ls-a"  "a1" "00:00:00:00:01:10" "10.10.1.10"
    ensure_logical_port "ls-a"  "a2" "00:00:00:00:01:11" "10.10.1.11"
    ensure_logical_port "ls-a2" "a3" "00:00:00:00:03:10" "10.10.3.10"

    # Tenant B logical ports
    ensure_logical_port "ls-b"  "b1" "00:00:00:00:02:10" "10.10.2.10"
    ensure_logical_port "ls-b"  "b2" "00:00:00:00:02:11" "10.10.2.11"

    log_ok "OVN logical switches and ports verified."
    exit 0
fi

# --scope host
for cmd in ip ovs-vsctl; do
    command -v "$cmd" >/dev/null 2>&1 || { log_error "Required command not found: $cmd"; exit 1; }
done

if ! ovs-vsctl br-exists br-int; then
    log_error "OVS bridge 'br-int' does not exist. Run 03-configure-chassis.sh first."
    exit 1
fi

if [[ "$NODE_NAME" == "ovn1" ]]; then
    if ! ip -4 -o addr show | awk '{print $4}' | cut -d/ -f1 | grep -Fxq "10.97.0.176"; then
        log_error "--node ovn1 must run on ovn1 (10.97.0.176)."
        exit 1
    fi
    # Endpoint A1 (ns-a1 -> ls-a port a1)
    ensure_host_endpoint "ns-a1" "veth-a1" "eth-a1" "00:00:00:00:01:10" "10.10.1.10/24" "a1" "10.10.1.1"
    # Endpoint B1 (ns-b1 -> ls-b port b1, no default route)
    ensure_host_endpoint "ns-b1" "veth-b1" "eth-b1" "00:00:00:00:02:10" "10.10.2.10/24" "b1" ""
    log_ok "Host endpoints on ovn1 (ns-a1, ns-b1) configured."
else
    if ! ip -4 -o addr show | awk '{print $4}' | cut -d/ -f1 | grep -Fxq "10.97.0.25"; then
        log_error "--node ovn2 must run on ovn2 (10.97.0.25)."
        exit 1
    fi
    # Endpoint A2 (ns-a2 -> ls-a port a2)
    ensure_host_endpoint "ns-a2" "veth-a2" "eth-a2" "00:00:00:00:01:11" "10.10.1.11/24" "a2" "10.10.1.1"
    # Endpoint A3 (ns-a3 -> ls-a2 port a3)
    ensure_host_endpoint "ns-a3" "veth-a3" "eth-a3" "00:00:00:00:03:10" "10.10.3.10/24" "a3" "10.10.3.1"
    # Endpoint B2 (ns-b2 -> ls-b port b2, no default route)
    ensure_host_endpoint "ns-b2" "veth-b2" "eth-b2" "00:00:00:00:02:11" "10.10.2.11/24" "b2" ""
    log_ok "Host endpoints on ovn2 (ns-a2, ns-a3, ns-b2) configured."
fi
