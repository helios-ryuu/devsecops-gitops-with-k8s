# Đánh giá Hiệu năng & Sức mạnh Hạ tầng Dịch vụ (Benchmark Report)

Tài liệu tổng hợp kết quả đo kiểm độ trễ, cân bằng tải, sức chịu tải cực hạn (load/stress test) và phân tích telemetry từ Prometheus cho hệ thống web **NT548** (`https://nt548.helios.id.vn`) trên cụm Kubernetes Hybrid.

- **Thời điểm kiểm thử:** `29/11/2026` (`10:45 – 11:05 +07`)
- **Nền tảng kiểm thử:** Kubernetes `v1.37.1` (`kubeadm`), Cilium eBPF `1.20.5`, WireGuard `wg0`, Traefik HA `v3.8.0` (`traefik-43.0.0`), Longhorn `v1.13.0`, Next.js 16 Standalone (`app-prod`), Redis `8` (`redis-0`)
- **Công cụ đo & giám sát:** `curl`, `hey v0.1.5`, Prometheus Proxy API & [scripts/check.sh](../scripts/check.sh)

> Các tài liệu liên quan: [README.md](../README.md) • [ARCHITECTURE.md](./ARCHITECTURE.md) • [REPORT.md](./REPORT.md) • [RUNBOOK.md](./RUNBOOK.md) • [LOG.md](./LOG.md)

---

## 1. Môi trường, Kiến trúc Luồng Dữ liệu & Phương pháp Đo

### 1.1. Hai tuyến kiểm thử

1. **End-to-End qua Cloudflare (tuyến người dùng thực tế):**
   ```text
   Client -> Cloudflare Edge (TLS Full Strict) -> <VPS_PUBLIC_IP>:443 (Cilium eBPF LB)
          -> WireGuard wg0 -> Traefik HA (x2) -> web-deployment (x2) -> redis-0
   ```
2. **Direct VIP (bỏ qua Cloudflare — đo trần thực tế của cụm):**
   ```text
   Client -> <VPS_PUBLIC_IP>:443 (Cilium eBPF LB) -> WireGuard wg0
          -> Traefik HA (x2) -> web-deployment (x2) -> redis-0
   ```
   *(Tách riêng độ trễ mạng Edge và tránh giới hạn tốc độ WAF của Cloudflare để xác định đúng điểm bão hòa phần cứng/ứng dụng của cụm.)*

### 1.2. Cấu hình tài nguyên trên đường đi dữ liệu

| Thành phần | Vị trí / Phân bổ | Tài nguyên / Cấu hình | Ghi chú |
|---|---|---|---|
| `server-01` | Cloud VPS (`wg0: 10.100.0.1`) | `3 vCPU`, `5.7 GiB` RAM allocatable | Control Plane + Cilium eBPF LoadBalancer (`<VPS_PUBLIC_IP>/32`) |
| `worker-01` | On-Prem NVMe (`wg0: 10.100.0.2`) | `6 vCPU`, `7.5 GiB` RAM allocatable | LAN `1 Gbps` (`10.10.0.0/24`); ping LAN sang `worker-02` đạt `0.337 ms` (`0%` loss) |
| `worker-02` | On-Prem HDD (`wg0: 10.100.0.3`) | `6 vCPU`, `7.0 GiB` RAM allocatable | LAN `1 Gbps` (`10.10.0.0/24`); lưu PVC `redis-data-redis-0` (`1Gi` Longhorn) |
| `traefik` | `replicas: 2` (trải đều 2 worker) | `req 100m / 160Mi`, `lim 500m / 384Mi` / Pod | Ingress HA, chấm dứt TLS Cloudflare Origin |
| `web-deployment` | `replicas: 2` (trải đều 2 worker) | `req 50m / 96Mi`, `lim 1000m / 320Mi` / Pod | Next.js 16 Standalone (Node.js single-thread SSR) |
| `redis-0` | `replicas: 1` (`worker-02`) | `req 50m / 64Mi`, `lim 350m / 192Mi` | [app/src/lib/redis.ts](../app/src/lib/redis.ts) mở TCP thuần + `AUTH` mỗi request (không pooling) |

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

## 5. Kết luận Sức mạnh Hạ tầng Dịch vụ & Khuyến nghị Mở rộng

### 5.1. Đánh giá tổng quan 4 trụ cột hạ tầng

1. **Năng lực chịu tải thực tế (Capacity):** Vượt xa yêu cầu vận hành của một hệ thống web đồ án hoặc doanh nghiệp vừa và nhỏ — đạt đỉnh **1,046.5 RPS** cho endpoint nhẹ (`/healthz`), **773.4 RPS** cho endpoint kiểm tra dữ liệu (`/ready`, `p99 = 140.6 ms`), và **140.5 RPS** cho trang chủ Full React SSR + ghi Redis (`/`), với **0% lỗi trên 106,674 requests**.
2. **Dư địa hạ tầng nền tảng (Infrastructure Headroom):** Tầng mạng Hybrid (`Cilium eBPF LB` + `WireGuard wg0` + `LAN 1 Gbps`), `Traefik HA` (`14%–16%` CPU limit), `redis-0` (`6%` CPU limit) và cả 3 node (`20.6%–23.0%` CPU toàn máy, RAM trống `3.21–5.11 GiB`/node, `IOwait < 0.8%`) đều còn rất rảnh. **Hạ tầng nền tảng hiện tại đủ sức gánh gấp 4–5 lần tải ứng dụng hiện nay mà chưa cần nâng cấp phần cứng.**
3. **Tính sẵn sàng & Cân bằng tải (HA & Load Balancing):** Lưu lượng chia đều `21/19` (`52.5% / 47.5%`) giữa hai Worker; không xuất hiện OOM hay rớt kết nối kể cả khi bị ép quá ngưỡng bão hòa tới `300` kết nối đồng thời.
4. **Độ ổn định lưu trữ & Giám sát:** Longhorn `replicas: 2` duy trì `IOwait` cực thấp (`0.12% – 0.14%` trên cả hai Worker) trong suốt đợt stress test; Prometheus kết hợp [scripts/check.sh](../scripts/check.sh) khoanh vùng chính xác điểm nghẽn tới từng container.

### 5.2. Bảng quy đổi ngưỡng vận hành khuyến nghị (với cấu hình hiện tại)

| Tuyến / Tác vụ | Ngưỡng vận hành tối ưu (p95 thấp, an toàn) | Trần bão hòa (0% lỗi) | Giới hạn chính |
|---|---|---:|---|
| `/healthz` (HTTP API nhẹ) | **~800 – 1,000 RPS** (`p95 <= 211 ms`) | **1,046.5 RPS** | CPU Pod `web-deployment` |
| `/ready` (API + Redis `PING`) | **~600 – 770 RPS** (`p50 58 ms`, `p99 141 ms`) | **773.4 RPS** | CPU Node.js + TCP/AUTH mỗi request |
| `/` (Full Next.js SSR + Redis `INCR`) | **~100 – 137 RPS** (`p50 316 ms`, `p99 989 ms`) | **140.5 RPS** | CPU React SSR single-thread (`2 × 1000m`) |

### 5.3. Lộ trình mở rộng khi lưu lượng tăng cao hơn (không cần nâng phần cứng)

1. **Scale ngang ứng dụng / bật HPA cho `web-deployment`:** Tăng từ `replicas: 2` lên `4` (hoặc gắn `HorizontalPodAutoscaler` ngưỡng CPU `70%`) sẽ nhân đôi năng lực React SSR lên **~260–280 RPS** nhờ tận dụng ngay phần CPU còn trống (~`78%`) trên hai Worker.
2. **Tái sử dụng kết nối Redis (Connection Pooling / Keep-Alive):** Chuyển `net.createConnection` theo từng request trong [app/src/lib/redis.ts](../app/src/lib/redis.ts) sang socket pool giữ kết nối sẵn, giúp bỏ chi phí bắt tay TCP + `AUTH` mỗi request, đưa `/ready` tiệm cận trần **~1,000 RPS** và tránh cạn cổng `TIME_WAIT` khi tải kéo dài.
3. **Bật Edge Caching / Next.js ISR qua Cloudflare:** Đối với các trang nội dung ít biến động, kích hoạt `Cache-Control` / ISR ở tầng Next.js + Cloudflare Edge để đẩy khả năng phục vụ người dùng cuối lên hàng nghìn RPS mà không dồn tải SSR về cụm Kubernetes.

---

## 6. Phụ lục: Lệnh Tái lập Benchmark

```bash
# Cài công cụ hey (nếu chưa có)
go install github.com/rakyll/hey@latest
export PATH="$HOME/go/bin:$PATH"

# Khai báo Public IP của VPS (server-01)
export VPS_PUBLIC_IP="<VPS_PUBLIC_IP>"

# 1. Đo độ trễ từng chặng qua Cloudflare
for ep in /healthz /ready /; do
  echo "=== $ep ==="
  for i in 1 2 3 4 5; do
    curl -sS -o /dev/null -w "  #$i code=%{http_code} dns=%{time_namelookup}s tcp=%{time_connect}s tls=%{time_appconnect}s ttfb=%{time_starttransfer}s total=%{time_total}s\n" \
      "https://nt548.helios.id.vn${ep}"
  done
done

# 2. Kiểm tra cân bằng tải giữa 2 Worker
seq 1 40 | xargs -P 8 -I{} curl -sS https://nt548.helios.id.vn/ready \
  | jq -r '[.pod, (.latencyMs|tostring)] | @tsv' \
  | awk '{cnt[$1]++; sum[$1]+=$2} END {for (p in cnt) printf "%-34s requests=%-3d avg_redis=%.2fms\n", p, cnt[p], sum[p]/cnt[p]}'

# 3. Load test qua Cloudflare
hey -z 20s -c 20 https://nt548.helios.id.vn/ready
hey -z 20s -c 20 https://nt548.helios.id.vn/healthz
hey -z 10s -c 15 https://nt548.helios.id.vn/

# 4. Stress test tìm trần bão hòa thẳng vào Traefik VIP (bỏ qua Cloudflare)
for c in 20 50 100 200 300; do
  hey -z 20s -c "$c" -t 10 -host nt548.helios.id.vn "https://${VPS_PUBLIC_IP}/ready"
  sleep 5
done

for c in 100 200; do
  hey -z 20s -c "$c" -t 10 -host nt548.helios.id.vn "https://${VPS_PUBLIC_IP}/healthz"
  sleep 5
done

for c in 50 100; do
  hey -z 15s -c "$c" -t 10 -host nt548.helios.id.vn "https://${VPS_PUBLIC_IP}/"
  sleep 5
done

# 5. Kiểm tra sức khỏe toàn cụm sau khi chạy tải
./scripts/check.sh get health,resource
```
