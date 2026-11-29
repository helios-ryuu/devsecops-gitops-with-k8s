# Đánh giá Hiệu năng & Sức mạnh Hạ tầng Dịch vụ (Benchmark Report)

Tài liệu tổng hợp kết quả đo kiểm độ trễ, cân bằng tải, sức chịu tải cực hạn (load/stress test) và phân tích telemetry từ Prometheus cho hệ thống web **NT548** (`https://nt548.helios.id.vn`) trên cụm Kubernetes Hybrid.

- **Thời điểm kiểm thử:** `29/11/2026` *(Đợt 1 Baseline: `10:45 – 11:05 +07`; Đợt 2 Redis Pool + 4 Pod: `12:12 – 12:18 +07`; Đợt 3 Traefik 1000m + HPA 2..6: `12:38 – 12:41 +07`)*
- **Nền tảng kiểm thử:** Kubernetes `v1.37.1` (`kubeadm`), Cilium eBPF `1.20.5`, WireGuard `wg0`, Traefik HA `v3.8.0` (`traefik-43.0.0`), Longhorn `v1.13.0`, Metrics Server `3.14.0` (`v0.9.0`), Next.js 16 Standalone (`app-prod`), Redis `8` (`redis-0`)
- **Công cụ đo & giám sát:** `curl`, `hey v0.1.5`, `kubectl top`, Prometheus Proxy API & [scripts/check.sh](../scripts/check.sh)

> Các tài liệu liên quan: [README.md](../README.md) • [ARCHITECTURE.md](./ARCHITECTURE.md) • [REPORT.md](./REPORT.md) • [RUNBOOK.md](./RUNBOOK.md) • [LOG.md](./LOG.md)

---

## 1. Môi trường, Kiến trúc Luồng Dữ liệu & Phương pháp Đo

### 1.1. Hai tuyến kiểm thử

1. **End-to-End qua Cloudflare (tuyến người dùng thực tế):**
   ```text
   Client -> Cloudflare Edge (TLS Full Strict) -> <VPS_PUBLIC_IP>:443 (Cilium eBPF LB)
          -> WireGuard wg0 -> Traefik HA (x2) -> web-deployment (2 -> 4 -> HPA 2..6) -> redis-0
   ```
2. **Direct VIP (bỏ qua Cloudflare — đo trần thực tế của cụm):**
   ```text
   Client -> <VPS_PUBLIC_IP>:443 (Cilium eBPF LB) -> WireGuard wg0
          -> Traefik HA (x2) -> web-deployment (2 -> 4 -> HPA 2..6) -> redis-0
   ```
   *(Tách riêng độ trễ mạng Edge và tránh giới hạn tốc độ WAF của Cloudflare để xác định đúng điểm bão hòa phần cứng/ứng dụng của cụm.)*

### 1.2. Cấu hình tài nguyên trên đường đi dữ liệu

| Thành phần | Vị trí / Phân bổ | Tài nguyên / Cấu hình | Ghi chú |
|---|---|---|---|
| `server-01` | Cloud VPS (`wg0: 10.100.0.1`) | `3 vCPU`, `5.7 GiB` RAM allocatable | Control Plane + Cilium eBPF LoadBalancer (`<VPS_PUBLIC_IP>/32`) |
| `worker-01` | On-Prem NVMe (`wg0: 10.100.0.2`) | `6 vCPU`, `7.5 GiB` RAM allocatable | LAN `1 Gbps` (`10.10.0.0/24`); ping LAN sang `worker-02` đạt `0.337 ms` (`0%` loss) |
| `worker-02` | On-Prem HDD (`wg0: 10.100.0.3`) | `6 vCPU`, `7.0 GiB` RAM allocatable | LAN `1 Gbps` (`10.10.0.0/24`); lưu PVC `redis-data-redis-0` (`1Gi` Longhorn) |
| `traefik` | `replicas: 2` (trải đều 2 worker) | **Đợt 1–2:** `lim 500m / 384Mi`<br>**Đợt 3:** `lim 1000m / 384Mi`, `bufferingSize: 100` | Ingress HA, chấm dứt TLS Cloudflare Origin |
| `web-deployment` | **Đợt 1:** `2` Pod (1-1)<br>**Đợt 2:** `4` Pod (2-2)<br>**Đợt 3:** HPA `2..6` (3-3) | **Đợt 1–2:** `req 50m / 96Mi`<br>**Đợt 3:** `req 250m / 96Mi`, `lim 1000m / 320Mi` | Next.js 16 Standalone (Node.js single-thread SSR); chia đều hai Worker qua `topologySpreadConstraints` |
| `redis-0` | `replicas: 1` (`worker-02`) | `req 50m / 64Mi`, `lim 350m / 192Mi` | [app/src/lib/redis.ts](../app/src/lib/redis.ts): Đợt 1 mở TCP + `AUTH` mỗi request; **Đợt 2–3** dùng Persistent Socket Pool (`6` kết nối/Pod) |

### 1.3. Ba endpoint kiểm thử

- `/healthz`: thuần Next.js + Traefik + WireGuard (không chạm Redis), dùng để đo trần thông lượng tầng mạng & HTTP.
- `/ready`: Next.js + Redis `PING` + trả JSON `{pod, latencyMs}`, dùng làm bài đo tải chính toàn chuỗi mà không làm sai lệch bộ đếm lượt truy cập trang chủ.
- `/`: Full Next.js 16 React SSR streaming + Redis `INCR`, đo năng lực render trang đầy đủ kèm ghi cơ sở dữ liệu.

---

## 2. Kiểm chứng Độ trễ Đơn lẻ & Cân bằng tải (Baseline & Load Balancing)

### 2.1. Độ trễ từng chặng qua Cloudflare (`curl`, 5 mẫu mỗi endpoint)

| Endpoint | Mã HTTP | DNS | TCP | TLS | Total (min–max) | Ghi chú |
|---|---:|---:|---:|---:|---:|---|
| `/healthz` | `5/5` HTTP `200` | `1.8 – 2.8 ms` | `48 – 60 ms` | `104 – 568 ms` | `524 – 1,009 ms` | Bao gồm TLS handshake mới mỗi lượt `curl` |
| `/ready` | `5/5` HTTP `200` | `1.7 – 2.4 ms` | `47 – 55 ms` | `108 – 411 ms` | `270 – 603 ms` | Đã gồm Redis `PING` nội cụm |
| `/` | `5/5` HTTP `200` | `1.4 – 2.1 ms` | `47 – 55 ms`* | `101 – 180 ms`* | `349 – 610 ms`* | *Mẫu `#1` tổng `1,638 ms` do TCP connect đầu tiên `1,085 ms` |

### 2.2. Cân bằng tải giữa 2 Worker (`40` request `/ready`, concurrency `8`)

| Pod phục vụ | Node | Số request | Tỉ lệ | Độ trễ Redis trung bình | Đường đi tới `redis-0` (`worker-02`) |
|---|---|---:|---:|---:|---|
| `web-deployment-598d57c786-2vjqz` | `worker-01` | `21 / 40` | `52.5%` | `5.14 ms` | Cross-node qua `wg0` trực tiếp trên LAN `1 Gbps` |
| `web-deployment-598d57c786-hvsw9` | `worker-02` | `19 / 40` | `47.5%` | `2.79 ms` | Same-node nội bộ trên `worker-02` |

> Lưu lượng được điều phối cân bằng gần như tuyệt đối **50/50** giữa hai Worker; độ trễ Redis chéo node qua WireGuard trên LAN chỉ chênh **~2.35 ms** so với cùng node.

---

## 3. Kết quả Load Test & Stress Test (`hey v0.1.5`)

> **Kết quả tổng hợp trên toàn bộ 12 lượt kiểm thử (`4,312` requests qua Cloudflare + `102,362` requests thẳng Direct VIP):**
> - Tổng lưu lượng đã phục vụ: **106,674 requests**
> - Tỉ lệ thành công: **100.00% HTTP 200 OK** (**0** lỗi `4xx`/`5xx`, **0** timeout, **0** `OOMKilled`, **0** Pod restart)

### 3.1. End-to-End qua Cloudflare (`https://nt548.helios.id.vn`)

| Endpoint | Concurrency | Thời lượng | Requests (`200 OK`) | **RPS** | **Avg** | **p50** | **p95** | **p99** |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `/healthz` | 20 | 20s | 2,174 (`100%`) | **106.8** | 185.2 ms | 144.6 ms | 403.9 ms | 654.1 ms |
| `/ready` | 20 | 20s | 1,523 (`100%`) | **75.2** | 263.7 ms | 152.7 ms | 418.7 ms | 5,545.5 ms* |
| `/` (Full SSR + `INCR`) | 15 | 10s | 615 (`100%`) | **59.1** | 247.9 ms | 195.3 ms | 473.0 ms | 737.5 ms |

*\*Mốc `p99 = 5,545.5 ms` ở lượt đầu `/ready` xuất phát từ `DNS-lookup: slowest 5.2703s` trên 20 kết nối mở đầu từ máy client; sau khi có DNS cache thì cả `/healthz` và `/` đều ghi nhận `DNS-lookup = 0.0000s` (average `0.0000–0.0001s`).*

### 3.2. Direct VIP (`https://<VPS_PUBLIC_IP>` — Đường cong bão hòa thực tế)

| Endpoint | Concurrency | Thời lượng | Requests (`200 OK`) | **RPS** | **Avg** | **p50** | **p95** | **p99** | Nhận xét |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---|
| **`/healthz`** | **100** | 20s | 21,050 (`100%`) | **1,046.5** | 95.4 ms | 74.1 ms | 211.3 ms | 331.4 ms | **Đỉnh thông lượng Next.js + Traefik + WG** |
| `/healthz` | 200 | 20s | 15,807 (`100%`) | 768.8 | 255.4 ms | 227.5 ms | 438.5 ms | 737.6 ms | Quá ngưỡng tối ưu, tăng xếp hàng |
| `/ready` | 20 | 20s | 6,269 (`100%`) | 312.7 | 63.9 ms | 59.1 ms | 86.1 ms | 158.6 ms | Tải nhẹ, độ trễ cực phẳng |
| **`/ready`** | **50** | 20s | 15,513 (`100%`) | **773.4** | **64.5 ms** | **58.3 ms** | **98.3 ms** | **140.6 ms** | **Điểm tối ưu (Sweet Spot)** |
| `/ready` | 100 | 20s | 13,670 (`100%`) | 681.4 | 146.6 ms | 102.1 ms | 419.6 ms | 597.5 ms | Bắt đầu chạm trần CPU Node.js + TCP Redis |
| `/ready` | 200 | 20s | 14,846 (`100%`) | 728.9 | 271.3 ms | 213.4 ms | 626.9 ms | 840.2 ms | Bão hòa phẳng ~700–770 RPS |
| `/ready` | 300 | 20s | 10,966 (`100%`) | 522.9 | 563.6 ms | 509.3 ms | 1,136.8 ms | 1,706.4 ms | Quá bão hòa (hàng đợi tăng mạnh) |
| **`/` (Full SSR)** | **50** | 15s | 2,099 (`100%`) | **137.3** | 362.9 ms | 316.3 ms | 700.3 ms | 988.5 ms | **Điểm tối ưu Full SSR** |
| **`/` (Full SSR)** | **100** | 15s | 2,142 (`100%`) | **140.5** | 706.8 ms | 579.8 ms | 1,579.5 ms | 1,683.4 ms | **Trần CPU React SSR (~140 RPS)** |

---

## 4. Phân tích Telemetry từ Prometheus & Định vị Nút cổ chai

### 4.1. Mức tiêu thụ Container ngay sau đợt stress test (cửa sổ `1m`)

| Pod / Container | Node | CPU thực dùng | CPU Limit | CPU Throttled (`1m`) | RAM Working Set | RAM Limit |
|---|---|---:|---:|---:|---:|---:|
| `app-prod/web-deployment-598d57c786-hvsw9` (`web`) | `worker-02` | `678m` | `1000m` | **`85.0%`** | `181 MiB` | `320 MiB` |
| `app-prod/web-deployment-598d57c786-2vjqz` (`web`) | `worker-01` | `526m` | `1000m` | **`54.0%`** | `96 MiB` | `320 MiB` |
| `traefik/traefik-c77f754cf-mmsst` (`traefik`) | `worker-02` | `78m` | `500m` | `1.1%` | `120 MiB` | `384 MiB` |
| `traefik/traefik-c77f754cf-vqcnb` (`traefik`) | `worker-01` | `68m` | `500m` | `1.6%` | `59 MiB` | `384 MiB` |
| `app-prod/redis-0` (`redis`) | `worker-02` | `21m` | `350m` | `3.7%` | `6 MiB` | `192 MiB` |

### 4.2. Sức khỏe Node & Toàn cụm sau đợt stress test (`scripts/check.sh get health,resource`, cửa sổ `5m`)

| Node | RAM Available | CPU Busy (`5m`) | IOwait (`5m`) | Peak Disk Busy | Trạng thái |
|---|---:|---:|---:|---:|---|
| `server-01` (Control Plane + LB) | `3.21 GiB` | `23.0%` | `0.76%` | `2.83%` | `Ready` |
| `worker-01` (NVMe) | `4.72 GiB` | `20.6%` | `0.12%` | `0.53%` | `Ready` |
| `worker-02` (HDD) | `5.11 GiB` | `21.5%` | `0.14%` | `0.65%` | `Ready` |

- **Verdict tổng thể:** `3/3` Nodes Ready, `53/53` Pods Ready/Succeeded, `4/4` PVCs Bound, `33/33` Workloads Available, `0` OOMKilled, `0` restart phát sinh (`Container Restarts` giữ nguyên `58`), `[VERDICT] Cluster check passed: 0 critical issues detected.`

### 4.3. Định vị chính xác nút cổ chai

1. **Nút cổ chai duy nhất nằm ở CPU của 2 Pod `web-deployment` (React SSR single-threaded trong Node.js):**
   - Trong bài stress test `/`, khi tăng concurrency gấp đôi từ `c=50` lên `c=100`, thông lượng đứng yên ở **`137.3 -> 140.5 RPS`** trong khi thời gian đọc body SSR (`resp read`) tăng gấp đôi (`277.7 ms -> 575.0 ms`) và `web` chạm ngưỡng throttle **`54% – 85%`**.
2. **Chênh lệch giữa `/healthz` (`1,046.5 RPS`) và `/ready` (`773.4 RPS`) đến từ việc không tái sử dụng socket Redis:**
   - `redis-0` mới dùng **`21m / 350m`** CPU (~`6%`) và **`6 MiB`** RAM — hoàn toàn chưa chạm tải.
   - Độ sụt giảm `~270 RPS` xuất phát từ chi phí vòng lặp sự kiện Node.js mở/đóng kết nối TCP mới kèm lệnh `AUTH` cho mỗi request trong [app/src/lib/redis.ts](../app/src/lib/redis.ts).
3. **Chênh lệch giữa Cloudflare (`p50 ~145–153 ms`) và Direct VIP (`p50 ~58–74 ms`):**
   - Đi qua Cloudflare Edge cộng thêm **`~85–95 ms`** độ trễ mạng biên (Edge routing + TLS termination + forward qua Internet về VPS).

---

## 5. Kết quả Sau Tối ưu (`4 Replicas` + Persistent Redis Pool) & So sánh Trước / Sau

Sau khi áp dụng tổ hợp tối ưu **1A + 2 + 3C** (tăng `web-deployment` từ `2` → `4` Pod trải đều 2-2 qua `topologySpreadConstraints`, nâng cấp [app/src/lib/redis.ts](../app/src/lib/redis.ts) sang Persistent TCP Socket Pool mặc định `6` kết nối/Pod, giữ nguyên `/` Dynamic SSR), nhóm tiến hành đo lại toàn diện lúc `12:12 – 12:18 +07`.

- **Trạng thái GitOps trước khi đo:** ArgoCD `app-prod` `Synced / Healthy`; `4/4` Pod `web-deployment` ở trạng thái `Running` (`0` restart), chia đều `2` Pod trên `worker-01` (`bmr8q`, `nf5zn`) + `2` Pod trên `worker-02` (`9zthg`, `c8pqq`).

### 5.1. Cân bằng tải 4 Pod & Độ trễ Redis nội bộ (`80` requests `/ready`, concurrency `16`)

| Pod phục vụ | Node | Số request | Tỉ lệ | Độ trễ Redis trung bình (Trước → Sau) | Mức cải thiện |
|---|---|---:|---:|---:|---|
| `web-deployment-6cd894f4dc-9zthg` | `worker-02` | `19 / 80` | `23.8%` | `2.79 ms` → **`0.89 ms`** | Nhanh hơn **3.1×** |
| `web-deployment-6cd894f4dc-c8pqq` | `worker-02` | `20 / 80` | `25.0%` | `2.79 ms` → **`0.95 ms`** | Nhanh hơn **2.9×** |
| `web-deployment-6cd894f4dc-bmr8q` | `worker-01` | `20 / 80` | `25.0%` | `5.14 ms` → **`1.70 ms`** | Nhanh hơn **3.0×** |
| `web-deployment-6cd894f4dc-nf5zn` | `worker-01` | `21 / 80` | `26.2%` | `5.14 ms` → **`1.71 ms`** | Nhanh hơn **3.0×** |

### 5.2. Bảng so sánh Trước vs Sau tối ưu — Direct VIP (`https://<VPS_PUBLIC_IP>`, 100% HTTP `200`, `0` lỗi)

Tổng **90,661** requests hợp lệ ở hai mốc chuẩn `c=50` và `c=100` (cùng **4,263** requests qua Cloudflare = **94,924** requests sạch với **100.00% HTTP 200 OK**, `0` lỗi):

| Kịch bản | Trước (`2 Pod`, non-pooled) | Sau (`4 Pod`, Redis Pool) | Cải thiện |
|---|---|---|---|
| `/ready` (`c=50`, 20s) | `773.4 RPS` (`p50 58.3 ms`, `p95 98.3 ms`, `p99 140.6 ms`) | **`853.8 RPS`** (`17,120` reqs, `p50 53.7 ms`, `p95 79.3 ms`, `p99 164.1 ms`) | **+10.4% RPS**, `p95` giảm `19%` |
| **`/ready` (`c=100`, 20s)** | `681.4 RPS` (`p50 102.1 ms`, `p95 419.6 ms`, `p99 597.5 ms`) | **`1,591.4 RPS`** (`31,909` reqs, `p50 54.8 ms`, `p95 98.9 ms`, `p99 178.4 ms`) | **+133.6% (gấp 2.34×)**, `p99` giảm **3.3×** |
| **`/healthz` (`c=100`, 20s)** | `1,046.5 RPS` (`p50 74.1 ms`, `p95 211.3 ms`, `p99 331.4 ms`) | **`1,622.6 RPS`** (`32,641` reqs, `p50 53.3 ms`, `p95 101.5 ms`, `p99 204.0 ms`) | **+55.0% (gấp 1.55×)**, `p99` giảm `38%` |
| **`/` Full SSR (`c=50`, 15s)** | `137.3 RPS` (`p50 316.3 ms`, `p95 700.3 ms`, `p99 988.5 ms`) | **`300.3 RPS`** (`4,617` reqs, `p50 123.2 ms`, `p95 409.3 ms`, `p99 682.5 ms`) | **+118.7% (gấp 2.19×)**, `p50` giảm **2.6×** |
| **`/` Full SSR (`c=100`, 15s)** | `140.5 RPS` (`p50 579.8 ms`, `p95 1,579.5 ms`, `p99 1,683.4 ms`) | **`283.8 RPS`** (`4,374` reqs, `p50 232.9 ms`, `p95 930.0 ms`, `p99 1,213.0 ms`) | **+102.0% (gấp 2.02×)**, `p50` giảm **2.5×** |

### 5.3. End-to-End qua Cloudflare sau tối ưu (`4,263` requests, 100% HTTP `200`, `0` lỗi)

| Endpoint | Concurrency | Thời lượng | Requests (`200 OK`) | **RPS** | **Avg** | **p50** | **p95** | **p99** |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `/ready` | 20 | 20s | 1,832 (`100%`) | **89.9** *(trước: 75.2, +19.5%)* | 219.7 ms | 147.5 ms | 438.7 ms | 1,155.4 ms |
| `/healthz` | 20 | 20s | 1,850 (`100%`) | **81.0** | 220.6 ms | 145.2 ms | 429.4 ms | 984.5 ms |
| `/` (Full SSR + `INCR`) | 15 | 10s | 581 (`100%`) | **55.3** | 261.9 ms | **181.5 ms** *(trước: 195.3)* | 509.1 ms | 1,023.4 ms |

> **Ghi chú kỹ thuật minh bạch về các mốc `c >= 150–200` phía máy client:** Trong lượt stress test quá lớn (`c=200/400` trên `/ready`, `c=200/300` trên `/healthz`, `c=150/200` trên `/`), tiến trình `hey` phía máy client chạm giới hạn OS file descriptor (`dial tcp <VPS_PUBLIC_IP>:443: socket: too many open files`), làm sai lệch bộ đếm tổng của `hey`. Vì vậy báo cáo chỉ lấy các mốc `c=50` và `c=100` (**100% HTTP 200 OK, 0 lỗi**) làm chuẩn công bố chính thức; tuy nhiên lượng HTTP `200` thực trả ở `/` `c=150` vẫn đạt `4,922` responses trong `15.27s` (~`322 RPS`).

### 5.4. Telemetry Prometheus sau tối ưu & Nút cổ chai mới

| Mốc chụp (cửa sổ `1m`) | Thành phần | CPU thực dùng / Limit | CPU Throttled | RAM Working Set | Nhận định |
|---|---|---|---|---:|---|
| **Sau đỉnh `/ready` (`1,591+ RPS`)** | `web-deployment` (×4) | `218m / 233m / 255m / 234m` (`/ 1000m`) | `13.1% – 26.6%` | `73 – 77 MiB`/Pod | Hết hẳn nghẽn Redis; còn dư >`74%` CPU/Pod |
| | `traefik` (×2) | `200m` (`worker-02`) & `156m` (`worker-01`) (`/ 500m`) | **`41.9%` / `20.9%`** | `142 MiB` / `82 MiB` | **`traefik` bắt đầu chạm trần kế tiếp trên mốc >1,600 RPS** |
| | `redis-0` | **`52m`** (`/ 350m`, ~`15%`) | `4.8%` | **`5 MiB`** | Chịu >1,590 RPS chỉ tốn 52m CPU nhờ Socket Pool |
| | `cilium-agent` (×3) | `141m` (`server-01`), `78m` (`w1`), `67m` (`w2`) | `0% – 1.3%` | — | Tầng eBPF/WireGuard rất nhàn |
| **Sau đỉnh `/` Full SSR (`300.3 RPS`)** | `web-deployment` (×4) | `725m / 754m / 531m / 542m` (`/ 1000m`) | `32.4% – 78.4%` | `89 – 102 MiB`/Pod | Tổng ~`2.55 vCPU` SSR, chia đều theo tải mỗi worker |
| | `traefik` (×2) | `179m` (`worker-02`) & `110m` (`worker-01`) (`/ 500m`) | `1.1% – 1.2%` | `145 MiB` / `71 MiB` | Rất rảnh dưới tải Full SSR |
| | `redis-0` | `34m` (`/ 350m`) | `3.2%` | `6 MiB` | Ổn định tuyệt đối |
| | `cilium-agent` (`server-01`) | `254m` | `1.1%` | — | Chuyển tiếp mượt lưu lượng SSR lớn |

- **Độ bền liên kết mạng `worker-02` (`hp`):** Giữ vững **`Speed: 1000Mb/s | Carrier changes: 63`** (`0` lần rớt link trong suốt cả 2 đợt benchmark cực đại).

---

## 6. Kết quả Đợt 3 — Traefik `1000m` & HPA Auto-Scaling Thực chiến (`2 → 6` Pods)

Sau khi nâng cấp **Cải tiến #1** (`traefik` `limits.cpu: 1000m` + `accessLog.bufferingSize: 100`) và **Cải tiến #2** (`metrics-server 3.14.0` + `web-hpa` `2..6` Pods ngưỡng CPU `70%` + ArgoCD `RespectIgnoreDifferences=true`), nhóm tiến hành kiểm chứng thực chiến lúc `12:38 – 12:41 +07` với tổng **`93,098 / 93,098` HTTP `200 OK` (`0` lỗi, `0` timeout, `0` OOM, `0` Pod restart)**.

### 6.1. Diễn biến HPA Auto-Scaling thời gian thực (Full SSR `/` `c=60` trong `75s`)

| Mốc thời gian | Trạng thái HPA `web-hpa` (`TARGET 70%`) | Số Pod sẵn sàng | Phân bố CPU/RAM từ `kubectl top pods` |
|---|---|---:|---|
| `t = 0s` *(trước tải)* | `cpu: 0%/70%` *(đang scale-down về min `2`)* | `3` | `2m – 3m` CPU / `40 – 42 MiB` RAM |
| `t = +15s` | `cpu: 250%/70%` | **`5`** *(+2 Pod đang warmup)* | `213m – 599m` CPU / `74 – 82 MiB` RAM |
| `t = +30s` | `cpu: 142%/70%` | **`6`** *(chạm trần `maxReplicas: 6`)* | `409m – 883m` CPU (`96vbr` mới lên `53m`) / `43 – 89 MiB` |
| `t = +45s – +75s` | `cpu: 307% – 326%/70%` | **`6/6`** *(3 `worker-01` + 3 `worker-02`)* | `724m – 878m` CPU đều 6 Pod / `80 – 90 MiB` RAM |

- **Tổng kết đợt ramp-up 75s (`c=60`, Direct VIP):** **`33,092 / 33,092` HTTP `200 OK` (`100%`)**, **`440.1 RPS`**, `Avg 136.1 ms`, `p50 104.5 ms`, `p95 314.8 ms`, `p99 684.9 ms` *(tuyệt đối không rớt request nào trong lúc Pod mới tạo và khởi động)*.

### 6.2. Đo đỉnh Full SSR `/` khi HPA đạt `6` Pods & Kiểm chứng Traefik `1000m`

| Endpoint (`Direct VIP`) | Concurrency | Thời lượng | Trạng thái Pod | Requests (`200 OK`) | **RPS** | **Avg** | **p50** | **p95** | **p99** |
|---|---:|---:|---|---:|---:|---:|---:|---:|---:|
| **`/` (Full SSR + `INCR`)** | **100** | 15s | **`6` Pods (3-3)** | **8,537 (`100%`)** | **551.8** | 176.7 ms | **139.9 ms** | **369.9 ms** | **521.7 ms** |
| `/ready` (Pooled Redis) | 100 | 20s | `3 -> 5` Pods *(đang nở)* | 25,111 (`100%`) | 1,247.5 | 80.0 ms | 57.5 ms | 198.5 ms | 388.7 ms |
| `/healthz` | 100 | 20s | `3 -> 5` Pods *(đang nở)* | 26,358 (`100%`) | 1,314.5 | 76.0 ms | 55.2 ms | 195.1 ms | 365.0 ms |

### 6.3. Telemetry Prometheus & `kubectl top` tại đỉnh `6` Pods (`551.8 RPS` Full SSR)

- **Triệt tiêu hoàn toàn throttling của `traefik`:** Cả hai Pod `traefik` (`230m` và `188m` trên limit `1000m`, RAM `109 MiB` / `71 MiB`) ghi nhận **CPU Throttled `0.0%`** (so với `41.9% / 20.9%` trước khi mở limit và bật `bufferingSize: 100`).
- **`web-deployment` (×6) tại đỉnh SSR:** `585m – 810m` CPU/Pod (tổng **~3.97 vCPU** React SSR), CPU throttled giảm còn `22.2% – 36.9%`, RAM `84 – 94 MiB`/Pod.
- **`redis-0` & `cilium-agent`:** `redis-0` chỉ dùng **`47m / 350m` CPU** (`0.6%` throttled, **`5 MiB`** RAM); `cilium-agent` trên `server-01` xử lý `551.8 RPS` SSR chỉ dùng `383m` (`3.1%` throttled), hai Worker `28m – 45m` (`0%` throttled).
- **Tài nguyên sống trên 3 Node (`kubectl top nodes` ngay tại đỉnh 6 Pod SSR):**
  - `server-01`: `940m (31%)` CPU / `3,282 MiB (56%)` RAM
  - `worker-01`: `2,962m (49%)` CPU / `4,327 MiB (56%)` RAM
  - `worker-02`: `2,712m (45%)` CPU / `2,532 MiB (35%)` RAM
- **GitOps, Mạng LAN & Health Check sau đợt tải:** ArgoCD `app-prod` giữ **`Synced / Healthy`** ở `6/6` Pods (`RespectIgnoreDifferences=true` không xung đột HPA); link `1 Gbps` máy `hp` (`worker-02`) giữ `Speed: 1000Mb/s | Carrier changes: 63` (`0` lần rớt link); `scripts/check.sh` xác nhận `58/58` Pods Healthy, `43/43` APIServices Available, `9/9` Helm releases `deployed`, **`0 critical issues`**.

### 6.4. Bảng tổng kết tiến hóa hiệu năng qua 3 giai đoạn (`Direct VIP`, `100%` HTTP `200 OK`)

| Chỉ số đo | Giai đoạn 1: Baseline (`2 Pod`, non-pooled) | Giai đoạn 2: `4 Pod` + Redis Pool | Giai đoạn 3: `HPA 2..6` + Pool + `Traefik 1000m` | Tổng mức cải thiện (GĐ1 → GĐ3) |
|---|---:|---:|---:|---|
| **Full SSR `/` Peak (`c=100`)** | `140.5 RPS` (`p50 579.8 ms`, `p99 1,683 ms`) | `283.8 RPS` (`p50 232.9 ms`, `p99 1,213 ms`) | **`551.8 RPS`** (`p50 139.9 ms`, `p99 521.7 ms`) | **Gấp 3.93× (+293% RPS)**, `p50` giảm **4.1×**, `p99` giảm **3.2×** |
| **`/ready` Peak (`c=100`, 4–5 Pod)** | `681.4 RPS` (`p99 597.5 ms`) | **`1,591.4 RPS`** (`p99 178.4 ms`) | `1,247.5 RPS` *(đang nở từ 3 Pod)* | **Gấp 2.34×**, `p99` giảm **3.3×** |
| **`/healthz` Peak (`c=100`, 4–5 Pod)** | `1,046.5 RPS` (`p99 331.4 ms`) | **`1,622.6 RPS`** (`p99 204.0 ms`) | `1,314.5 RPS` *(đang nở từ 3 Pod)* | **Gấp 1.55×** |
| **Độ trễ Redis nội cụm (`avg_redis`)** | `2.79 ms` / `5.14 ms` | **`0.89–0.95 ms` / `1.70–1.71 ms`** | **`0.89–0.95 ms` / `1.70–1.71 ms`** | Nhanh hơn **~3×** |
| **`traefik` CPU Throttling ở đỉnh tải** | `1.1% – 1.6%` *(tải thấp)* | `20.9% – 41.9%` *(tải >1,590 RPS)* | **`0.0%`** *(ở 1,314 RPS & 552 SSR)* | **Triệt tiêu hoàn toàn** |

---

## 7. Kết luận Sức mạnh Hạ tầng Dịch vụ & Lộ trình Mở rộng

### 7.1. Đánh giá tổng quan 4 trụ cột hạ tầng

1. **Năng lực chịu tải thực tế (Capacity):** Qua 3 giai đoạn tối ưu, hệ thống đạt đỉnh kiểm chứng **0% lỗi** là **1,622.6 RPS** (`/healthz`), **1,591.4 RPS** (`/ready` với Redis `PING`, `p99 = 178.4 ms`), và **551.8 RPS** (`/` Full React SSR + Redis `INCR`, `p50 = 139.9 ms`, `p99 = 521.7 ms`) — tăng gần **4 lần** năng lực xử lý trang động SSR mà không cần nâng cấp phần cứng.
2. **Tự động co giãn chuẩn Production (Auto-Scaling):** `metrics-server` kết hợp `web-hpa` (`2 → 6` Pods) phản ứng trong **15–30 giây**, tự nhân đôi và nhân ba năng lực xử lý giữa cơn tăng tải đột ngột (`33,092` requests trong `75s`) với **0** lỗi và không xung đột ArgoCD `selfHeal`.
3. **Dư địa hạ tầng nền tảng (Infrastructure Headroom):** Ngay ở đỉnh tải **551.8 RPS Full SSR** trên 6 Pod (`~3.97 vCPU` app), hai Worker mới sử dụng **`45% – 49%` CPU** toàn máy (`44% – 65%` RAM còn trống), VPS `server-01` dùng **`31%` CPU**, `redis-0` dùng **`47m / 350m`** (`5 MiB` RAM), và `traefik` dùng `<23%` limit mới (`0.0%` throttled).
4. **Độ ổn định lưu trữ & Mạng LAN:** Longhorn `replicas: 2` giữ `IOwait 0.12% – 0.14%`; liên kết LAN `1 Gbps` giữa hai Worker ổn định tuyệt đối (`0` carrier drops qua hàng trăm nghìn requests stress test).

### 7.2. Bảng quy đổi ngưỡng vận hành khuyến nghị (Sau tối ưu Đợt 3)

| Tuyến / Tác vụ | Ngưỡng vận hành tối ưu (p95 thấp, an toàn) | Trần verified 0% lỗi (GĐ1 → GĐ3) | Giới hạn kế tiếp |
|---|---|---|---|
| `/healthz` (HTTP API nhẹ) | **~1,300 – 1,500 RPS** (`p50 53.3 ms`, `p95 101.5 ms`) | `1,046.5` → **`1,622.6 RPS`** | Giới hạn FD client / băng thông VPS `server-01` |
| `/ready` (API + Pooled Redis `PING`) | **~1,200 – 1,500 RPS** (`p50 54.8 ms`, `p95 98.9 ms`) | `773.4` → **`1,591.4 RPS`** | Băng thông / `cilium-agent` VPS (`3 vCPU`) |
| `/` (Full Next.js SSR + Pooled Redis `INCR`) | **~440 – 520 RPS** (`p50 104–140 ms`, `p95 315–370 ms`) | `140.5` → **`551.8 RPS`** (**+293%**) | Trần HPA `maxReplicas: 6` (~`50%` CPU Worker) |

### 7.3. Lộ trình tối ưu & mở rộng

- `[x]` **Scale ngang & Tự động co giãn (`metrics-server 3.14.0` + `web-hpa` `2..6` + ArgoCD `RespectIgnoreDifferences=true`):** Đã triển khai & kiểm chứng tự nở `3 -> 5 -> 6` Pods trong `30s`, đẩy Full SSR lên **`551.8 RPS`** (`0%` lỗi).
- `[x]` **Tái sử dụng kết nối Redis (Persistent Socket Pool trong [app/src/lib/redis.ts](../app/src/lib/redis.ts)):** Đã triển khai & kiểm chứng tăng `/ready` lên **`1,591.4 RPS`** và giảm **~3×** độ trễ Redis nội cụm.
- `[x]` **Mở trần Ingress (`traefik` `limits.cpu: 500m -> 1000m` + `accessLog.bufferingSize: 100`):** Đã triển khai & kiểm chứng giảm CPU throttling của `traefik` từ `41.9%` xuống **`0.0%`**.
- `[ ]` **Mở rộng xa hơn (nếu phục vụ hàng nghìn RPS trang `/` qua Internet):** Tách Static Shell + API động (`/api/visit`) kết hợp `Cache-Control` / Cloudflare Edge Caching để giảm tải SSR xuống cụm Kubernetes.

---

## 8. Phụ lục: Lệnh Tái lập Benchmark

```bash
# Cài công cụ hey (nếu chưa có)
go install github.com/rakyll/hey@latest
export PATH="$HOME/go/bin:$PATH"
ulimit -n 4096 2>/dev/null || true

# Khai báo Public IP của VPS (server-01)
export VPS_PUBLIC_IP="<VPS_PUBLIC_IP>"

# 1. Warm-up & Kiểm tra cân bằng tải giữa 4 Pod + độ trễ Redis Pool
seq 1 20 | xargs -P 8 -I{} curl -sS -o /dev/null https://nt548.helios.id.vn/ready
seq 1 80 | xargs -P 16 -I{} curl -sS https://nt548.helios.id.vn/ready \
  | jq -r '[.pod, (.latencyMs|tostring)] | @tsv' \
  | awk '{cnt[$1]++; sum[$1]+=$2} END {for (p in cnt) printf "%-34s requests=%-3d avg_redis=%.2fms\n", p, cnt[p], sum[p]/cnt[p]}' | sort

# 2. Load test qua Cloudflare
hey -z 20s -c 20 -t 10 https://nt548.helios.id.vn/ready
hey -z 20s -c 20 -t 10 https://nt548.helios.id.vn/healthz
hey -z 10s -c 15 -t 10 https://nt548.helios.id.vn/

# 3. Stress test thẳng vào Traefik VIP (bỏ qua Cloudflare, khuyến nghị c<=100 để tránh chạm FD limit máy client)
for c in 50 100; do
  hey -z 20s -c "$c" -t 10 -host nt548.helios.id.vn "https://${VPS_PUBLIC_IP}/ready"
  sleep 5
done

hey -z 20s -c 100 -t 10 -host nt548.helios.id.vn "https://${VPS_PUBLIC_IP}/healthz"
sleep 5

for c in 50 100; do
  hey -z 15s -c "$c" -t 10 -host nt548.helios.id.vn "https://${VPS_PUBLIC_IP}/"
  sleep 5
done

# 4. Kiểm tra link LAN máy worker-02 & sức khỏe toàn cụm sau khi chạy tải
ssh -n -p 61222 helios@10.100.0.3 'printf "Speed: %sMb/s | Carrier changes: %s\n" "$(cat /sys/class/net/enp3s0/speed)" "$(cat /sys/class/net/enp3s0/carrier_changes)"'
./scripts/check.sh get health,resource
```
