# Báo cáo Benchmark & Phân tích Hiệu năng — `project-nt548`

Tài liệu này ghi nhận kết quả kiểm thử tải (load test), kiểm tra độ ổn định (soak test) và đo đạc tài nguyên thực tế trên cụm Kubernetes GitOps sau khi hoàn thiện cấu hình hiện tại (`2` Pod `web-deployment`, Persistent Redis TCP Pool, `Traefik HA 1000m`, `metrics-server 3.14.0` phục vụ quan sát qua Headlamp, không dùng HPA).

> **Trạng thái kiểm chuẩn gần nhất (`2026-11-30 11:54:27 +0700`):** `PASSED` — **138,585 / 138,585** requests trả HTTP `200 OK`, **0** lỗi Non-200, **0** transport/timeout errors, **0** Pod restarts (`before=0 -> after=0`).

---

## 1. Mục lục

- [2. Cấu hình cụm & Môi trường kiểm thử](#2-cấu-hình-cụm--môi-trường-kiểm-thử)
- [3. Baseline Latency & Cân bằng tải](#3-baseline-latency--cân-bằng-tải)
- [4. Kết quả Load Test & Soak Test (`hey`)](#4-kết-quả-load-test--soak-test-hey)
- [5. Telemetry tài nguyên & Sức khỏe cụm](#5-telemetry-tài-nguyên--sức-khỏe-cụm)
- [6. Nhận định nút cổ chai & Hướng dẫn tái lập](#6-nhận-định-nút-cổ-chai--hướng-dẫn-tái-lập)

---

## 2. Cấu hình cụm & Môi trường kiểm thử

| Thành phần | Cấu hình vận hành hiện tại | Nguồn khai báo |
| --- | --- | --- |
| **Kubernetes Cluster** | `kubernetes-admin@kubernetes` (`v1.37.1`), 3 Nodes (`server-01`, `worker-01`, `worker-02`) | Cluster live |
| **App (`web-deployment`)** | Namespace `app-prod`, `replicas: 2`, spread 1–1 trên `worker-01` & `worker-02` (`requests: 50m / 96Mi`, `limits: 1000m / 320Mi`) | [deployment.yaml](../project-nt548/k8s-manifests/deployment.yaml) |
| **Redis (`redis-0`)** | StatefulSet 1 replica trên `worker-02`, Persistent TCP Pool | [redis.ts](../app/src/lib/redis.ts) |
| **Ingress (`Traefik`)** | `replicas: 2` (`requests: 100m / 160Mi`, `limits: 1000m / 384Mi`), `accessLog.bufferingSize: 100` | [values.yaml](../platform-core/traefik/values.yaml) |
| **Metrics Server** | Chart `3.14.0` (App `v0.9.0`), `requests: 25m / 48Mi`, `limits: 150m / 128Mi` (phục vụ Headlamp) | [values.yaml](../platform-core/metrics-server/values.yaml) |
| **Autoscaling (HPA)** | Đã gỡ bỏ HPA trên `app-prod`, giữ cố định `2` Pod web | — |
| **Kiến trúc đường truyền** | Cloudflare HTTPS (`https://nt548.helios.id.vn`) & Direct VIP (`<VPS_PUBLIC_IP>`) → WireGuard/NAT → Worker nodes (`10.10.0.0/24`) | [ARCHITECTURE.md](./ARCHITECTURE.md) |
| **Chế độ Benchmark** | `./scripts/benchmark.sh --stress --strict` (`nofile=4096`, `max safe concurrency=400`, Direct VIP `/ready` & `/healthz` giới hạn `<= c=100`) | [benchmark.sh](../scripts/benchmark.sh) |

---

## 3. Baseline Latency & Cân bằng tải

### 3.1. Độ trễ `curl` qua Cloudflare (5 mẫu / endpoint)

| Endpoint | Thành công | DNS (ms) | TCP (ms) | TLS (ms) | TTFB (ms) | Total min–max (ms) | Total avg (ms) |
| --- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| `/healthz` | `5/5` | `1.2` | `31.8` | `74.6` | `187.1` | `163.6 – 205.8` | `187.1` |
| `/ready` | `5/5` | `1.2` | `37.3` | `81.4` | `199.1` | `185.0 – 219.7` | `199.1` |
| `/` (Full SSR) | `5/5` | `1.1` | `36.2` | `79.8` | `131.3` | `243.3 – 274.7` | `259.0` |

### 3.2. Phân bổ cân bằng tải & Độ trễ nội bộ Redis (`80` requests @ `c=16`)

| Pod xử lý | Node | Pod IP | Tỷ lệ phân bổ | Redis internal latency |
| --- | --- | --- | :---: | :---: |
| `web-deployment-78cc9b69bb-j52sd` | `worker-01` | `10.42.1.104` | `40 / 80` (`50.0%`) | `2.62 ms` |
| `web-deployment-78cc9b69bb-kwgn6` | `worker-02` | `10.42.2.224` | `40 / 80` (`50.0%`) | `1.65 ms` |

- Lưu lượng được phân chia cân bằng tuyệt đối `50.0% / 50.0%` giữa 2 Worker nodes.
- Độ trễ truy vấn Redis từ `kwgn6` (`1.65 ms`, cùng node `worker-02` với `redis-0`) thấp hơn khoảng `0.97 ms` so với `j52sd` (`2.62 ms`, đi qua tunnel Cilium từ `worker-01` sang `worker-02`), cho thấy kết nối persistent pool hoạt động ổn định và không gây nghẽn chéo node.

---

## 4. Kết quả Load Test & Soak Test (`hey`)

Toàn bộ **11 lượt chạy** (`138,585` requests) đều đạt **0 Non-200** và **0 Errors**:

| Đường truyền / Loại test | Endpoint | Concurrency | Thời lượng | Total `200 OK` | Throughput (RPS) | Avg (ms) | p50 (ms) | p95 (ms) | p99 (ms) | Non-200 / Err |
| --- | --- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **Cloudflare** | `/ready` | `c=20` | `20s` | `3,664` | `182.3` | `109.4` | `104.5` | `149.2` | `237.1` | `0 / 0` |
| **Cloudflare** | `/healthz` | `c=20` | `20s` | `3,743` | `186.2` | `107.1` | `102.3` | `131.8` | `219.5` | `0 / 0` |
| **Cloudflare** | `/` | `c=15` | `10s` | `838` | `82.8` | `180.4` | `162.2` | `353.6` | `741.0` | `0 / 0` |
| **Direct VIP** | `/ready` | `c=50` | `30s` | `21,572` | `717.1` | `69.7` | `61.0` | `112.9` | `170.5` | `0 / 0` |
| **Direct VIP** | `/ready` | `c=100` | `30s` | `39,170` | **`1,302.9`** | `76.7` | `63.2` | `140.3` | `197.3` | `0 / 0` |
| **Direct VIP** | `/healthz` | `c=50` | `30s` | `21,189` | `702.3` | `70.9` | `60.8` | `122.6` | `204.7` | `0 / 0` |
| **Direct VIP** | `/healthz` | `c=100` | `30s` | `31,254` | **`1,039.4`** | `96.1` | `75.2` | `201.9` | `375.0` | `0 / 0` |
| **Direct VIP** | `/` | `c=50` | `15s` | `2,450` | `162.3` | `307.3` | `286.3` | `612.7` | `853.4` | `0 / 0` |
| **Direct VIP** | `/` | `c=100` | `15s` | `2,555` | **`168.9`** | `590.5` | `549.2` | `1,223.1` | `1,478.8` | `0 / 0` |
| **Direct VIP** | `/` | `c=150` | `15s` | `2,498` | `162.8` | `909.9` | `810.5` | `1,672.7` | `2,133.3` | `0 / 0` |
| **Direct VIP (Soak)** | `/` | `c=60` | `60s` | `9,652` | `160.3` | `374.1` | `327.1` | `802.4` | `1,111.2` | `0 / 0` |

### Điểm nhấn hiệu năng chính

1. **Ingress & App lightweight path (`/ready`, `/healthz`) thông suốt ở ngưỡng cao:**
   - Qua Direct VIP tại `c=100`, cụm xử lý **`1,302.9 RPS`** cho `/ready` (HTTP + Redis `PING`) với `p95 = 140.3 ms`, và **`1,039.4 RPS`** cho `/healthz` với `p95 = 201.9 ms`.
   - Việc giới hạn mức concurrency cho Direct VIP `/ready` và `/healthz` tối đa `c=100` giúp tránh tràn kết nối TCP phía client/VPS và đạt trạng thái **100% `200 OK`**, không có lỗi timeout hay connection reset.
2. **Full SSR (`/`) đạt điểm bão hòa ổn định ở `~160–169 RPS`:**
   - Khi tăng tải từ `c=50` (`162.3 RPS`) lên `c=100` (`168.9 RPS`) và `c=150` (`162.8 RPS`), thông lượng giữ ổn định quanh `160–169 RPS` trong khi độ trễ tăng tuyến tính theo hàng đợi request (`p50`: `286.3 ms` → `549.2 ms` → `810.5 ms`).
3. **Soak Test 60 giây (`c=60` trên `/`):**
   - Hoàn thành `9,652` lượt render Full SSR liên tục ở `160.3 RPS` với `0` lỗi, xác nhận bộ nhớ ứng dụng ổn định (không rò rỉ memory).

---

## 5. Telemetry tài nguyên & Sức khỏe cụm

### 5.1. Số liệu Prometheus (`rate` 1 phút & Working Set RAM)

| Pha đo | `web` (`j52sd` / `kwgn6`) CPU \| Throttled \| RAM | `redis-0` CPU \| Throttled \| RAM | `traefik` (2 Pods) CPU \| Throttled \| RAM | `cilium-agent` (3 Pods) CPU \| Throttled \| RAM |
| --- | --- | --- | --- | --- |
| **1. Sau sweep Direct `/ready`** | `706m` (`26.1%`, `84 MiB`) / `741m` (`32.9%`, `82 MiB`) | `48m` (`1.5%`, `5 MiB`) | `287m` (`0%`, `111 MiB`) / `251m` (`0%`, `75 MiB`) | `228m` (`1.9%`, `147 MiB`), `41m` (`0%`, `156 MiB`), `48m` (`0%`, `301 MiB`) |
| **2. Sau sweep Direct `/`** | `477m` (`54.7%`, `95 MiB`) / `755m` (`88.4%`, `99 MiB`) | `22m` (`2%`, `6 MiB`) | `93m` (`0%`, `112 MiB`) / `72m` (`0%`, `73 MiB`) | `163m` (`1.3%`, `148 MiB`), `51m` (`0%`, `159 MiB`), `53m` (`0.5%`, `315 MiB`) |
| **3. Sau Soak 60s (`/` `c=60`)** | `870m` (`49.9%`, `101 MiB`) / `782m` (`87%`, `102 MiB`) | `20m` (`0.5%`, `5 MiB`) | `125m` (`0%`, `106 MiB`) / `103m` (`0%`, `66 MiB`) | `244m` (`1.6%`, `146 MiB`), `35m` (`0%`, `151 MiB`), `45m` (`0%`, `307 MiB`) |

- Trong suốt 60 giây Soak test (`t=+15s`, `+30s`, `+45s`, `+60s`), mức RAM quan sát trực tiếp qua `kubectl top` của các Pod `web` đi ngang ở vùng **`99–102 MiB`** (rất xa ngưỡng limit `320Mi`).

### 5.2. Tài nguyên các Node (`kubectl top nodes`: Trước → Sau benchmark)

| Node | Trước benchmark (CPU / Memory) | Sau benchmark (CPU / Memory) |
| --- | :---: | :---: |
| `server-01` | `302m (10%) / 3173Mi (54%)` | `696m (23%) / 3224Mi (55%)` |
| `worker-01` | `557m (9%) / 3971Mi (51%)` | `1367m (22%) / 4043Mi (52%)` |
| `worker-02` | `421m (7%) / 2296Mi (31%)` | `1499m (24%) / 2384Mi (33%)` |

### 5.3. Hậu kiểm toàn cụm (`scripts/check.sh`)

- **Thời điểm kết thúc:** `2026-11-30 11:59:43 +07`
- **Nodes Ready:** `3/3` (`100%`)
- **Healthy Pods:** `54/54` Ready/Succeeded (`100%`)
- **PVCs Bound:** `4/4` (`100%`)
- **Ready Workloads:** `34/34` Available (`100%`)
- **APIServices Ready:** `43/43` Available (`100%`)
- **Problem Pods / OOMKilled Containers:** `0 / 0`
- **Pod Restarts Delta (`app-prod`):** `0` (`before=0`, `after=0`)
- **Post-Check HTTP:** `https://nt548.helios.id.vn/ready` → `200`, `/` → `200`
- **Verdict từ `check.sh`:** `[VERDICT] Cluster check passed: 0 critical issues detected.`

### 5.4. Ảnh chụp vận hành dài hạn sau tinh chỉnh (`2026-12-04 08:36 +07`)

Sau đợt tinh chỉnh ngày `2026-12-03` (giảm `csi-resizer` và `csi-snapshotter` từ `2 -> 1`, chuyển mềm `argocd-application-controller-0` sang `worker-02`), cụm chạy liên tục 21 giờ với `52/52` Pods Ready, **`0` Warning events**, **`0` OOMKilled** và **`+0` restarts**:

| Node | CPU Req / Lim | MEM Req / Lim | Live CPU | Live Memory | Pods |
| --- | :---: | :---: | :---: | :---: | :---: |
| `server-01` (`3c / 5.7Gi`) | `800m (27%)` / `1300m (43%)` | `452Mi (8%)` / `1344Mi (23%)` | `404m (13%)` | `3442Mi (59%)` | `7/110 (6%)` |
| `worker-01` (`6c / 7.5Gi`) | `1640m (27%)` / `7100m (118%)` | `2138Mi (28%)` / `7018Mi (91%)` | `591m (10%)` | `3668Mi (48%)` | `22/110 (20%)` |
| `worker-02` (`6c / 7Gi`) | `1715m (29%)` / `6950m (116%)` | `1646Mi (23%)` / `5898Mi (82%)` | `439m (7%)` | `2523Mi (35%)` | `23/110 (20%)` |

---

## 6. Nhận định nút cổ chai & Hướng dẫn tái lập

### 6.1. Phân tích nút cổ chai (Bottleneck)

1. **Nút cổ chai duy nhất ở Full SSR (`/`) là CPU của 2 Pod Node.js (`web-deployment`):**
   - Ở pha Full SSR, mức CPU CFS throttled của 2 Pod `web` đạt `49.9% – 88.4%` với lượng sử dụng lên tới `782m – 870m` trên giới hạn `1000m`, ghìm thông lượng thực tế ở `~160–169 RPS`.
2. **Traefik, Redis và Cilium đều rất dư tải:**
   - **Traefik (`1000m`, buffering log `100`)**: mức CPU cao nhất đạt `287m` + `251m` ở ngưỡng `1,302.9 RPS` (`/ready`), **0% throttled**, còn >70% dự phòng CPU.
   - **Redis (`redis-0`)**: tối đa `48m` CPU và `5–6 MiB` RAM nhờ persistent TCP pool.
   - **Cilium (`cilium-agent`)**: tối đa `244m` CPU (`<= 1.9%` throttled), vận hành trơn tru ngay cả ở mức >1,300 RPS.

### 6.2. Hướng dẫn chạy lại benchmark

Để tái lập đầy đủ kịch bản kiểm thử chuẩn (báo cáo chi tiết tự động xuất cùng thư mục `scripts/` với prefix `benchmark-report-*.md` và `benchmark-raw-*.log`):

```bash
# Chế độ mặc định (standard, an toàn & nhanh)
./scripts/benchmark.sh

# Chế độ stress test đầy đủ + strict fail nếu có bất kỳ non-200 / error / restart delta > 0
./scripts/benchmark.sh --stress --strict
```

Xem thêm chi tiết vận hành cụm tại [RUNBOOK.md](./RUNBOOK.md), báo cáo tổng thể tại [REPORT.md](./REPORT.md), nhật ký thay đổi tại [LOG.md](./LOG.md) và tổng quan repo tại [README.md](../README.md).
