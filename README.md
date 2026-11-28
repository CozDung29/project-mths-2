# Lab Mạng Ảo Hóa Multi-Tenant với Open vSwitch + OVN

Dự án tái lập (reproducible lab) cho bài tập môn học **Open vSwitch + OVN – Network Virtualization and Overlay Networking**. Toàn bộ cấu trúc mạng logic, đường hầm Geneve, định tuyến phân tán và ACL được tổ chức thành các script Bash có tính idempotent, tài liệu cấu hình và kịch bản kiểm thử.

---

## 1. Mục tiêu dự án

- Xây dựng môi trường mạng ảo hóa multi-tenant (Tenant A và Tenant B) chạy trên 2 máy ảo Ubuntu 24.04.5 LTS (`ovn1`, `ovn2`).
- Triển khai **Overlay Network** bằng **Geneve** giữa các OVS integration bridge (`br-int`) trên hai host khác nhau.
- Minh họa **L2 Switching** xuyên host (A1 ↔ A2, B1 ↔ B2) và **L3 Logical Routing** giữa hai subnet của Tenant A thông qua `lr-a` (A1 ↔ A3).
- Chứng minh cơ chế **cách ly cấu trúc (structural isolation)** giữa Tenant A và Tenant B (`ls-b` không kết nối vào `lr-a`).
- Kiểm soát lưu lượng bằng **OVN ACL** trên `ls-a2` (chặn HTTP TCP/8080 trong khi vẫn cho phép ICMP).

---

## 2. Kiến trúc tổng thể & Vai trò các VM

### Hạ tầng Host
- **Host:** Windows 11 Home, PowerShell 5.1, Multipass
- **Phần mềm trên VM:** Open vSwitch `3.3.9`, OVN `24.03.8`, Encapsulation `Geneve`

### Vai trò và địa chỉ IP các VM

| VM | Hệ điều hành | Cấu hình | IP Underlay | Vai trò | OVN `external_ids` |
|---|---|---|---|---|---|
| `ovn1` | Ubuntu 24.04.5 | 2 vCPU, 2 GB RAM, 12 GB disk | `10.97.0.176` | **OVN Central** (`ovn-northd`, NB/SB DB) + **OVN Chassis** (`ovn-controller`, `br-int`) | `system-id=ovn1`, `ovn-remote=tcp:10.97.0.176:6642`, `ovn-encap-ip=10.97.0.176`, `ovn-encap-type=geneve` |
| `ovn2` | Ubuntu 24.04.5 | 2 vCPU, 2 GB RAM, 12 GB disk | `10.97.0.25` | **OVN Chassis** (`ovn-controller`, `br-int`) | `system-id=ovn2`, `ovn-remote=tcp:10.97.0.176:6642`, `ovn-encap-ip=10.97.0.25`, `ovn-encap-type=geneve` |

- **OVN Northbound DB:** `tcp:10.97.0.176:6641` (chỉ chạy trên `ovn1`)
- **OVN Southbound DB:** `tcp:10.97.0.176:6642` (chỉ chạy trên `ovn1`)

---

## 3. Topology logic (Mermaid)

```mermaid
flowchart TB
    subgraph TenantA["Tenant A (L2 + L3 Routing)"]
        LRA["Logical Router: lr-a"]
        LSA["Logical Switch: ls-a (10.10.1.0/24)"]
        LSA2["Logical Switch: ls-a2 (10.10.3.0/24)<br/>ACL: to-lport 100 tcp.dst==8080 drop"]

        A1["A1 (ns-a1 @ ovn1)<br/>10.10.1.10 | 00:00:00:00:01:10<br/>gw 10.10.1.1"]
        A2["A2 (ns-a2 @ ovn2)<br/>10.10.1.11 | 00:00:00:00:01:11<br/>gw 10.10.1.1"]
        A3["A3 (ns-a3 @ ovn2)<br/>10.10.3.10 | 00:00:00:00:03:10<br/>gw 10.10.3.1"]

        LRA -- "lrp-a (10.10.1.1/24)<br/>00:00:00:aa:01:01 <-> lsp-a-router" --- LSA
        LRA -- "lrp-a2 (10.10.3.1/24)<br/>00:00:00:aa:03:01 <-> lsp-a2-router" --- LSA2

        LSA -- "port a1" --- A1
        LSA -- "port a2" --- A2
        LSA2 -- "port a3" --- A3
    end

    subgraph TenantB["Tenant B (L2 Isolated - Không nối lr-a)"]
        LSB["Logical Switch: ls-b (10.10.2.0/24)"]
        B1["B1 (ns-b1 @ ovn1)<br/>10.10.2.10 | 00:00:00:00:02:10"]
        B2["B2 (ns-b2 @ ovn2)<br/>10.10.2.11 | 00:00:00:00:02:11"]

        LSB -- "port b1" --- B1
        LSB -- "port b2" --- B2
    end
```

---

## 4. Nguyên lý hoạt động

### Geneve Overlay Network
- Hai host `ovn1` (`10.97.0.176`) và `ovn2` (`10.97.0.25`) kết nối với nhau qua mạng underlay.
- `ovn-controller` trên mỗi VM tự động thiết lập đường hầm **Geneve** (UDP port `6081`) giữa hai `ovn-encap-ip`.
- Gói tin L2/L3 từ các network namespace (`ns-a1`, `ns-a2`, `ns-a3`, `ns-b1`, `ns-b2`) được đóng gói qua Geneve khi đi xuyên host, mang theo metadata (Logical Datapath, ingress/egress port key) để phân tách hoàn toàn các tenant trên cùng một hạ tầng vật lý.

### L2 Switching
- Các endpoint cùng logical switch giao tiếp trực tiếp ở lớp 2 thông qua bảng flow do `ovn-controller` nạp xuống `br-int`:
  - `A1` (`ovn1`) ↔ `A2` (`ovn2`) trên `ls-a` (`10.10.1.0/24`).
  - `B1` (`ovn1`) ↔ `B2` (`ovn2`) trên `ls-b` (`10.10.2.0/24`).
- Mỗi veth gắn vào `br-int` được gán `external_ids:iface-id` trùng khớp chính xác với tên logical port (`a1`, `a2`, `a3`, `b1`, `b2`).

### Logical Routing & Cách ly Tenant B
- `lr-a` là distributed logical router kết nối `ls-a` (qua `lrp-a` `10.10.1.1/24` ↔ `lsp-a-router`) và `ls-a2` (qua `lrp-a2` `10.10.3.1/24` ↔ `lsp-a2-router`).
- Lưu lượng giữa `A1` (`10.10.1.10`) và `A3` (`10.10.3.10`) được định tuyến trực tiếp qua `lr-a` theo các đường hầm Geneve.
- **Lưu ý quan trọng:** Sự cô lập của Tenant B (`ls-b`) mang tính **cấu trúc (structural isolation)** vì `ls-b` không nối vào `lr-a` và các namespace của Tenant B không có default route. ACL trên `ls-a2` **không** phải là cơ chế cô lập Tenant B.

### Hành vi OVN ACL trên `ls-a2`
Quy tắc ACL trên `ls-a2`:
- **Direction:** `to-lport`
- **Priority:** `100`
- **Match:** `ip4 && tcp && tcp.dst == 8080`
- **Action:** `drop`

Kết quả:
- Khi **bật ACL**: kết nối HTTP TCP/8080 từ `A1` đến `A3` (`10.10.3.10:8080`) bị drop (timeout), nhưng `ping` (ICMP) từ `A1` đến `A3` vẫn hoạt động bình thường.
- Khi **gỡ ACL**: kết nối HTTP TCP/8080 từ `A1` đến `A3` hoạt động trở lại bình thường.

---

## 5. Phân loại an toàn & Hướng dẫn chạy các script

> [!IMPORTANT]
> **Bảo toàn lab đang chạy:** Không chạy lệnh reset hay xóa tài nguyên trên lab hiện tại. Các script dưới đây được thiết kế để **kiểm tra tài nguyên tồn tại trước khi tạo** và bỏ qua nếu cấu hình đã khớp.

| Script | Mức độ an toàn trên lab đang chạy | Đối tượng sử dụng |
|---|---|---|
| `06-configure-acl.sh --action status` | **An toàn tuyệt đối (Chỉ đọc)** | Kiểm tra trạng thái ACL trên `ovn1` |
| `07-test-connectivity.sh` | **An toàn tuyệt đối (Chỉ đọc)** | Tự động đọc trạng thái ACL thực tế và kiểm thử kết nối trên `ovn1` |
| `01-install-ovs-ovn.sh` .. `05-configure-router.sh` | **Idempotent (Kiểm tra & Bỏ qua nếu đã có)** | Dùng cho **VM mới** để tái lập lab, hoặc chạy kiểm chứng trên lab hiện có mà không ghi đè |
| `06-configure-acl.sh --action enable\|disable` | **Thay đổi đúng rule ACL khi được yêu cầu** | Bật/tắt rule TCP/8080 trên `ls-a2` |
| `99-cleanup-lab.sh` | **NGUY HIỂM / TẮT MẶC ĐỊNH** | Chỉ dùng khi muốn tháo dỡ lab; yêu cầu `--enable-cleanup` và xác nhận `YES` |

### Bước 1: Cài đặt OVS và OVN (`01-install-ovs-ovn.sh`)
- Trên `ovn1`:
  ```bash
  sudo bash scripts/01-install-ovs-ovn.sh --role central
  ```
- Trên `ovn2`:
  ```bash
  sudo bash scripts/01-install-ovs-ovn.sh --role chassis
  ```

### Bước 2: Cấu hình OVN Central (`02-configure-central.sh`)
- Chỉ chạy trên `ovn1`:
  ```bash
  sudo bash scripts/02-configure-central.sh
  ```

### Bước 3: Cấu hình OVN Chassis & Geneve (`03-configure-chassis.sh`)
- Trên `ovn1`:
  ```bash
  sudo bash scripts/03-configure-chassis.sh --node ovn1
  ```
- Trên `ovn2`:
  ```bash
  sudo bash scripts/03-configure-chassis.sh --node ovn2
  ```

### Bước 4: Tạo Logical Switches, Ports, Namespaces và Veth (`04-create-topology.sh`)
- Trên `ovn1` (tạo đối tượng OVN Northbound):
  ```bash
  sudo bash scripts/04-create-topology.sh --scope ovn
  ```
- Trên `ovn1` (tạo `ns-a1`, `ns-b1` và gắn vào `br-int`):
  ```bash
  sudo bash scripts/04-create-topology.sh --scope host --node ovn1
  ```
- Trên `ovn2` (tạo `ns-a2`, `ns-a3`, `ns-b2` và gắn vào `br-int`):
  ```bash
  sudo bash scripts/04-create-topology.sh --scope host --node ovn2
  ```

### Bước 5: Cấu hình Logical Router `lr-a` (`05-configure-router.sh`)
- Chỉ chạy trên `ovn1`:
  ```bash
  sudo bash scripts/05-configure-router.sh
  ```

### Bước 6: Quản lý ACL trên `ls-a2` (`06-configure-acl.sh`)
- Chỉ chạy trên `ovn1`:
  ```bash
  sudo bash scripts/06-configure-acl.sh --action status
  sudo bash scripts/06-configure-acl.sh --action enable
  sudo bash scripts/06-configure-acl.sh --action disable
  ```

---

## 6. Hướng dẫn kiểm thử kết nối (`07-test-connectivity.sh`)

1. Trên **`ovn2`**, bật HTTP server thử nghiệm trong namespace `ns-a3`:
   ```bash
   sudo ip netns exec ns-a3 python3 -m http.server 8080 --bind 10.10.3.10
   ```
2. Trên **`ovn1`**, chạy kiểm thử **tự động phát hiện trạng thái ACL hiện tại** (không giả định và không thay đổi ACL):
   ```bash
   sudo bash scripts/07-test-connectivity.sh
   ```
3. *(Tùy chọn)* Nếu muốn kiểm chứng rõ cả hai trạng thái ACL:
   ```bash
   sudo bash scripts/06-configure-acl.sh --action disable
   sudo bash scripts/07-test-connectivity.sh --acl-state disabled

   sudo bash scripts/06-configure-acl.sh --action enable
   sudo bash scripts/07-test-connectivity.sh --acl-state enabled
   ```

---

## 7. Giới hạn hiện tại (Known Limitations)

- Kết nối OVN NB (`6641`) và SB (`6642`) sử dụng `ptcp` không mã hóa TLS (phù hợp môi trường lab nội bộ, không dùng cho production).
- OVN Central chạy đơn nút trên `ovn1` (chưa cấu hình HA / Raft cluster).
- Chưa bật `port_security` trên các logical port và chưa cấu hình DHCP/DNS của OVN (IP/route được gán tĩnh trong từng namespace).
- Các network namespace và veth được tạo bằng `ip netns` / `ip link` sẽ không tự khôi phục sau khi reboot VM nếu chưa chạy lại script `04-create-topology.sh --scope host`.

---

## 8. Dọn dẹp môi trường (Cleanup — Tắt mặc định, cần xác nhận thủ công)

> [!CAUTION]
> Script [99-cleanup-lab.sh](file:///D:/project-mths-2/scripts/99-cleanup-lab.sh) được **tắt mặc định** để bảo vệ lab đang hoạt động. Nếu chạy không có `--enable-cleanup`, script sẽ thoát ngay lập tức và không thay đổi gì. Chỉ mở khóa khi bạn thực sự muốn tháo dỡ lab trên từng VM và nhập `YES` để xác nhận:

```bash
# Trên ovn1 (xóa OVN Northbound switches, router, ACL):
sudo bash scripts/99-cleanup-lab.sh --enable-cleanup --scope ovn

# Trên ovn1 (xóa port br-int và namespace cục bộ):
sudo bash scripts/99-cleanup-lab.sh --enable-cleanup --scope host --node ovn1

# Trên ovn2 (xóa port br-int và namespace cục bộ):
sudo bash scripts/99-cleanup-lab.sh --enable-cleanup --scope host --node ovn2
```
