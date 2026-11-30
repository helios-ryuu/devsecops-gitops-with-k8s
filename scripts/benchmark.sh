#!/usr/bin/env bash
# ==============================================================================
# Comprehensive Kubernetes Hybrid Service Benchmark & Telemetry Suite
# Benchmarks Cloudflare Edge & Direct LoadBalancer VIP paths via curl + hey,
# tracks real-time HPA / Pod resource utilization, queries Prometheus metrics,
# and writes both a Markdown report and a raw log alongside this script.
# ==============================================================================

set -uo pipefail

if ((BASH_VERSINFO[0] < 4)); then
    echo "Error: Bash 4.0+ is required (found ${BASH_VERSION:-unknown})." >&2
    exit 1
fi

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
SCRIPT_NAME=$(basename "${BASH_SOURCE[0]}")

# ======================== COLORS ========================
GREEN=$'\033[0;32m'
RED=$'\033[0;31m'
YELLOW=$'\033[1;33m'
CYAN=$'\033[0;36m'
BOLD=$'\033[1m'
DIM=$'\033[2m'
NC=$'\033[0m'

disable_colors() {
    GREEN=''; RED=''; YELLOW=''; CYAN=''; BOLD=''; DIM=''; NC=''
}

# ======================== DEFAULTS ========================
MODE="full"
TARGET_HOST="nt548.helios.id.vn"
TARGET_VIP=""
NAMESPACE="app-prod"
DEPLOYMENT_NAME="web-deployment"
INGRESS_SVC="traefik/traefik"
PROM_OVERRIDE=""
SOAK_SECS=""
SKIP_SSR=0
REDACT_IP=0
OUT_DIR="$SCRIPT_DIR"
STRICT=0
NO_COLOR=0
RUN_CF=1
RUN_VIP=1

# Runtime state
HEY_BIN=""
KUBECTL_OK=0
PROM_PROXY=""
METRICS_API_OK=0
CUR_NOFILE=1024
MAX_SAFE_CONC=100
RESTARTS_BEFORE=0
RESTARTS_AFTER=0
NEW_RESTARTS=0

TOTAL_200=0
TOTAL_NON200=0
TOTAL_ERRORS=0
PEAK_CF_READY="0.0"
PEAK_CF_HEALTHZ="0.0"
PEAK_CF_SSR="0.0"
PEAK_VIP_READY="0.0"
PEAK_VIP_READY_INFO="-"
PEAK_VIP_HEALTHZ="0.0"
PEAK_VIP_HEALTHZ_INFO="-"
PEAK_VIP_SSR="0.0"
PEAK_VIP_SSR_INFO="-"

TMP_WORK_DIR=""
PROM_MD_FILE=""
RAW_LOG=""
REPORT_MD=""
VIP_DISPLAY=""

# ======================== HELP ========================
usage() {
    cat <<EOF
Usage:
  ./${SCRIPT_NAME} [mode] [options]

Modes (mutually exclusive; default: --full):
  --full                 Full benchmark: Baseline + LB + Cloudflare + Direct VIP + Telemetry
  --quick                Fast smoke benchmark (~1m): reduced samples and shorter durations
  --stress               Heavy sustained benchmark (Direct VIP /ready,/healthz capped <=c=100; / soak)
  --cf-only              Run only public Cloudflare Edge tests (skip Direct VIP & cluster writes)
  --vip-only             Run only Direct LoadBalancer VIP tests (skip Cloudflare load tests)

Options:
  --host <domain>        Target public hostname (default: ${TARGET_HOST})
  --vip <ip>             Target LoadBalancer VIP (default: auto-detect from --ingress-svc or \$VPS_PUBLIC_IP)
  -n, --namespace <ns>   Application namespace (default: ${NAMESPACE})
  --deployment <name>    Target Deployment name (default: ${DEPLOYMENT_NAME})
  --ingress-svc <ns/svc> Ingress LoadBalancer service (default: ${INGRESS_SVC})
  --prometheus <ns/svc:port>  Override Prometheus service endpoint for telemetry
  --soak <sec>           Sustained / soak duration in seconds (default: 0 for full/quick, 60 for stress)
  --no-ssr               Skip / (Full SSR) load tests so Redis visit counter is untouched
  --redact-ip            Mask VIP as <VPS_PUBLIC_IP> inside Markdown report
  --out-dir <dir>        Output directory for report & raw log (default: ${SCRIPT_DIR})
  --strict               Exit with code 2 if any HTTP error/non-200 or new Pod restart occurs
  --no-color             Disable ANSI color output (auto-disabled when piped)
  -h, --help             Show this help message

Outputs (created in --out-dir, default same folder as ${SCRIPT_NAME}):
  benchmark-report-<YYYYMMDD-HHMMSS>.md   Structured Markdown report + tables + verdict
  benchmark-raw-<YYYYMMDD-HHMMSS>.log     Full clean console transcript
  benchmark-report-latest.md              Symlink to latest Markdown report
  benchmark-raw-latest.log                Symlink to latest raw log

Examples:
  ./${SCRIPT_NAME}
  ./${SCRIPT_NAME} --quick
  ./${SCRIPT_NAME} --stress --soak 75
  ./${SCRIPT_NAME} --no-ssr --redact-ip --strict
EOF
}

# ======================== PARSE ARGS ========================
parse_args() {
    while (($# > 0)); do
        case "$1" in
            --full)     MODE="full"; RUN_CF=1; RUN_VIP=1; shift ;;
            --quick)    MODE="quick"; RUN_CF=1; RUN_VIP=1; shift ;;
            --stress)   MODE="stress"; RUN_CF=1; RUN_VIP=1; shift ;;
            --cf-only)  MODE="cf-only"; RUN_CF=1; RUN_VIP=0; shift ;;
            --vip-only) MODE="vip-only"; RUN_CF=0; RUN_VIP=1; shift ;;
            --host)
                [[ $# -lt 2 ]] && { echo "Error: --host requires a value" >&2; exit 1; }
                TARGET_HOST="$2"; shift 2 ;;
            --vip)
                [[ $# -lt 2 ]] && { echo "Error: --vip requires a value" >&2; exit 1; }
                TARGET_VIP="$2"; shift 2 ;;
            -n|--namespace)
                [[ $# -lt 2 ]] && { echo "Error: $1 requires a value" >&2; exit 1; }
                NAMESPACE="$2"; shift 2 ;;
            --deployment)
                [[ $# -lt 2 ]] && { echo "Error: --deployment requires a value" >&2; exit 1; }
                DEPLOYMENT_NAME="$2"; shift 2 ;;
            --ingress-svc)
                [[ $# -lt 2 ]] && { echo "Error: --ingress-svc requires a value" >&2; exit 1; }
                INGRESS_SVC="$2"; shift 2 ;;
            --prometheus)
                [[ $# -lt 2 ]] && { echo "Error: --prometheus requires a value" >&2; exit 1; }
                PROM_OVERRIDE="$2"; shift 2 ;;
            --soak)
                [[ $# -lt 2 ]] && { echo "Error: --soak requires a value" >&2; exit 1; }
                SOAK_SECS="$2"; shift 2 ;;
            --no-ssr)    SKIP_SSR=1; shift ;;
            --redact-ip) REDACT_IP=1; shift ;;
            --out-dir)
                [[ $# -lt 2 ]] && { echo "Error: --out-dir requires a value" >&2; exit 1; }
                OUT_DIR="$2"; shift 2 ;;
            --strict)    STRICT=1; shift ;;
            --no-color)  NO_COLOR=1; shift ;;
            -h|--help)   usage; exit 0 ;;
            *)
                echo "Error: Unknown option '$1'. Run './${SCRIPT_NAME} --help'." >&2
                exit 1 ;;
        esac
    done

    if [[ -z "$SOAK_SECS" ]]; then
        if [[ "$MODE" == "stress" ]]; then
            SOAK_SECS=60
        else
            SOAK_SECS=0
        fi
    fi

    if ! [[ "$SOAK_SECS" =~ ^[0-9]+$ ]]; then
        echo "Error: --soak must be a non-negative integer (got '$SOAK_SECS')." >&2
        exit 1
    fi
}

# ======================== UTILITIES ========================
md_append() {
    printf '%s\n' "$@" >> "$REPORT_MD"
}

section_banner() {
    local title="$1"
    printf '\n%s=== %s ===%s\n' "${BOLD}${CYAN}" "$title" "${NC}"
}

resolve_hey() {
    if command -v hey >/dev/null 2>&1; then
        HEY_BIN=$(command -v hey)
    elif [[ -x "${HOME:-}/go/bin/hey" ]]; then
        HEY_BIN="${HOME}/go/bin/hey"
    else
        echo "Error: 'hey' load-test binary not found in PATH or \$HOME/go/bin." >&2
        echo "Install it via: go install github.com/rakyll/hey@latest" >&2
        exit 1
    fi
}

require_tools() {
    local missing=()
    local t
    for t in curl jq awk; do
        command -v "$t" >/dev/null 2>&1 || missing+=("$t")
    done
    if ((${#missing[@]} > 0)); then
        echo "Error: missing required tool(s): ${missing[*]}" >&2
        exit 1
    fi
    resolve_hey
}

setup_nofile_cap() {
    ulimit -n 4096 2>/dev/null || true
    CUR_NOFILE=$(ulimit -n 2>/dev/null || echo 1024)
    if [[ "$CUR_NOFILE" == "unlimited" ]]; then
        MAX_SAFE_CONC=500
    elif [[ "$CUR_NOFILE" =~ ^[0-9]+$ ]]; then
        # Leave ample headroom for TLS sockets, stdout/pipes, and TIME_WAIT
        if ((CUR_NOFILE <= 1024)); then
            MAX_SAFE_CONC=100
        else
            MAX_SAFE_CONC=$((CUR_NOFILE / 4))
            ((MAX_SAFE_CONC < 50)) && MAX_SAFE_CONC=50
            ((MAX_SAFE_CONC > 400)) && MAX_SAFE_CONC=400
        fi
    else
        MAX_SAFE_CONC=100
    fi
}

cap_concurrency() {
    local req="$1"
    if ((req > MAX_SAFE_CONC)); then
        echo "$MAX_SAFE_CONC"
    else
        echo "$req"
    fi
}

discover_cluster_context() {
    KUBECTL_OK=0
    METRICS_API_OK=0
    PROM_PROXY=""

    if ! command -v kubectl >/dev/null 2>&1; then
        return
    fi
    if ! kubectl --request-timeout=8s cluster-info >/dev/null 2>&1; then
        return
    fi
    KUBECTL_OK=1

    # Auto-detect VIP from ingress LoadBalancer Service if not explicitly set
    if [[ -z "$TARGET_VIP" ]]; then
        local ing_ns="${INGRESS_SVC%%/*}"
        local ing_name="${INGRESS_SVC##*/}"
        local svc_ip=""
        svc_ip=$(kubectl get svc -n "$ing_ns" "$ing_name" -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)
        if [[ -z "$svc_ip" ]]; then
            svc_ip=$(kubectl get svc -n "$ing_ns" "$ing_name" -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)
        fi
        if [[ -n "$svc_ip" ]]; then
            TARGET_VIP="$svc_ip"
        fi
    fi

    # Detect metrics-server availability
    if kubectl top nodes --no-headers >/dev/null 2>&1; then
        METRICS_API_OK=1
    fi

    # Discover Prometheus proxy endpoint
    if [[ -n "$PROM_OVERRIDE" ]]; then
        local p_ns="${PROM_OVERRIDE%%/*}"
        local p_rest="${PROM_OVERRIDE#*/}"
        PROM_PROXY="/api/v1/namespaces/${p_ns}/services/${p_rest}/proxy"
    else
        local prom_match=""
        prom_match=$(kubectl get svc -A -o json 2>/dev/null | jq -r '
            .items[]
            | select(
                (.metadata.labels["app.kubernetes.io/name"]? == "prometheus")
                or (.metadata.name | test("kube-prometheus-prometheus$|prometheus-operated$|^prometheus-server$"))
              )
            | select((.spec.ports // []) | any(.port == 9090))
            | "\(.metadata.namespace)/\(.metadata.name):9090"
        ' 2>/dev/null | head -n 1 || true)
        if [[ -n "$prom_match" ]]; then
            local p_ns="${prom_match%%/*}"
            local p_rest="${prom_match#*/}"
            PROM_PROXY="/api/v1/namespaces/${p_ns}/services/${p_rest}/proxy"
        fi
    fi
}

count_ns_restarts() {
    local ing_ns="${INGRESS_SVC%%/*}"
    if ((KUBECTL_OK == 0)); then
        echo "0"
        return
    fi
    kubectl get pods -A -o json 2>/dev/null | jq -r --arg ns1 "$NAMESPACE" --arg ns2 "$ing_ns" '
        [ .items[]
          | select(.metadata.namespace == $ns1 or .metadata.namespace == $ns2)
          | (.status.containerStatuses // [])[]
          | (.restartCount // 0)
        ] | add // 0
    ' 2>/dev/null || echo "0"
}

# Parses raw `hey` stdout from file ($1) into:
# total_secs|ok_200|non_200|errors|effective_rps|avg_ms|p50_ms|p95_ms|p99_ms
parse_hey_result() {
    local file="$1"
    awk '
        function to_ms(val) {
            if (val == "" || val == "NaN") return "-"
            return sprintf("%.1f", (val + 0) * 1000)
        }
        BEGIN {
            total = "0"; avg = ""; rps = ""; p50 = ""; p95 = ""; p99 = ""
            ok200 = 0; non200 = 0; errs = 0
            in_status = 0; in_err = 0
        }
        /^Summary:/ { in_status = 0; in_err = 0; next }
        /^[[:space:]]*Total:[[:space:]]+/ { total = $2; next }
        /^[[:space:]]*Average:[[:space:]]+/ { avg = $2; next }
        /^[[:space:]]*Requests\/sec:[[:space:]]+/ { rps = $2; next }
        /^[[:space:]]*50%+[[:space:]]+in[[:space:]]+/ {
            for (i = 1; i <= NF; i++) if ($i == "in" && (i + 1) <= NF) { p50 = $(i + 1); break }
            next
        }
        /^[[:space:]]*95%+[[:space:]]+in[[:space:]]+/ {
            for (i = 1; i <= NF; i++) if ($i == "in" && (i + 1) <= NF) { p95 = $(i + 1); break }
            next
        }
        /^[[:space:]]*99%+[[:space:]]+in[[:space:]]+/ {
            for (i = 1; i <= NF; i++) if ($i == "in" && (i + 1) <= NF) { p99 = $(i + 1); break }
            next
        }
        /^Status code distribution:/ { in_status = 1; in_err = 0; next }
        /^Error distribution:/ { in_err = 1; in_status = 0; next }
        /^$/ { in_status = 0; in_err = 0; next }
        in_status && /^[[:space:]]*\[[0-9]+\][[:space:]]+[0-9]+/ {
            code = $1; gsub(/[\[\]]/, "", code)
            cnt = $2 + 0
            if (code == "200") ok200 += cnt
            else non200 += cnt
            next
        }
        in_err && /^[[:space:]]*\[[0-9]+\]/ {
            cnt = $1; gsub(/[\[\]]/, "", cnt)
            errs += (cnt + 0)
            next
        }
        END {
            if (errs == 0 && non200 == 0 && rps != "" && rps != "NaN") {
                eff = sprintf("%.1f", rps + 0)
            } else if ((total + 0) > 0) {
                eff = sprintf("%.1f", ok200 / (total + 0))
            } else {
                eff = "0.0"
            }
            printf "%s|%d|%d|%d|%s|%s|%s|%s|%s\n",
                total, ok200, non200, errs, eff, to_ms(avg), to_ms(p50), to_ms(p95), to_ms(p99)
        }
    ' "$file"
}

is_gt_float() {
    awk -v a="$1" -v b="$2" 'BEGIN { exit !((a + 0) > (b + 0)) }'
}

# ======================== PHASES ========================
phase0_precheck() {
    section_banner "PHASE 0 — Pre-Check & Warm-up"

    md_append "# NT548 Kubernetes Hybrid Benchmark Report" ""
    md_append "- **Timestamp:** \`$(date '+%Y-%m-%d %H:%M:%S %z')\`"
    md_append "- **Mode:** \`${MODE}\` (nofile=\`${CUR_NOFILE}\`, max safe concurrency=\`${MAX_SAFE_CONC}\`)"
    md_append "- **Target Host:** \`https://${TARGET_HOST}\`"
    md_append "- **Direct VIP:** \`${VIP_DISPLAY}\`"

    if ((KUBECTL_OK == 1)); then
        local ctx ver
        ctx=$(kubectl config current-context 2>/dev/null || echo "unknown")
        ver=$(kubectl version -o json 2>/dev/null | jq -r '.serverVersion.gitVersion // "unknown"' 2>/dev/null || echo "unknown")
        printf "Cluster: %s (%s) | Namespace: %s | Ingress: %s\n" "$ctx" "$ver" "$NAMESPACE" "$INGRESS_SVC"
        md_append "- **Cluster:** \`${ctx}\` (\`${ver}\`) | **Namespace:** \`${NAMESPACE}\`"
    else
        printf "%sCluster unreachable or kubectl unavailable — cluster/VIP auto-discovery disabled.%s\n" "$YELLOW" "$NC"
        md_append "- **Cluster:** unavailable (external HTTP mode only)"
    fi
    md_append ""

    if ((KUBECTL_OK == 1)); then
        local ing_ns="${INGRESS_SVC%%/*}"
        printf "\n-- Pods in %s & %s --\n" "$NAMESPACE" "$ing_ns"
        kubectl get pods -n "$NAMESPACE" -o wide
        kubectl get pods -n "$ing_ns" -o wide
        if kubectl get hpa -n "$NAMESPACE" --no-headers >/dev/null 2>&1; then
            local hpa_out
            hpa_out=$(kubectl get hpa -n "$NAMESPACE" --no-headers 2>/dev/null || true)
            if [[ -n "$hpa_out" ]]; then
                printf "\n-- HPA in %s --\n%s\n" "$NAMESPACE" "$hpa_out"
            fi
        fi
        if ((METRICS_API_OK == 1)); then
            printf "\n-- Live Node Utilization (Before) --\n"
            kubectl top nodes
        fi
    fi

    printf "\nWarming up %s/ready (20 requests)... " "https://${TARGET_HOST}"
    seq 1 20 | xargs -P 8 -I{} curl -sS --max-time 8 -o /dev/null "https://${TARGET_HOST}/ready" || true
    printf "%sdone.%s\n" "$GREEN" "$NC"
}

phase1_baseline_curl() {
    section_banner "PHASE 1 — Single-Request Latency Breakdown (curl -> Cloudflare)"

    local samples=5
    [[ "$MODE" == "quick" ]] && samples=3

    local endpoints=("/healthz" "/ready")
    ((SKIP_SSR == 0)) && endpoints+=("/")

    md_append "## 1. Baseline Single-Request Latency (via Cloudflare, ${samples} samples)" ""
    md_append "| Endpoint | HTTP 200 | DNS (ms) | TCP (ms) | TLS (ms) | TTFB (ms) | Total min–max (ms) | Total avg (ms) |"
    md_append "|---|---:|---:|---:|---:|---:|---:|---:|"

    local ep
    for ep in "${endpoints[@]}"; do
        local tmp_f="${TMP_WORK_DIR}/curl_$(echo "$ep" | tr '/' '_').txt"
        : > "$tmp_f"
        printf "\n  Endpoint: %s\n" "$ep"
        local i
        for ((i = 1; i <= samples; i++)); do
            local line
            line=$(curl -sS -o /dev/null --max-time 10 \
                -w "%{http_code} %{time_namelookup} %{time_connect} %{time_appconnect} %{time_starttransfer} %{time_total}" \
                "https://${TARGET_HOST}${ep}" 2>/dev/null || echo "000 0 0 0 0 0")
            printf '%s\n' "$line" >> "$tmp_f"
            awk -v idx="$i" -v l="$line" 'BEGIN {
                split(l, a, " ")
                printf "    #%d code=%s dns=%.1fms tcp=%.1fms tls=%.1fms ttfb=%.1fms total=%.1fms\n",
                    idx, a[1], a[2]*1000, a[3]*1000, a[4]*1000, a[5]*1000, a[6]*1000
            }'
        done

        local row
        row=$(awk -v ep="$ep" -v n="$samples" '
            {
                code = $1
                if (code == "200") ok++
                sdns += $2*1000; stcp += $3*1000; stls += $4*1000; sttfb += $5*1000
                t = $6*1000; stot += t
                if (NR == 1 || t < min_t) min_t = t
                if (NR == 1 || t > max_t) max_t = t
            }
            END {
                if (NR == 0) exit
                printf "| `%s` | %d/%d | %.1f | %.1f | %.1f | %.1f | %.1f – %.1f | %.1f |",
                    ep, ok+0, n, sdns/NR, stcp/NR, stls/NR, sttfb/NR, min_t, max_t, stot/NR
            }
        ' "$tmp_f")
        md_append "$row"
    done
    md_append ""
}

phase2_load_balancing() {
    section_banner "PHASE 2 — Pod Load Balancing & Internal Redis Latency (/ready)"

    local count=80 conc=16
    if [[ "$MODE" == "quick" ]]; then
        count=40; conc=8
    fi

    local lb_raw="${TMP_WORK_DIR}/lb.tsv"
    seq 1 "$count" | xargs -P "$conc" -I{} curl -sS --max-time 8 "https://${TARGET_HOST}/ready" \
        | jq -r 'select(.pod != null) | [.pod, (.latencyMs // 0 | tostring)] | @tsv' > "$lb_raw" || true

    local total_hits
    total_hits=$(wc -l < "$lb_raw" | tr -d ' ')
    printf "  Sampled %s/%d successful JSON responses (concurrency=%d):\n" "$total_hits" "$count" "$conc"

    md_append "## 2. Pod Load Balancing & Internal Redis Latency (${count} reqs @ c=${conc})" ""
    if ((total_hits > 0)); then
        md_append "| Pod | Requests | Share | Avg Redis Latency |"
        md_append "|---|---:|---:|---:|"
        awk -v tot="$total_hits" '
            { cnt[$1]++; sum[$1] += $2 }
            END {
                for (p in cnt) {
                    pct = (cnt[p] * 100.0) / tot
                    avg = sum[p] / cnt[p]
                    printf "  %-36s requests=%-3d (%5.1f%%)  avg_redis=%.2f ms\n", p, cnt[p], pct, avg > "/dev/stderr"
                    printf "| `%s` | %d / %d | %.1f%% | %.2f ms |\n", p, cnt[p], tot, pct, avg
                }
            }
        ' "$lb_raw" 2>&1 | while IFS= read -r line; do
            if [[ "$line" == \|* ]]; then
                md_append "$line"
            else
                printf '%s\n' "$line"
            fi
        done
    else
        printf "  %sNo valid /ready JSON responses parsed.%s\n" "$RED" "$NC"
        md_append "_No valid `/ready` JSON responses captured._"
    fi
    md_append ""
}

run_hey_case() {
    local route_label="$1"   # "Cloudflare" or "Direct VIP"
    local ep="$2"
    local req_conc="$3"
    local dur="$4"
    local track_group="$5"   # cf_ready|cf_healthz|cf_ssr|vip_ready|vip_healthz|vip_ssr

    local conc
    conc=$(cap_concurrency "$req_conc")
    if [[ "$route_label" == "Direct VIP" && ( "$ep" == "/ready" || "$ep" == "/healthz" ) ]] && ((conc > 100)); then
        conc=100
        printf "  %s[!] Capped concurrency %d -> 100 for Direct VIP %s (TCP socket headroom)%s\n" \
            "$YELLOW" "$req_conc" "$ep" "$NC"
    elif ((conc < req_conc)); then
        printf "  %s[!] Capped concurrency %d -> %d due to nofile=%s%s\n" \
            "$YELLOW" "$req_conc" "$conc" "$CUR_NOFILE" "$NC"
    fi

    local url host_flag=()
    if [[ "$route_label" == "Cloudflare" ]]; then
        url="https://${TARGET_HOST}${ep}"
    else
        url="https://${TARGET_VIP}${ep}"
        host_flag=(-host "$TARGET_HOST")
    fi

    printf "\n  %s[%s] %s | c=%d | duration=%ss%s\n" "$BOLD" "$route_label" "$ep" "$conc" "$dur" "$NC"

    local out_file="${TMP_WORK_DIR}/hey_${track_group}_c${conc}_${RANDOM}.txt"
    "$HEY_BIN" -z "${dur}s" -c "$conc" -t 10 "${host_flag[@]}" "$url" > "$out_file" 2>&1 || true

    local parsed
    parsed=$(parse_hey_result "$out_file")
    local total_secs ok200 non200 errs eff_rps avg_ms p50_ms p95_ms p99_ms
    IFS='|' read -r total_secs ok200 non200 errs eff_rps avg_ms p50_ms p95_ms p99_ms <<< "$parsed"

    TOTAL_200=$((TOTAL_200 + ok200))
    TOTAL_NON200=$((TOTAL_NON200 + non200))
    TOTAL_ERRORS=$((TOTAL_ERRORS + errs))

    local note="OK"
    local status_color="$GREEN"
    if ((errs > 0 || non200 > 0)); then
        note="non200=${non200}, err=${errs}"
        status_color="$YELLOW"
    fi

    printf "    %s200 OK=%s | non200=%s | err=%s | RPS=%s | avg=%sms | p50=%sms | p95=%sms | p99=%sms%s\n" \
        "$status_color" "$ok200" "$non200" "$errs" "$eff_rps" "$avg_ms" "$p50_ms" "$p95_ms" "$p99_ms" "$NC"
    if ((errs > 0)); then
        local first_err
        first_err=$(awk '/^Error distribution:/{f=1; next} f && /^[[:space:]]*\[[0-9]+\]/{gsub(/^[[:space:]]+/, ""); print; exit}' "$out_file")
        [[ -n "$first_err" ]] && printf "    %sFirst error: %s%s\n" "$DIM" "$first_err" "$NC"
    fi

    # Track peak clean (0-error, 0-non200) RPS per category
    if ((errs == 0 && non200 == 0)); then
        local info="${eff_rps} RPS (c=${conc}, p50=${p50_ms}ms, p99=${p99_ms}ms)"
        case "$track_group" in
            cf_ready)    is_gt_float "$eff_rps" "$PEAK_CF_READY" && PEAK_CF_READY="$eff_rps" ;;
            cf_healthz)  is_gt_float "$eff_rps" "$PEAK_CF_HEALTHZ" && PEAK_CF_HEALTHZ="$eff_rps" ;;
            cf_ssr)      is_gt_float "$eff_rps" "$PEAK_CF_SSR" && PEAK_CF_SSR="$eff_rps" ;;
            vip_ready)   if is_gt_float "$eff_rps" "$PEAK_VIP_READY"; then PEAK_VIP_READY="$eff_rps"; PEAK_VIP_READY_INFO="$info"; fi ;;
            vip_healthz) if is_gt_float "$eff_rps" "$PEAK_VIP_HEALTHZ"; then PEAK_VIP_HEALTHZ="$eff_rps"; PEAK_VIP_HEALTHZ_INFO="$info"; fi ;;
            vip_ssr)     if is_gt_float "$eff_rps" "$PEAK_VIP_SSR"; then PEAK_VIP_SSR="$eff_rps"; PEAK_VIP_SSR_INFO="$info"; fi ;;
        esac
    fi

    md_append "| ${route_label} | \`${ep}\` | ${conc} | ${dur}s | ${ok200} | ${non200} / ${errs} | **${eff_rps}** | ${avg_ms} ms | ${p50_ms} ms | ${p95_ms} ms | ${p99_ms} ms | ${note} |"
}

snap_prometheus() {
    local label="$1"
    if ((KUBECTL_OK == 0)) || [[ -z "$PROM_PROXY" ]]; then
        return
    fi

    local ing_ns="${INGRESS_SVC%%/*}"
    local cpu_json thr_json mem_json
    cpu_json=$(kubectl get --raw "${PROM_PROXY}/api/v1/query?query=sum%20by%20(namespace,pod,container)(rate(container_cpu_usage_seconds_total%7Bcontainer%3D~%22web%7Credis%7Ctraefik%7Ccilium-agent%22%7D%5B1m%5D))" 2>/dev/null || echo '{"data":{"result":[]}}')
    thr_json=$(kubectl get --raw "${PROM_PROXY}/api/v1/query?query=(sum%20by%20(namespace,pod,container)(rate(container_cpu_cfs_throttled_periods_total%7Bcontainer%3D~%22web%7Credis%7Ctraefik%7Ccilium-agent%22%7D%5B1m%5D))%2Fsum%20by%20(namespace,pod,container)(rate(container_cpu_cfs_periods_total%7Bcontainer%3D~%22web%7Credis%7Ctraefik%7Ccilium-agent%22%7D%5B1m%5D)))*100" 2>/dev/null || echo '{"data":{"result":[]}}')
    mem_json=$(kubectl get --raw "${PROM_PROXY}/api/v1/query?query=max%20by%20(namespace,pod,container)(container_memory_working_set_bytes%7Bcontainer%3D~%22web%7Credis%7Ctraefik%7Ccilium-agent%22%7D)%2F1048576" 2>/dev/null || echo '{"data":{"result":[]}}')

    printf "\n  -- Prometheus Telemetry (%s) --\n" "$label"
    local merged
    merged=$(jq -nr \
        --argjson c "$cpu_json" \
        --argjson t "$thr_json" \
        --argjson m "$mem_json" \
        --arg ns1 "$NAMESPACE" \
        --arg ns2 "$ing_ns" '
        (reduce ($c.data.result // [])[] as $x ({}; .["\($x.metric.namespace)/\($x.metric.pod)|\($x.metric.container)"] = (($x.value[1]|tonumber)*1000|round))) as $cpu
        | (reduce ($t.data.result // [])[] as $x ({}; .["\($x.metric.namespace)/\($x.metric.pod)|\($x.metric.container)"] = ((($x.value[1]|tonumber)*10|round)/10))) as $thr
        | (reduce ($m.data.result // [])[] as $x ({}; .["\($x.metric.namespace)/\($x.metric.pod)|\($x.metric.container)"] = (($x.value[1]|tonumber)|round))) as $mem
        | (($cpu | keys) + ($mem | keys) | unique | sort)[]
        | select(startswith("\($ns1)/") or startswith("\($ns2)/") or startswith("kube-system/"))
        | . as $k
        | ($k | split("|")) as $parts
        | "\($parts[0])|\($parts[1])|\($cpu[$k] // 0)|\($thr[$k] // 0)|\($mem[$k] // 0)"
    ' 2>/dev/null || true)

    if [[ -z "$merged" ]]; then
        printf "  (No Prometheus container metrics matched.)\n"
        return
    fi

    {
        printf '### Telemetry Snapshot: %s\n\n' "$label"
        printf '| Pod | Container | CPU (1m) | Throttled (1m) | RAM Working Set |\n'
        printf '|---|---|---:|---:|---:|\n'
    } >> "$PROM_MD_FILE"
    while IFS='|' read -r pod ctr cpu_m thr_pct mem_mib; do
        printf "    %-52s %-14s CPU=%4sm  Throttled=%5s%%  RAM=%4s MiB\n" "$pod" "($ctr)" "$cpu_m" "$thr_pct" "$mem_mib"
        printf '| `%s` | `%s` | %sm | %s%% | %s MiB |\n' "$pod" "$ctr" "$cpu_m" "$thr_pct" "$mem_mib" >> "$PROM_MD_FILE"
    done <<< "$merged"
    printf '\n' >> "$PROM_MD_FILE"
}

phase3_cloudflare_load() {
    if ((RUN_CF == 0)); then
        return
    fi
    section_banner "PHASE 3 — End-to-End Load Test via Cloudflare (https://${TARGET_HOST})"

    md_append "## 3. Load Test Results (\`hey\`)" ""
    md_append "| Route | Endpoint | Concurrency | Duration | 200 OK | Non-200 / Err | Effective RPS | Avg | p50 | p95 | p99 | Status |"
    md_append "|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|"

    if [[ "$MODE" == "quick" ]]; then
        run_hey_case "Cloudflare" "/ready" 15 10 "cf_ready"
        run_hey_case "Cloudflare" "/healthz" 15 10 "cf_healthz"
        ((SKIP_SSR == 0)) && run_hey_case "Cloudflare" "/" 10 8 "cf_ssr"
    else
        run_hey_case "Cloudflare" "/ready" 20 20 "cf_ready"
        run_hey_case "Cloudflare" "/healthz" 20 20 "cf_healthz"
        ((SKIP_SSR == 0)) && run_hey_case "Cloudflare" "/" 15 10 "cf_ssr"
    fi
}

phase4_vip_load() {
    if ((RUN_VIP == 0)); then
        return
    fi
    if [[ -z "$TARGET_VIP" ]]; then
        printf "\n%sSkipping Direct VIP phase: VIP unknown (pass --vip <ip> or connect kubectl).%s\n" "$YELLOW" "$NC"
        return
    fi

    section_banner "PHASE 4 — Direct LoadBalancer VIP Saturation (${VIP_DISPLAY})"

    if ((RUN_CF == 0)); then
        md_append "## 3. Load Test Results (\`hey\`)" ""
        md_append "| Route | Endpoint | Concurrency | Duration | 200 OK | Non-200 / Err | Effective RPS | Avg | p50 | p95 | p99 | Status |"
        md_append "|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|"
    fi

    if [[ "$MODE" == "quick" ]]; then
        run_hey_case "Direct VIP" "/ready" 50 10 "vip_ready"
        sleep 2
        run_hey_case "Direct VIP" "/healthz" 50 10 "vip_healthz"
        if ((SKIP_SSR == 0)); then
            sleep 2
            run_hey_case "Direct VIP" "/" 50 10 "vip_ssr"
        fi
    else
        local fast_dur=20
        local ready_concs=(20 50 100)
        local healthz_concs=(50 100)
        local ssr_concs=(25 50 100)
        if [[ "$MODE" == "stress" ]]; then
            fast_dur=30
            ready_concs=(50 100)
            healthz_concs=(50 100)
            ssr_concs=(50 100 150)
        fi

        local c
        for c in "${ready_concs[@]}"; do
            run_hey_case "Direct VIP" "/ready" "$c" "$fast_dur" "vip_ready"
            sleep 4
        done
        snap_prometheus "After Direct /ready sweep"

        for c in "${healthz_concs[@]}"; do
            run_hey_case "Direct VIP" "/healthz" "$c" "$fast_dur" "vip_healthz"
            sleep 4
        done

        if ((SKIP_SSR == 0)); then
            for c in "${ssr_concs[@]}"; do
                run_hey_case "Direct VIP" "/" "$c" 15 "vip_ssr"
                sleep 4
            done
            snap_prometheus "After Direct / (Full SSR) sweep"
        fi
    fi

    # Optional sustained soak test (monitors HPA & Pod CPU live)
    if ((SOAK_SECS > 0 && SKIP_SSR == 0)); then
        section_banner "PHASE 4B — Sustained / Soak Test (${SOAK_SECS}s @ c=60)"
        local soak_conc
        soak_conc=$(cap_concurrency 60)
        local soak_out="${TMP_WORK_DIR}/hey_soak.txt"
        "$HEY_BIN" -z "${SOAK_SECS}s" -c "$soak_conc" -t 10 -host "$TARGET_HOST" "https://${TARGET_VIP}/" > "$soak_out" 2>&1 &
        local hey_pid=$!

        local elapsed=0
        while kill -0 "$hey_pid" 2>/dev/null; do
            sleep 15
            elapsed=$((elapsed + 15))
            printf "\n  -- t=+%ds --\n" "$elapsed"
            if ((KUBECTL_OK == 1)); then
                kubectl get hpa -n "$NAMESPACE" --no-headers 2>/dev/null || true
                ((METRICS_API_OK == 1)) && kubectl top pods -n "$NAMESPACE" --no-headers 2>/dev/null || true
            fi
        done
        wait "$hey_pid" || true

        local parsed
        parsed=$(parse_hey_result "$soak_out")
        local total_secs ok200 non200 errs eff_rps avg_ms p50_ms p95_ms p99_ms
        IFS='|' read -r total_secs ok200 non200 errs eff_rps avg_ms p50_ms p95_ms p99_ms <<< "$parsed"
        TOTAL_200=$((TOTAL_200 + ok200))
        TOTAL_NON200=$((TOTAL_NON200 + non200))
        TOTAL_ERRORS=$((TOTAL_ERRORS + errs))
        printf "  Soak Result: 200 OK=%s | non200=%s | err=%s | RPS=%s | p50=%sms | p99=%sms\n" \
            "$ok200" "$non200" "$errs" "$eff_rps" "$p50_ms" "$p99_ms"
        md_append "| Direct VIP (Soak) | \`/\` | ${soak_conc} | ${SOAK_SECS}s | ${ok200} | ${non200} / ${errs} | **${eff_rps}** | ${avg_ms} ms | ${p50_ms} ms | ${p95_ms} ms | ${p99_ms} ms | Sustained |"
        snap_prometheus "After ${SOAK_SECS}s Soak"
    fi
    md_append ""
}

phase6_postcheck_and_verdict() {
    section_banner "PHASE 5 — Post-Benchmark Cluster Health & Executive Verdict"

    RESTARTS_AFTER=$(count_ns_restarts)
    NEW_RESTARTS=$((RESTARTS_AFTER - RESTARTS_BEFORE))
    ((NEW_RESTARTS < 0)) && NEW_RESTARTS=0

    local live_ready="N/A" live_home="N/A"
    live_ready=$(curl -sS -o /dev/null --max-time 5 -w "%{http_code}" "https://${TARGET_HOST}/ready" 2>/dev/null || echo "000")
    live_home=$(curl -sS -o /dev/null --max-time 5 -w "%{http_code}" "https://${TARGET_HOST}/" 2>/dev/null || echo "000")

    printf "  Live Endpoints: /ready -> HTTP %s | / -> HTTP %s\n" "$live_ready" "$live_home"

    if ((KUBECTL_OK == 1)); then
        if ((METRICS_API_OK == 1)); then
            printf "\n-- Live Node Utilization (After) --\n"
            kubectl top nodes
        fi
        if [[ -x "${SCRIPT_DIR}/check.sh" ]]; then
            printf "\n-- Running %s/check.sh get health,resource,workload --\n" "$SCRIPT_DIR"
            "${SCRIPT_DIR}/check.sh" get health,resource,workload --no-color || true
        fi
    fi

    local verdict="PASSED"
    local exit_code=0
    if ((TOTAL_ERRORS > 0 || TOTAL_NON200 > 0 || NEW_RESTARTS > 0)); then
        verdict="COMPLETED WITH WARNINGS"
        ((STRICT == 1)) && exit_code=2
    fi

    md_append ""
    if [[ -s "$PROM_MD_FILE" ]]; then
        md_append "## 4. Prometheus Container Telemetry" ""
        cat "$PROM_MD_FILE" >> "$REPORT_MD"
        md_append "## 5. Executive Summary & Verdict" ""
    else
        md_append "## 4. Executive Summary & Verdict" ""
    fi
    md_append "- **Verdict:** **${verdict}**"
    md_append "- **Total 200 OK Requests:** \`${TOTAL_200}\`"
    md_append "- **Non-200 Responses / Client Errors:** \`${TOTAL_NON200}\` / \`${TOTAL_ERRORS}\`"
    md_append "- **Pod Restarts Delta (\`${NAMESPACE}\` + ingress):** \`${NEW_RESTARTS}\` (before=\`${RESTARTS_BEFORE}\`, after=\`${RESTARTS_AFTER}\`)"
    md_append "- **Post-Check HTTP Status:** \`/ready\` -> HTTP \`${live_ready}\`, \`/\` -> HTTP \`${live_home}\`"
    md_append "- **Peak Clean Direct VIP RPS:**"
    md_append "  - \`/healthz\`: ${PEAK_VIP_HEALTHZ_INFO}"
    md_append "  - \`/ready\`: ${PEAK_VIP_READY_INFO}"
    if ((SKIP_SSR == 0)); then
        md_append "  - \`/\` (Full SSR): ${PEAK_VIP_SSR_INFO}"
    fi
    md_append "- **Peak Clean Cloudflare RPS:** \`/ready=${PEAK_CF_READY}\`, \`/healthz=${PEAK_CF_HEALTHZ}\`, \`/=${PEAK_CF_SSR}\`"
    md_append "- **Raw Transcript:** \`$(basename "$RAW_LOG")\`"

    printf "\n%s==================== BENCHMARK VERDICT ====================%s\n" "${BOLD}${CYAN}" "${NC}"
    printf "  Status:            %s\n" "$verdict"
    printf "  Total 200 OK:      %s\n" "$TOTAL_200"
    printf "  Non-200 / Errors:  %s / %s\n" "$TOTAL_NON200" "$TOTAL_ERRORS"
    printf "  New Pod Restarts:  %s\n" "$NEW_RESTARTS"
    printf "  Peak /ready (VIP): %s\n" "$PEAK_VIP_READY_INFO"
    printf "  Peak /healthz(VIP):%s\n" " $PEAK_VIP_HEALTHZ_INFO"
    ((SKIP_SSR == 0)) && printf "  Peak / SSR (VIP):  %s\n" "$PEAK_VIP_SSR_INFO"
    printf "  Markdown Report:   %s\n" "$REPORT_MD"
    printf "  Raw Log:           %s\n" "$RAW_LOG"
    printf "%s==========================================================%s\n" "${BOLD}${CYAN}" "${NC}"

    return "$exit_code"
}

main() {
    parse_args "$@"
    if [[ "$NO_COLOR" -eq 1 || ! -t 1 ]]; then
        disable_colors
    fi

    require_tools
    setup_nofile_cap
    discover_cluster_context

    if ((REDACT_IP == 1)) || [[ -z "$TARGET_VIP" ]]; then
        VIP_DISPLAY="<VPS_PUBLIC_IP>"
    else
        VIP_DISPLAY="$TARGET_VIP"
    fi

    mkdir -p "$OUT_DIR"
    local run_ts
    run_ts=$(date +%Y%m%d-%H%M%S)
    RAW_LOG="${OUT_DIR}/benchmark-raw-${run_ts}.log"
    REPORT_MD="${OUT_DIR}/benchmark-report-${run_ts}.md"
    TMP_WORK_DIR=$(mktemp -d)
    PROM_MD_FILE="${TMP_WORK_DIR}/prom_telemetry.md"
    : > "$PROM_MD_FILE"
    : > "$REPORT_MD"

    # Save original stdout/stderr so we can cleanly close the tee pipe on exit
    exec 3>&1 4>&2
    trap '
        exec 1>&3 2>&4 3>&- 4>&- || true
        wait 2>/dev/null || true
        rm -rf "$TMP_WORK_DIR"
    ' EXIT
    exec > >(tee >(sed -u -E 's/\x1B\[[0-9;]*[[:alpha:]]//g' > "$RAW_LOG")) 2>&1

    RESTARTS_BEFORE=$(count_ns_restarts)

    phase0_precheck
    phase1_baseline_curl
    phase2_load_balancing
    phase3_cloudflare_load
    phase4_vip_load

    local rc=0
    phase6_postcheck_and_verdict || rc=$?

    ln -sfn "$(basename "$REPORT_MD")" "${OUT_DIR}/benchmark-report-latest.md"
    ln -sfn "$(basename "$RAW_LOG")" "${OUT_DIR}/benchmark-raw-latest.log"

    exit "$rc"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
