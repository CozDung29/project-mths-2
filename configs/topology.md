# OVN Multi-Tenant Lab Topology Reference

This document records the exact logical and physical topology of the OVS + OVN lab.
Live snapshots are stored in [topology-current.txt](file:///D:/project-mths-2/configs/topology-current.txt) and [acl-current.txt](file:///D:/project-mths-2/configs/acl-current.txt).

## 1. Host & OVN Control Plane

| Component | Host | Underlay IP | Details |
|---|---|---|---|
| OVN Central (NB/SB/northd) | `ovn1` | `10.97.0.176` | NB: `tcp:10.97.0.176:6641`, SB: `tcp:10.97.0.176:6642` |
| OVN Chassis 1 | `ovn1` | `10.97.0.176` | `system-id=ovn1`, `ovn-encap-type=geneve` |
| OVN Chassis 2 | `ovn2` | `10.97.0.25` | `system-id=ovn2`, `ovn-encap-type=geneve` |

## 2. Logical Switches & Logical Router

- **Tenant A:**
  - `ls-a`: `10.10.1.0/24`
  - `ls-a2`: `10.10.3.0/24`
  - `lr-a` connects `ls-a` and `ls-a2`:
    - `lrp-a` (`00:00:00:aa:01:01`, `10.10.1.1/24`) ↔ `lsp-a-router` (`type: router`) on `ls-a`
    - `lrp-a2` (`00:00:00:aa:03:01`, `10.10.3.1/24`) ↔ `lsp-a2-router` (`type: router`) on `ls-a2`
- **Tenant B:**
  - `ls-b`: `10.10.2.0/24` (intentionally **not** connected to `lr-a` — structural L2/L3 isolation)

## 3. Endpoints

| Endpoint | Namespace | Host | IP | Default Route | MAC | Logical Switch | Logical Port (`iface-id`) |
|---|---|---|---|---|---|---|---|
| A1 | `ns-a1` | `ovn1` | `10.10.1.10/24` | `10.10.1.1` | `00:00:00:00:01:10` | `ls-a` | `a1` |
| A2 | `ns-a2` | `ovn2` | `10.10.1.11/24` | `10.10.1.1` | `00:00:00:00:01:11` | `ls-a` | `a2` |
| A3 | `ns-a3` | `ovn2` | `10.10.3.10/24` | `10.10.3.1` | `00:00:00:00:03:10` | `ls-a2` | `a3` |
| B1 | `ns-b1` | `ovn1` | `10.10.2.10/24` | None | `00:00:00:00:02:10` | `ls-b` | `b1` |
| B2 | `ns-b2` | `ovn2` | `10.10.2.11/24` | None | `00:00:00:00:02:11` | `ls-b` | `b2` |

## 4. ACL on `ls-a2`

- **Direction:** `to-lport`
- **Priority:** `100`
- **Match:** `ip4 && tcp && tcp.dst == 8080`
- **Action:** `drop`
- **Effect:** Blocks TCP/8080 to `ls-a2` (`A3`), while ICMP (`ping`) continues to succeed. Does not isolate Tenant B.

## 5. Topology Diagram

```mermaid
flowchart LR
    subgraph ovn1["VM: ovn1 (10.97.0.176)"]
        NSA1["ns-a1 (10.10.1.10)"]
        NSB1["ns-b1 (10.10.2.10)"]
        BR1["OVS br-int (ovn1)"]
        NSA1 ---|"veth-a1 (iface-id=a1)"| BR1
        NSB1 ---|"veth-b1 (iface-id=b1)"| BR1
    end

    subgraph ovn2["VM: ovn2 (10.97.0.25)"]
        BR2["OVS br-int (ovn2)"]
        NSA2["ns-a2 (10.10.1.11)"]
        NSA3["ns-a3 (10.10.3.10)"]
        NSB2["ns-b2 (10.10.2.11)"]
        BR2 ---|"veth-a2 (iface-id=a2)"| NSA2
        BR2 ---|"veth-a3 (iface-id=a3)"| NSA3
        BR2 ---|"veth-b2 (iface-id=b2)"| NSB2
    end

    BR1 <==>|"Geneve Tunnel (UDP 6081)"| BR2
```
