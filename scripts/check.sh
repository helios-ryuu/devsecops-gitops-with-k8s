#!/usr/bin/env bash
# ==============================================================================
# Universal Kubernetes Cluster Inspection & Diagnostics Utility (Read-Only)
# Works with any cluster reachable via kubectl (kubeadm, k3s, EKS, GKE, AKS, kind).
# Gracefully adapts when metrics-server, Prometheus, Helm, or CRDs are absent.
# ==============================================================================

set -uo pipefail

if ((BASH_VERSINFO[0] < 4)); then
    echo "Error: Bash 4.0+ is required (found ${BASH_VERSION:-unknown})." >&2
    exit 1
fi

SCRIPT_NAME=$(basename "$0")

# ======================== COLORS & TTY ========================
GREEN=$'\033[0;32m'
RED=$'\033[0;31m'
YELLOW=$'\033[1;33m'
CYAN=$'\033[0;36m'
PURPLE=$'\033[0;35m'
ORANGE=$'\033[38;5;208m'
BRIGHT_BLUE=$'\033[1;94m'
BOLD=$'\033[1m'
DIM=$'\033[2m'
NC=$'\033[0m'

disable_colors() {
    GREEN=''; RED=''; YELLOW=''; CYAN=''; PURPLE=''
    ORANGE=''; BRIGHT_BLUE=''; BOLD=''; DIM=''; NC=''
}

# ======================== GLOBALS ========================
readonly SECTION_ORDER=(health resource event object workload network storage addon image helm secret system)
declare -A SECTION_TITLES=(
    [health]='Cluster Health & Readiness'
    [resource]='Node Allocation, Governance & Live Metrics'
    [event]='Warning Events & Container Terminations'
    [object]='Nodes & Pods Inventory'
    [workload]='Workloads, Jobs, HPA & PDB'
    [network]='Services, EndpointSlices, Ingress & Policies'
    [storage]='StorageClasses, PVs & PVCs'
    [addon]='Platform Addons (Auto-Detected CRDs)'
    [image]='Container Images & Cache Footprint'
    [helm]='Helm Releases & Repositories'
    [secret]='Secret Metadata (Keys Only)'
    [system]='Local Client Host System'
)

KUBE_CONTEXT=""
KUBE_CONFIG=""
FILTER_NS=""
EXCLUDE_SYSTEM=false
DISABLE_COLOR=false
STRICT_MODE=false
KCTL_TIMEOUT="15s"
PROM_OVERRIDE=""
SELECTED_SECTIONS=()

CRITICAL_ISSUES=0
ISSUE_LIST=()

KUBE_CONNECTION_CHECKED=false
declare -A CACHE_LOADED=()
declare -A CACHE_FILE=()
declare -A CACHE_ERR=()
API_RESOURCES_CACHE=""
TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/cluster-check.XXXXXX")
cleanup() {
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

# ======================== CLI ========================
usage() {
    cat <<EOF
Usage:
  ./${SCRIPT_NAME} get --all [options]
  ./${SCRIPT_NAME} get -A [options]
  ./${SCRIPT_NAME} get <section[,section...]> [options]
  ./${SCRIPT_NAME} explain --all | <section[,section...]>
  ./${SCRIPT_NAME} list

Sections:
  health     Node readiness/pressure, pod container readiness, OOMs, APIServices
  resource   K8s CPU/RAM requests & limits per node, missing limits, live metrics
  event      Recent Warning events & non-zero container termination reasons
  object     Node inventory & pods grouped by node (including <unscheduled>)
  workload   Deployments, StatefulSets, DaemonSets, Jobs, CronJobs, HPA, PDB
  network    Services, EndpointSlices (0-ready check), Ingresses, NetworkPolicies
  storage    StorageClasses, PVCs mounted per node (RWX-safe), non-Bound PVs
  addon      Auto-detected CRDs (ArgoCD, ESO, Longhorn, cert-manager, Kyverno, Prometheus)
  image      Per-node image inventory, cache size, digest matching & :latest check
  helm       Helm releases (respects --context/-n) & configured repositories
  secret     Secret metadata & key names only (never prints secret values)
  system     Local host CPU, memory, swap, load, and root disk (client machine)

Options:
  -n, --namespace <ns>       Filter namespaced resources to a single namespace
      --context <name>       Use a specific kubeconfig context
      --kubeconfig <path>    Path to kubeconfig file
      --exclude-system       Exclude kube-system from workload, network & secret tables
      --prometheus <ns/svc:port>  Override Prometheus service endpoint for live metrics
      --timeout <duration>   kubectl request timeout (default: 15s)
      --strict               Exit with code 2 if any critical issue is detected
      --no-color             Disable ANSI color output (auto-disabled when piped)
  -h, --help                 Show this help message

Examples:
  ./${SCRIPT_NAME} get --all
  ./${SCRIPT_NAME} get health,resource,event --strict
  ./${SCRIPT_NAME} get workload,network,storage -n app-prod
  ./${SCRIPT_NAME} explain health,resource
EOF
}

die() {
    echo -e "${RED}Error: $*${NC}" >&2
    exit 1
}

warn_msg() {
    echo -e "     ${ORANGE}[warn] $*${NC}"
}

record_issue() {
    CRITICAL_ISSUES=$((CRITICAL_ISSUES + 1))
    ISSUE_LIST+=("$1")
}

require_commands() {
    local command_name
    for command_name in "$@"; do
        command -v "$command_name" >/dev/null 2>&1 || die "Required command not found: $command_name"
    done
}

validate_sections() {
    local requested="$1"
    local item
    local -A seen=()

    [[ -n "$requested" ]] || die "A section list is required."
    IFS=',' read -r -a SELECTED_SECTIONS <<< "$requested"
    ((${#SELECTED_SECTIONS[@]} > 0)) || die "A section list is required."

    for item in "${SELECTED_SECTIONS[@]}"; do
        [[ -n "$item" ]] || die "Section lists cannot contain empty names."
        [[ -n "${SECTION_TITLES[$item]:-}" ]] || die "Unknown section: $item (run './${SCRIPT_NAME} list' to see valid sections)"
        [[ -z "${seen[$item]:-}" ]] || die "Duplicate section: $item"
        seen[$item]=1
    done
}

select_all_sections() {
    SELECTED_SECTIONS=("${SECTION_ORDER[@]}")
}

list_sections() {
    local s
    echo -e "${BRIGHT_BLUE}${BOLD}Available Sections:${NC}"
    for s in "${SECTION_ORDER[@]}"; do
        printf "  ${CYAN}%-10s${NC} %s\n" "$s" "${SECTION_TITLES[$s]}"
    done
}

# ======================== PRESENTATION & FORMATTER ========================
section_header() {
    echo -e "\n${BRIGHT_BLUE}${BOLD}=== $1 ===${NC}"
}

subsection_header() {
    echo -e "\n  ${YELLOW}>> $1${NC}"
}

empty_state() {
    echo -e "     ${CYAN}($1)${NC}"
}

format_table() {
    local indent="${1:-     }"
    awk -v indent="$indent" '
    function vislen(s,    t) {
        t = s
        gsub(/\033\[[0-9;]*m/, "", t)
        return length(t)
    }
    BEGIN { FS = "\t"; nrows = 0; maxc = 0 }
    NF > 0 {
        nrows++
        ncols[nrows] = NF
        if (NF > maxc) maxc = NF
        for (i = 1; i <= NF; i++) {
            cell[nrows, i] = $i
            l = vislen($i)
            if (l > w[i]) w[i] = l
        }
    }
    END {
        for (r = 1; r <= nrows; r++) {
            line = indent
            for (i = 1; i <= ncols[r]; i++) {
                val = cell[r, i]
                if (i < ncols[r]) {
                    pad = w[i] - vislen(val) + 2
                    if (pad < 2) pad = 2
                    line = line val sprintf("%" pad "s", "")
                } else {
                    line = line val
                }
            }
            print line
        }
    }'
}

color_for_usage_pct() {
    local pct="${1%.*}"
    [[ "$pct" =~ ^-?[0-9]+$ ]] || pct=0
    if ((pct < 60)); then printf '%s' "$GREEN"
    elif ((pct < 80)); then printf '%s' "$YELLOW"
    elif ((pct < 90)); then printf '%s' "$ORANGE"
    else printf '%s' "$RED"; fi
}

color_for_health_pct() {
    local pct="${1%.*}"
    [[ "$pct" =~ ^-?[0-9]+$ ]] || pct=0
    if ((pct >= 90)); then printf '%s' "$GREEN"
    elif ((pct >= 75)); then printf '%s' "$YELLOW"
    elif ((pct >= 60)); then printf '%s' "$ORANGE"
    else printf '%s' "$RED"; fi
}

bar_pct() {
    local pct="${1%.*}" width="${2:-22}" mode="${3:-usage}" fill empty color i
    [[ "$pct" =~ ^-?[0-9]+$ ]] || pct=0
    local disp_pct="$pct"
    ((pct < 0)) && pct=0
    ((pct > 100)) && pct=100
    fill=$((pct * width / 100))
    empty=$((width - fill))
    if [[ "$mode" == health ]]; then
        color=$(color_for_health_pct "$disp_pct")
    else
        color=$(color_for_usage_pct "$disp_pct")
    fi
    printf '%s[' "$color"
    for ((i=0; i<fill; i++)); do printf '#'; done
    for ((i=0; i<empty; i++)); do printf '.'; done
    printf ']%s %3d%%' "$NC" "$disp_pct"
}

metric_ratio() {
    local label="$1" good="$2" total="$3" suffix="$4" pct=0
    ((total > 0)) && pct=$((good * 100 / total))
    printf "  ${CYAN}%-22s${NC} %s  %s/%s %s\n" "$label" "$(bar_pct "$pct" 20 health)" "$good" "$total" "$suffix"
}

print_namespace_table() {
    local data="$1" header="$2" group_indent="${3:-     }" row_indent="${4:-        }"
    local rows namespaces ns
    rows=$(printf '%b' "$data" | awk 'NF {print}')
    [[ -n "$rows" ]] || return 1
    namespaces=$(printf '%s\n' "$rows" | awk -F'\t' 'NF && $1 != "" {print $1}' | sort -u)
    while IFS= read -r ns; do
        [[ -n "$ns" ]] || continue
        echo -e "${group_indent}${ORANGE}>> $ns${NC}"
        (
            echo -e "${YELLOW}${header}${NC}"
            printf '%s\n' "$rows" | awk -F'\t' -v selected_ns="$ns" 'BEGIN { OFS="\t" } $1 == selected_ns {
                out=""
                for (i=2; i<=NF; i++) out = (i==2 ? $i : out "\t" $i)
                print out
            }'
        ) | format_table "$row_indent"
    done <<< "$namespaces"
}

print_simple_table() {
    local data="$1" header="$2" indent="${3:-     }"
    [[ -n "$(printf '%b' "$data" | awk 'NF {print; exit}')" ]] || return 1
    (
        echo -e "${YELLOW}${header}${NC}"
        printf '%b' "$data"
    ) | format_table "$indent"
}

# ======================== KUBERNETES API & CACHE ========================
kctl() {
    local -a cmd=(kubectl)
    [[ -n "$KUBE_CONFIG" ]] && cmd+=(--kubeconfig "$KUBE_CONFIG")
    [[ -n "$KUBE_CONTEXT" ]] && cmd+=(--context "$KUBE_CONTEXT")
    cmd+=(--request-timeout="$KCTL_TIMEOUT")
    "${cmd[@]}" "$@"
}

check_kubernetes_connection() {
    "$KUBE_CONNECTION_CHECKED" && return
    require_commands kubectl jq awk
    if ! kctl get --raw /version >/dev/null 2>&1; then
        die "Cannot connect to the Kubernetes API. Check kubeconfig, context, network, and cluster status."
    fi
    KUBE_CONNECTION_CHECKED=true
}

print_cluster_banner() {
    check_kubernetes_connection
    local ctx server kver scope_label
    ctx="${KUBE_CONTEXT:-$(kctl config current-context 2>/dev/null || echo '-')}"
    server=$(kctl config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null || echo '-')
    kver=$(kctl get --raw /version 2>/dev/null | jq -r '.gitVersion // "-"' 2>/dev/null || echo '-')
    scope_label="${FILTER_NS:-ALL namespaces}"
    echo -e "${DIM}Cluster: ${BOLD}${ctx}${NC}${DIM} (${kver}) | API: ${server} | Scope: ${scope_label} | Time: $(date '+%Y-%m-%d %H:%M:%S %Z')${NC}"
}

load_resource() {
    local key="$1" resource="$2" scope="${3:-namespaced}"
    [[ -n "${CACHE_LOADED[$key]:-}" ]] && return 0
    check_kubernetes_connection
    local -a args=(get "$resource")
    if [[ "$scope" == namespaced ]]; then
        if [[ -n "$FILTER_NS" ]]; then
            args+=(-n "$FILTER_NS")
        else
            args+=(-A)
        fi
    fi
    args+=(-o json)
    local out_file="${TMP_DIR}/${key}.json"
    if ! kctl "${args[@]}" > "$out_file" 2>/dev/null; then
        die "Unable to read Kubernetes resource: $resource"
    fi
    if ! jq -e '.items | type == "array"' "$out_file" >/dev/null 2>&1; then
        die "Kubernetes returned invalid JSON for: $resource"
    fi
    CACHE_FILE[$key]="$out_file"
    CACHE_LOADED[$key]=1
}

load_resource_optional() {
    local key="$1" resource="$2" scope="${3:-namespaced}"
    [[ -n "${CACHE_LOADED[$key]:-}" ]] && return 0
    check_kubernetes_connection
    local -a args=(get "$resource")
    if [[ "$scope" == namespaced ]]; then
        if [[ -n "$FILTER_NS" ]]; then
            args+=(-n "$FILTER_NS")
        else
            args+=(-A)
        fi
    fi
    args+=(-o json)
    local out_file="${TMP_DIR}/${key}.json" err_file="${TMP_DIR}/${key}.err"
    if kctl "${args[@]}" > "$out_file" 2>"$err_file"; then
        if jq -e '.items | type == "array"' "$out_file" >/dev/null 2>&1; then
            CACHE_FILE[$key]="$out_file"
            CACHE_LOADED[$key]=1
            return 0
        fi
    fi
    CACHE_ERR[$key]=$(tr '\n' ' ' < "$err_file" 2>/dev/null | sed 's/  */ /g')
    [[ -n "${CACHE_ERR[$key]}" ]] || CACHE_ERR[$key]="unavailable or forbidden"
    printf '{"items":[]}' > "$out_file"
    CACHE_FILE[$key]="$out_file"
    CACHE_LOADED[$key]=1
    return 1
}

api_resources_file() {
    local f="${TMP_DIR}/api-resources.txt"
    if [[ ! -s "$f" ]]; then
        check_kubernetes_connection
        kctl api-resources --no-headers > "$f" 2>/dev/null || true
    fi
    printf '%s' "$f"
}

has_api_resource() {
    local res_name="$1" api_group="$2" f
    f=$(api_resources_file)
    awk -v r="$res_name" -v g="$api_group" '
        $1 == r && $(NF-2) ~ ("^" g "/") { found=1; exit }
        END { exit !found }
    ' "$f"
}

nodes_file()      { load_resource nodes nodes cluster; printf '%s' "${CACHE_FILE[nodes]}"; }
pods_file()       { load_resource pods pods namespaced; printf '%s' "${CACHE_FILE[pods]}"; }
pvc_file()        { load_resource pvc pvc namespaced; printf '%s' "${CACHE_FILE[pvc]}"; }
workloads_file()  { load_resource workloads 'deploy,sts,ds' namespaced; printf '%s' "${CACHE_FILE[workloads]}"; }
services_file()   { load_resource services svc namespaced; printf '%s' "${CACHE_FILE[services]}"; }
hpa_file()        { load_resource_optional hpa hpa namespaced || true; printf '%s' "${CACHE_FILE[hpa]}"; }
pdb_file()        { load_resource_optional pdb pdb namespaced || true; printf '%s' "${CACHE_FILE[pdb]}"; }
secrets_file()    { load_resource_optional secrets secrets namespaced || true; printf '%s' "${CACHE_FILE[secrets]}"; }

sorted_nodes() {
    jq -r '
        .items[] |
        (if (.metadata.labels["node-role.kubernetes.io/control-plane"] != null or
             .metadata.labels["node-role.kubernetes.io/master"] != null)
         then "1_control-plane" else "2_worker" end) as $role |
        [$role, .metadata.name] | @tsv
    ' "$(nodes_file)" | sort -k1,1 -k2,2 | cut -f2
}

all_pods() {
    jq -r '
        def container_wait:
            ((.status.containerStatuses // []) | map(.state.waiting.reason // empty) | first // null);
        def init_wait:
            ((.status.initContainerStatuses // []) | map(.state.waiting.reason // empty) | first // null);
        def last_term_reason:
            ((.status.containerStatuses // []) | map(.lastState.terminated.reason // empty) | map(select(. != "Completed")) | first // "");
        .items[] |
        (.spec.nodeName // "<unscheduled>") as $node |
        .metadata.namespace as $namespace |
        .metadata.name as $name |
        (.status.containerStatuses // []) as $cs |
        (.spec.containers // []) as $sc |
        (($cs | map(select(.ready == true)) | length | tostring) + "/" + ($sc | length | tostring)) as $ready |
        (if .metadata.deletionTimestamp != null then "Terminating"
         elif init_wait != null and init_wait != "PodInitializing" then ("Init:" + init_wait)
         elif container_wait != null then container_wait
         elif (.status.phase == "Running" and ($cs | length) > 0 and (($cs | map(select(.ready == true)) | length) < ($sc | length))) then "NotReady"
         else (.status.phase // "Unknown") end) as $status |
        (($cs | map(.restartCount // 0) | add // 0) | tostring) as $restarts |
        last_term_reason as $last_reason |
        (now - (.metadata.creationTimestamp | fromdateiso8601)) as $age_seconds |
        (if $age_seconds < 60 then "\($age_seconds | floor)s"
         elif $age_seconds < 3600 then "\($age_seconds / 60 | floor)m"
         elif $age_seconds < 86400 then "\($age_seconds / 3600 | floor)h"
         else "\($age_seconds / 86400 | floor)d" end) as $age |
        [$node, $namespace, $name, $ready, $status, $restarts, $age, ($last_reason | if . == "" then "-" else . end)] | @tsv
    ' "$(pods_file)" | sort -k1,1 -k2,2 -k3,3
}

# ======================== SECTIONS ========================
section_health() {
    section_header "HEALTH — ${SECTION_TITLES[health]}"
    local nodes_f pods_f pvcs_f workloads_f pods_data
    nodes_f=$(nodes_file)
    pods_f=$(pods_file)
    pvcs_f=$(pvc_file)
    workloads_f=$(workloads_file)
    pods_data=$(all_pods)

    local nodes_total nodes_ready nodes_pressure nodes_cordoned
    nodes_total=$(jq '.items | length' "$nodes_f")
    nodes_ready=$(jq '[.items[] | select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))] | length' "$nodes_f")
    nodes_pressure=$(jq '[.items[] | select(any(.status.conditions[]?; (.type == "MemoryPressure" or .type == "DiskPressure" or .type == "PIDPressure" or .type == "NetworkUnavailable") and .status == "True"))] | length' "$nodes_f")
    nodes_cordoned=$(jq '[.items[] | select(.spec.unschedulable == true)] | length' "$nodes_f")

    local pods_total pods_healthy pods_problem restarts oom_count
    pods_total=$(jq '.items | length' "$pods_f")
    pods_healthy=$(jq '[.items[] | select(
        .metadata.deletionTimestamp == null and (
            .status.phase == "Succeeded" or (
                .status.phase == "Running" and
                ((.status.containerStatuses // []) | length) >= ((.spec.containers // []) | length) and
                ((.status.containerStatuses // []) | all(.ready == true))
            )
        )
    )] | length' "$pods_f")
    pods_problem=$(jq '[.items[] | select(
        .metadata.deletionTimestamp != null or
        (.status.phase != "Running" and .status.phase != "Succeeded") or
        (.status.phase == "Running" and (
            ((.status.containerStatuses // []) | any(.ready != true)) or
            ((.status.containerStatuses // []) | any(.state.waiting.reason? != null))
        )) or
        ((.status.initContainerStatuses // []) | any(.state.waiting.reason? != null and .state.waiting.reason != "PodInitializing"))
    )] | length' "$pods_f")
    restarts=$(jq '[.items[].status.containerStatuses[]?.restartCount // 0] | add // 0' "$pods_f")
    oom_count=$(jq '[.items[].status.containerStatuses[]? | select(.lastState.terminated.reason? == "OOMKilled" or .state.terminated.reason? == "OOMKilled")] | length' "$pods_f")

    local pvc_total pvc_bound workloads_total workloads_ready
    pvc_total=$(jq '.items | length' "$pvcs_f")
    pvc_bound=$(jq '[.items[] | select(.status.phase == "Bound")] | length' "$pvcs_f")
    workloads_total=$(jq '[.items[]] | length' "$workloads_f")
    workloads_ready=$(jq '[.items[] | select(
        (.kind == "Deployment" and ((.spec.replicas // 0) == 0 or (.status.readyReplicas // 0) >= (.spec.replicas // 0))) or
        (.kind == "StatefulSet" and ((.spec.replicas // 0) == 0 or (.status.readyReplicas // 0) >= (.spec.replicas // 0))) or
        (.kind == "DaemonSet" and ((.status.desiredNumberScheduled // 0) == 0 or (.status.numberReady // 0) >= (.status.desiredNumberScheduled // 0)))
    )] | length' "$workloads_f")

    load_resource_optional apiservices apiservices cluster || true
    local apisvc_f="${CACHE_FILE[apiservices]}" apisvc_total apisvc_avail
    apisvc_total=$(jq '.items | length' "$apisvc_f")
    apisvc_avail=$(jq '[.items[] | select(any(.status.conditions[]?; .type == "Available" and .status == "True"))] | length' "$apisvc_f")

    subsection_header 'HEALTH SUMMARY'
    metric_ratio 'Nodes Ready' "$nodes_ready" "$nodes_total" 'Ready'
    metric_ratio 'Healthy Pods' "$pods_healthy" "$pods_total" 'Ready/Succeeded'
    metric_ratio 'PVCs Bound' "$pvc_bound" "$pvc_total" 'Bound'
    metric_ratio 'Ready Workloads' "$workloads_ready" "$workloads_total" 'Available'
    if ((apisvc_total > 0)); then
        metric_ratio 'APIServices Ready' "$apisvc_avail" "$apisvc_total" 'Available'
    fi
    printf "  ${CYAN}%-22s${NC} %s%d%s\n" 'Nodes Pressure/Cordon' "$([[ $((nodes_pressure + nodes_cordoned)) -gt 0 ]] && printf '%s' "$RED" || printf '%s' "$GREEN")" "$((nodes_pressure + nodes_cordoned))" "$NC"
    printf "  ${CYAN}%-22s${NC} %s%d%s\n" 'Problem Pods' "$([[ "$pods_problem" -gt 0 ]] && printf '%s' "$RED" || printf '%s' "$GREEN")" "$pods_problem" "$NC"
    printf "  ${CYAN}%-22s${NC} %s%d%s\n" 'Container Restarts' "$([[ "$restarts" -gt 0 ]] && printf '%s' "$ORANGE" || printf '%s' "$GREEN")" "$restarts" "$NC"
    printf "  ${CYAN}%-22s${NC} %s%d%s\n" 'OOMKilled Containers' "$([[ "$oom_count" -gt 0 ]] && printf '%s' "$RED" || printf '%s' "$GREEN")" "$oom_count" "$NC"

    ((nodes_ready < nodes_total)) && record_issue "$((nodes_total - nodes_ready)) node(s) NotReady"
    ((nodes_pressure > 0)) && record_issue "$nodes_pressure node(s) reporting resource pressure"
    ((pods_problem > 0)) && record_issue "$pods_problem unhealthy/unready pod(s)"
    ((oom_count > 0)) && record_issue "$oom_count OOMKilled container(s) detected"
    ((pvc_bound < pvc_total)) && record_issue "$((pvc_total - pvc_bound)) PVC(s) not Bound"
    ((workloads_ready < workloads_total)) && record_issue "$((workloads_total - workloads_ready)) workload(s) not at desired readiness"
    ((apisvc_total > 0 && apisvc_avail < apisvc_total)) && record_issue "$((apisvc_total - apisvc_avail)) APIService(s) unavailable"

    subsection_header 'POD DENSITY BY NODE'
    local node count alloc_pods pct unscheduled_count
    while IFS= read -r node; do
        count=$(awk -F'\t' -v node="$node" '$1 == node {c++} END {print c+0}' <<< "$pods_data")
        alloc_pods=$(jq -r --arg n "$node" '.items[] | select(.metadata.name == $n) | (.status.allocatable.pods // "110")' "$nodes_f")
        [[ "$alloc_pods" =~ ^[0-9]+$ && "$alloc_pods" -gt 0 ]] || alloc_pods=110
        pct=$((count * 100 / alloc_pods))
        printf "  ${CYAN}%-20s${NC} %s  %d/%d pods\n" "$node" "$(bar_pct "$pct" 20)" "$count" "$alloc_pods"
    done < <(sorted_nodes)
    unscheduled_count=$(awk -F'\t' '$1 == "<unscheduled>" {c++} END {print c+0}' <<< "$pods_data")
    if ((unscheduled_count > 0)); then
        printf "  ${RED}%-20s${NC} %d pending/unscheduled pod(s)\n" '<unscheduled>' "$unscheduled_count"
    fi

    subsection_header 'ATTENTION ITEMS (UNHEALTHY, RESTARTS, OR OOM)'
    local hot_list
    hot_list=$(awk -F'\t' '
        ($5 != "Running" && $5 != "Succeeded") || ($6+0 > 0) || ($8 == "OOMKilled") {
            prio = ($5 != "Running" && $5 != "Succeeded") ? 1 : 2
            print prio "\t" $2 "\t" $3 "\t" $1 "\t" $4 "\t" $5 "\t" $6 "\t" $8 "\t" $7
        }' <<< "$pods_data" | sort -k1,1n -k7,7nr | cut -f2- | head -n 20)
    if [[ -z "$hot_list" ]]; then
        empty_state 'No unhealthy pods, restarts, or OOMKilled containers found.'
    else
        print_namespace_table "$hot_list" $'POD\tNODE\tREADY\tSTATUS\tRESTARTS\tLAST TERM\tAGE'
    fi
}

section_resource() {
    section_header "RESOURCE — ${SECTION_TITLES[resource]}"
    local nodes_f pods_f
    nodes_f=$(nodes_file)
    pods_f=$(pods_file)

    subsection_header 'NODE ALLOCATION (REQUESTS & LIMITS FROM K8S API)'
    local alloc_rows
    alloc_rows=$(jq -rn --slurpfile nodes "$nodes_f" --slurpfile pods "$pods_f" '
        def cpu_m:
            if . == null or . == "" then 0
            elif test("n$") then (sub("n$"; "") | tonumber / 1000000)
            elif test("u$") then (sub("u$"; "") | tonumber / 1000)
            elif test("m$") then (sub("m$"; "") | tonumber)
            else (tonumber * 1000) end;
        def mem_mi:
            if . == null or . == "" then 0
            elif test("Ki$") then (sub("Ki$"; "") | tonumber / 1024)
            elif test("Mi$") then (sub("Mi$"; "") | tonumber)
            elif test("Gi$") then (sub("Gi$"; "") | tonumber * 1024)
            elif test("Ti$") then (sub("Ti$"; "") | tonumber * 1048576)
            elif test("K$")  then (sub("K$"; "")  | tonumber * 1000 / 1048576)
            elif test("M$")  then (sub("M$"; "")  | tonumber * 1000000 / 1048576)
            elif test("G$")  then (sub("G$"; "")  | tonumber * 1000000000 / 1048576)
            elif test("T$")  then (sub("T$"; "")  | tonumber * 1000000000000 / 1048576)
            else (tonumber / 1048576) end;
        def pod_eff(key; unit):
            ((.spec.containers // []) | map(.resources[key][unit] | if unit == "cpu" then cpu_m else mem_mi end) | add // 0) as $c |
            ((.spec.initContainers // []) | map(.resources[key][unit] | if unit == "cpu" then cpu_m else mem_mi end) | max // 0) as $ic |
            (if $c > $ic then $c else $ic end);
        ($pods[0].items | map(select(.spec.nodeName != null and .status.phase != "Succeeded" and .status.phase != "Failed"))) as $active |
        $nodes[0].items[] |
        .metadata.name as $n |
        (.status.allocatable.cpu | cpu_m) as $acpu |
        (.status.allocatable.memory | mem_mi) as $amem |
        ([$active[] | select(.spec.nodeName == $n)]) as $npods |
        ($npods | map(pod_eff("requests"; "cpu")) | add // 0) as $rcpu |
        ($npods | map(pod_eff("limits"; "cpu"))   | add // 0) as $lcpu |
        ($npods | map(pod_eff("requests"; "memory")) | add // 0) as $rmem |
        ($npods | map(pod_eff("limits"; "memory"))   | add // 0) as $lmem |
        [
            $n,
            "\(($acpu / 1000) | floor)c",
            "\($rcpu | round)m (\(if $acpu > 0 then ($rcpu * 100 / $acpu | round) else 0 end)%)",
            "\($lcpu | round)m (\(if $acpu > 0 then ($lcpu * 100 / $acpu | round) else 0 end)%)",
            "\(($amem / 1024 * 10 | round) / 10)Gi",
            "\($rmem | round)Mi (\(if $amem > 0 then ($rmem * 100 / $amem | round) else 0 end)%)",
            "\($lmem | round)Mi (\(if $amem > 0 then ($lmem * 100 / $amem | round) else 0 end)%)",
            ($npods | length | tostring)
        ] | @tsv
    ' | sort)
    if [[ -n "$alloc_rows" ]]; then
        print_simple_table "$alloc_rows" $'NODE\tCPU ALLOC\tCPU REQ\tCPU LIM\tMEM ALLOC\tMEM REQ\tMEM LIM\tPODS'
    else
        empty_state 'No node allocation data available.'
    fi

    subsection_header 'RESOURCE GOVERNANCE (CONTAINERS MISSING REQUESTS OR LIMITS)'
    local missing_rows missing_total
    missing_rows=$(jq -r --argjson excl "$EXCLUDE_SYSTEM" '
        .items[] |
        select(.status.phase == "Running") |
        select($excl == false or .metadata.namespace != "kube-system") |
        .metadata.namespace as $ns | .metadata.name as $pod |
        .spec.containers[] |
        [
            (if (.resources.requests.cpu // "") == "" then "req.cpu" else empty end),
            (if (.resources.requests.memory // "") == "" then "req.mem" else empty end),
            (if (.resources.limits.cpu // "") == "" then "lim.cpu" else empty end),
            (if (.resources.limits.memory // "") == "" then "lim.mem" else empty end)
        ] as $miss |
        select(($miss | length) > 0) |
        [$ns, $pod, .name, ($miss | join(", "))] | @tsv
    ' "$pods_f" | sort -k1,1 -k2,2)
    missing_total=$(awk 'NF{c++} END{print c+0}' <<< "$missing_rows")
    if ((missing_total == 0)); then
        empty_state 'All running containers define CPU/memory requests and limits.'
    else
        printf "     ${ORANGE}Found %d container(s) missing resource specs (showing up to 15):${NC}\n" "$missing_total"
        print_namespace_table "$(head -n 15 <<< "$missing_rows")" $'POD\tCONTAINER\tMISSING'
    fi

    subsection_header 'LIVE CLUSTER METRICS'
    local m_nodes m_pods
    if m_nodes=$(kctl get --raw /apis/metrics.k8s.io/v1beta1/nodes 2>/dev/null) && \
       jq -e '.items | length > 0' >/dev/null 2>&1 <<< "$m_nodes"; then
        local m_nodes_f="${TMP_DIR}/m_nodes.json" m_rows
        printf '%s' "$m_nodes" > "$m_nodes_f"
        m_rows=$(jq -rn --slurpfile nodes "$nodes_f" --slurpfile m "$m_nodes_f" '
            def cpu_m: if test("n$") then (sub("n$";"")|tonumber/1000000) elif test("u$") then (sub("u$";"")|tonumber/1000) elif test("m$") then (sub("m$";"")|tonumber) else (tonumber*1000) end;
            def mem_mi: if test("Ki$") then (sub("Ki$";"")|tonumber/1024) elif test("Mi$") then (sub("Mi$";"")|tonumber) elif test("Gi$") then (sub("Gi$";"")|tonumber*1024) else (tonumber/1048576) end;
            ($nodes[0].items | map({(.metadata.name): {cpu: (.status.allocatable.cpu|cpu_m), mem: (.status.allocatable.memory|mem_mi)}}) | add) as $cap |
            $m[0].items[] | .metadata.name as $n |
            (.usage.cpu | cpu_m) as $uc | (.usage.memory | mem_mi) as $um |
            $cap[$n] as $c |
            [$n, "\($uc|round)m (\(if $c.cpu>0 then ($uc*100/$c.cpu|round) else 0 end)%)", "\($um|round)Mi (\(if $c.mem>0 then ($um*100/$c.mem|round) else 0 end)%)"] | @tsv
        ' | sort)
        print_simple_table "$m_rows" $'NODE\tLIVE CPU\tLIVE MEMORY'
        if m_pods=$(kctl get --raw "/apis/metrics.k8s.io/v1beta1/$([[ -n "$FILTER_NS" ]] && echo "namespaces/${FILTER_NS}/")pods" 2>/dev/null); then
            local top_pods
            top_pods=$(jq -r '
                def cpu_m: if test("n$") then (sub("n$";"")|tonumber/1000000) elif test("u$") then (sub("u$";"")|tonumber/1000) elif test("m$") then (sub("m$";"")|tonumber) else (tonumber*1000) end;
                def mem_mi: if test("Ki$") then (sub("Ki$";"")|tonumber/1024) elif test("Mi$") then (sub("Mi$";"")|tonumber) elif test("Gi$") then (sub("Gi$";"")|tonumber*1024) else (tonumber/1048576) end;
                .items[] |
                [
                    ((.containers | map(.usage.memory | mem_mi) | add // 0) | round),
                    ((.containers | map(.usage.cpu | cpu_m) | add // 0) | round),
                    .metadata.namespace,
                    .metadata.name
                ] | @tsv
            ' <<< "$m_pods" | sort -k1,1nr | head -n 10 | awk -F'\t' '{print $3 "\t" $4 "\t" $2 "m\t" $1 "Mi"}')
            if [[ -n "$top_pods" ]]; then
                echo ""
                print_simple_table "$top_pods" $'NAMESPACE\tTOP POD (BY MEM)\tCPU\tMEMORY'
            fi
        fi
    else
        # Fallback: auto-discover Prometheus Service proxy
        local prom_proxy=""
        if [[ -n "$PROM_OVERRIDE" ]]; then
            local p_ns p_rest p_svc p_port
            p_ns="${PROM_OVERRIDE%%/*}"
            p_rest="${PROM_OVERRIDE#*/}"
            p_svc="${p_rest%%:*}"
            p_port="${p_rest#*:}"
            prom_proxy="/api/v1/namespaces/${p_ns}/services/${p_svc}:${p_port}/proxy/api/v1/query"
        else
            local svcs_f prom_candidate
            svcs_f=$(services_file)
            prom_candidate=$(jq -r '
                .items[] |
                select(.spec.clusterIP != "None" and .spec.clusterIP != null) |
                select((.metadata.name | test("prometheus")) and ((.metadata.name | test("operator|exporter|alertmanager|operated")) | not)) |
                (.spec.ports[]? | select(.port == 9090 or .name == "http-web" or .name == "web") | .port) as $p |
                select($p != null) |
                "\(.metadata.namespace)/\(.metadata.name):\($p)"
            ' "$svcs_f" | head -n 1)
            if [[ -n "$prom_candidate" ]]; then
                local p_ns="${prom_candidate%%/*}" p_rest="${prom_candidate#*/}"
                prom_proxy="/api/v1/namespaces/${p_ns}/services/${p_rest}/proxy/api/v1/query"
            fi
        fi

        if [[ -n "$prom_proxy" ]] && kctl get --raw "${prom_proxy}?query=up" >/dev/null 2>&1; then
            echo -e "     ${CYAN}Metrics API unavailable; using auto-discovered Prometheus proxy (${prom_proxy%/api/v1/query}).${NC}"
            kctl get --raw "${prom_proxy}?query=node_memory_MemAvailable_bytes%2F1073741824" > "${TMP_DIR}/p_av.json" 2>/dev/null || echo '{"data":{"result":[]}}' > "${TMP_DIR}/p_av.json"
            kctl get --raw "${prom_proxy}?query=avg%20by%20(instance)(rate(node_cpu_seconds_total%7Bmode%3D%22iowait%22%7D%5B5m%5D))*100" > "${TMP_DIR}/p_io.json" 2>/dev/null || echo '{"data":{"result":[]}}' > "${TMP_DIR}/p_io.json"
            kctl get --raw "${prom_proxy}?query=(1-avg%20by%20(instance)(rate(node_cpu_seconds_total%7Bmode%3D%22idle%22%7D%5B5m%5D)))*100" > "${TMP_DIR}/p_cp.json" 2>/dev/null || echo '{"data":{"result":[]}}' > "${TMP_DIR}/p_cp.json"
            kctl get --raw "${prom_proxy}?query=max%20by%20(instance)(rate(node_disk_io_time_seconds_total%7Bdevice%3D~%22sd.*%7Cnvme.*%7Cvd.*%22%7D%5B5m%5D))*100" > "${TMP_DIR}/p_dk.json" 2>/dev/null || echo '{"data":{"result":[]}}' > "${TMP_DIR}/p_dk.json"

            local prom_rows
            prom_rows=$(jq -rn --slurpfile nodes "$nodes_f" --slurpfile av "${TMP_DIR}/p_av.json" --slurpfile io "${TMP_DIR}/p_io.json" --slurpfile cp "${TMP_DIR}/p_cp.json" --slurpfile dk "${TMP_DIR}/p_dk.json" '
                def by_inst($r): ($r[0].data.result | map({(.metric.instance | split(":")[0]): (.value[1] | tonumber)}) | add // {});
                by_inst($av) as $m_av | by_inst($io) as $m_io | by_inst($cp) as $m_cp | by_inst($dk) as $m_dk |
                $nodes[0].items[] |
                .metadata.name as $n |
                ([.status.addresses[]? | select(.type == "InternalIP") | .address] | first // "") as $ip |
                [
                    $n,
                    (if $m_av[$ip] != null then "\((($m_av[$ip]*100)|round)/100) GiB" else "-" end),
                    (if $m_cp[$ip] != null then "\((($m_cp[$ip]*10)|round)/10)%" else "-" end),
                    (if $m_io[$ip] != null then "\((($m_io[$ip]*100)|round)/100)%" else "-" end),
                    (if $m_dk[$ip] != null then "\((($m_dk[$ip]*100)|round)/100)%" else "-" end)
                ] | @tsv
            ' | sort)
            [[ -n "$prom_rows" ]] && print_simple_table "$prom_rows" $'NODE\tMEM AVAILABLE\tCPU BUSY (5m)\tIOWAIT (5m)\tPEAK DISK BUSY'

            local p_mem80 p_throt p_iops pressure_rows=""
            p_mem80=$(kctl get --raw "${prom_proxy}?query=(max%20by%20(namespace,pod,container)(container_memory_usage_bytes%7Bcontainer!%3D%22%22%7D)%2Fmax%20by%20(namespace,pod,container)(kube_pod_container_resource_limits%7Bresource%3D%22memory%22%7D))*100%20%3E%2080" 2>/dev/null || echo '{"data":{"result":[]}}')
            p_throt=$(kctl get --raw "${prom_proxy}?query=(sum%20by%20(namespace,pod,container)(rate(container_cpu_cfs_throttled_periods_total%7Bcontainer!%3D%22%22%7D%5B5m%5D))%2Fsum%20by%20(namespace,pod,container)(rate(container_cpu_cfs_periods_total%7Bcontainer!%3D%22%22%7D%5B5m%5D)))*100%20%3E%205" 2>/dev/null || echo '{"data":{"result":[]}}')
            p_iops=$(kctl get --raw "${prom_proxy}?query=sum%20by%20(namespace,pod,container)(rate(container_fs_reads_total%7Bcontainer!%3D%22%22%7D%5B5m%5D))%20%3E%2050" 2>/dev/null || echo '{"data":{"result":[]}}')

            pressure_rows+=$(jq -r '.data.result[] | [.metric.namespace, .metric.pod, .metric.container, "MEM > 80% limit", "\(((.value[1]|tonumber)*10|round)/10)%"] | @tsv' <<< "$p_mem80")
            [[ -n "$pressure_rows" ]] && pressure_rows+=$'\n'
            pressure_rows+=$(jq -r '.data.result[] | [.metric.namespace, .metric.pod, .metric.container, "CPU Throttled >5%", "\(((.value[1]|tonumber)*10|round)/10)%"] | @tsv' <<< "$p_throt")
            [[ -n "$pressure_rows" ]] && pressure_rows+=$'\n'
            pressure_rows+=$(jq -r '.data.result[] | [.metric.namespace, .metric.pod, .metric.container, "Disk Read >50 IOPS", "\(((.value[1]|tonumber)|round)) IOPS"] | @tsv' <<< "$p_iops")
            pressure_rows=$(awk 'NF' <<< "$pressure_rows")
            if [[ -n "$pressure_rows" ]]; then
                echo ""
                print_simple_table "$pressure_rows" $'NAMESPACE\tPOD\tCONTAINER\tSIGNAL\tVALUE'
            else
                empty_state 'No containers exceeding 80% memory limit, 5% CPU throttling, or 50 read IOPS.'
            fi
        else
            empty_state 'Neither Metrics API (metrics-server) nor Prometheus proxy is available for live usage.'
        fi
    fi
}

section_event() {
    section_header "EVENT — ${SECTION_TITLES[event]}"
    load_resource_optional events events namespaced || true
    local events_f="${CACHE_FILE[events]}"

    subsection_header 'RECENT WARNING EVENTS (LAST 25)'
    if [[ -n "${CACHE_ERR[events]:-}" ]]; then
        warn_msg "Cannot read events: ${CACHE_ERR[events]}"
    else
        local warn_rows
        warn_rows=$(jq -r '
            .items |
            map(select(.type != "Normal")) |
            sort_by(.lastTimestamp // .eventTime // .metadata.creationTimestamp) |
            reverse | .[0:25][] |
            (.lastTimestamp // .eventTime // .metadata.creationTimestamp) as $ts |
            (now - ($ts | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601)) as $age |
            (if $age < 60 then "\($age|floor)s"
             elif $age < 3600 then "\($age/60|floor)m"
             elif $age < 86400 then "\($age/3600|floor)h"
             else "\($age/86400|floor)d" end) as $ago |
            [
                (.involvedObject.namespace // "-"),
                $ago,
                ((.count // 1) | tostring),
                (.reason // "-"),
                "\(.involvedObject.kind // "")/\(.involvedObject.name // "-")",
                ((.message // "-") | gsub("[\r\n\t]+"; " ") | if length > 90 then .[0:87] + "..." else . end)
            ] | @tsv
        ' "$events_f")
        if [[ -z "$warn_rows" ]]; then
            empty_state 'No Warning events recorded.'
        else
            print_simple_table "$warn_rows" $'NAMESPACE\tAGO\tCNT\tREASON\tOBJECT\tMESSAGE'
        fi
    fi

    subsection_header 'CONTAINER LAST TERMINATED REASONS (NON-COMPLETED)'
    local pods_f term_rows
    pods_f=$(pods_file)
    term_rows=$(jq -r '
        .items[] |
        .metadata.namespace as $ns | .metadata.name as $pod |
        ((.status.containerStatuses // []) + (.status.initContainerStatuses // []))[] |
        .lastState.terminated as $t |
        select($t != null and $t.reason != "Completed") |
        [$ns, $pod, .name, ($t.reason // "Unknown"), ($t.exitCode | tostring), ($t.finishedAt // "-")] | @tsv
    ' "$pods_f" | sort -k6,6r | head -n 20)
    if [[ -z "$term_rows" ]]; then
        empty_state 'No abnormal container terminations recorded.'
    else
        print_namespace_table "$term_rows" $'POD\tCONTAINER\tREASON\tEXIT\tFINISHED AT'
    fi
}

section_object() {
    section_header "OBJECT — ${SECTION_TITLES[object]}"
    local nodes_f pods_data node node_info role ready version addresses namespaces status_color role_color pressure taints cordoned
    nodes_f=$(nodes_file)
    pods_data=$(all_pods)

    subsection_header 'NODES'
    local node_rows=''
    while IFS= read -r node; do
        node_info=$(jq -r --arg node "$node" '
            .items[] | select(.metadata.name == $node) |
            (if (.metadata.labels["node-role.kubernetes.io/control-plane"] != null or
                 .metadata.labels["node-role.kubernetes.io/master"] != null)
             then "control-plane" else "worker" end) as $role |
            ([.status.conditions[]? | select(.type == "Ready") | .status] | first // "Unknown") as $ready |
            ([.status.conditions[]? | select(.type != "Ready" and .status == "True") | .type] | join(",")) as $press |
            ([.spec.taints[]? | "\(.key | split("/") | last):\(.effect)"] | join(",")) as $taint |
            (.status.nodeInfo.kubeletVersion // "-") as $version |
            ([.status.addresses[]? | select(.type == "InternalIP") | .address] | first // ([.status.addresses[]?.address] | first // "-")) as $address |
            [$role, $ready, $version, $address, (if $press == "" then "-" else $press end), (if $taint == "" then "-" else $taint end), ((.spec.unschedulable // false) | tostring)] | @tsv
        ' "$nodes_f")
        IFS=$'\t' read -r role ready version addresses pressure taints cordoned <<< "$node_info"
        namespaces=$(awk -F'\t' -v node="$node" '$1 == node {count[$2]++} END {for (ns in count) printf "%s(%d) ", ns, count[ns]}' <<< "$pods_data" | sed 's/ $//')
        [[ -n "$namespaces" ]] || namespaces='-'
        [[ "$ready" == True ]] && status_color="$GREEN" || status_color="$RED"
        local status_txt="NotReady"
        [[ "$ready" == True ]] && status_txt="Ready"
        [[ "$cordoned" == true ]] && status_txt+=",SchedulingDisabled"
        [[ "$role" == control-plane ]] && role_color="$PURPLE" || role_color="$ORANGE"
        node_rows+="${node}\t${status_color}${status_txt}${NC}\t${role_color}${role}${NC}\t${version}\t${addresses}\t${pressure}\t${taints}\t${namespaces}\n"
    done < <(sorted_nodes)
    print_simple_table "$node_rows" $'NODE\tSTATUS\tROLE\tKUBELET\tADDRESS\tPRESSURE\tTAINTS\tNAMESPACES'

    subsection_header 'PODS BY NODE'
    local unsched_pods
    unsched_pods=$(awk -F'\t' '$1 == "<unscheduled>" {print $2 "\t" $3 "\t" $4 "\t" $5 "\t" $6 "\t" $7}' <<< "$pods_data")
    if [[ -n "$unsched_pods" ]]; then
        echo -e "     ${RED}>> <unscheduled>${NC}"
        print_namespace_table "$unsched_pods" $'NAME\tREADY\tSTATUS\tRESTARTS\tAGE' '        ' '             '
    fi
    while IFS= read -r node; do
        echo -e "     ${ORANGE}>> $node${NC}"
        local node_pods
        node_pods=$(awk -F'\t' -v node="$node" '$1 == node {print $2 "\t" $3 "\t" $4 "\t" $5 "\t" $6 "\t" $7}' <<< "$pods_data")
        if [[ -z "$node_pods" ]]; then
            empty_state 'No pods scheduled.'
        else
            print_namespace_table "$node_pods" $'NAME\tREADY\tSTATUS\tRESTARTS\tAGE' '        ' '             '
        fi
    done < <(sorted_nodes)
}

section_workload() {
    section_header "WORKLOAD — ${SECTION_TITLES[workload]}"
    local data workloads_f
    workloads_f=$(workloads_file)

    subsection_header 'DEPLOYMENTS / STATEFULSETS / DAEMONSETS'
    data=$(jq -r --argjson excl "$EXCLUDE_SYSTEM" '
        .items[] |
        select($excl == false or .metadata.namespace != "kube-system") |
        .metadata.namespace as $ns | .kind as $kind |
        (if $kind == "Deployment" then [$ns, "Deployment", .metadata.name, (.spec.replicas // 0), (.status.readyReplicas // 0), (.status.updatedReplicas // 0), (.status.availableReplicas // 0)]
         elif $kind == "StatefulSet" then [$ns, "StatefulSet", .metadata.name, (.spec.replicas // 0), (.status.readyReplicas // 0), (.status.updatedReplicas // 0), (.status.availableReplicas // 0)]
         elif $kind == "DaemonSet" then [$ns, "DaemonSet", .metadata.name, (.status.desiredNumberScheduled // 0), (.status.numberReady // 0), (.status.updatedNumberScheduled // 0), (.status.numberAvailable // 0)]
         else empty end) | @tsv
    ' "$workloads_f" | sort -k1,1 -k2,2 -k3,3)
    if [[ -z "$data" ]]; then
        empty_state 'No workloads found.'
    else
        print_namespace_table "$data" $'KIND\tNAME\tDESIRED\tREADY\tUP-TO-DATE\tAVAILABLE'
    fi

    subsection_header 'CRONJOBS & ACTIVE/FAILED JOBS'
    load_resource_optional cronjobs cronjobs namespaced || true
    load_resource_optional jobs jobs namespaced || true
    local cj_rows job_rows
    cj_rows=$(jq -r '
        .items[] |
        [.metadata.namespace, "CronJob", .metadata.name, (.spec.schedule // "-"), "susp:\(.spec.suspend // false)", "active:\((.status.active // []) | length)", (.status.lastScheduleTime // "-")] | @tsv
    ' "${CACHE_FILE[cronjobs]}" | sort -k1,1 -k3,3)
    job_rows=$(jq -r '
        .items[] |
        select((.status.active // 0) > 0 or (.status.failed // 0) > 0) |
        [.metadata.namespace, "Job", .metadata.name, "comp:\(.spec.completions // 1)", "ok:\(.status.succeeded // 0)", "fail:\(.status.failed // 0)", "active:\(.status.active // 0)"] | @tsv
    ' "${CACHE_FILE[jobs]}" | sort -k1,1 -k3,3)
    local combined_jobs=""
    [[ -n "$cj_rows" ]] && combined_jobs+="$cj_rows"$'\n'
    [[ -n "$job_rows" ]] && combined_jobs+="$job_rows"
    if [[ -z "$(awk 'NF' <<< "$combined_jobs")" ]]; then
        empty_state 'No CronJobs or active/failed Jobs found.'
    else
        print_namespace_table "$combined_jobs" $'KIND\tNAME\tCOL1\tCOL2\tCOL3\tCOL4'
    fi

    subsection_header 'AUTOSCALING (HPA)'
    data=$(jq -r --argjson excl "$EXCLUDE_SYSTEM" '
        .items[] | select($excl == false or .metadata.namespace != "kube-system") |
        [.metadata.namespace, .metadata.name, "\(.spec.scaleTargetRef.kind)/\(.spec.scaleTargetRef.name)", "\(.spec.minReplicas // 1) -> \(.spec.maxReplicas)", "\(.status.currentReplicas // 0)/\(.status.desiredReplicas // 0)"] | @tsv
    ' "$(hpa_file)" | sort -k1,1 -k2,2)
    if [[ -z "$data" ]]; then empty_state 'No HorizontalPodAutoscalers configured.'; else print_namespace_table "$data" $'HPA\tTARGET\tMIN -> MAX\tCURRENT/DESIRED'; fi

    subsection_header 'POD DISRUPTION BUDGETS (PDB)'
    data=$(jq -r --argjson excl "$EXCLUDE_SYSTEM" '
        .items[] | select($excl == false or .metadata.namespace != "kube-system") |
        [.metadata.namespace, .metadata.name, (if .spec.minAvailable != null then "min:\(.spec.minAvailable)" elif .spec.maxUnavailable != null then "maxUnavail:\(.spec.maxUnavailable)" else "-" end), "\(.status.currentHealthy // 0)/\(.status.expectedPods // 0)", ((.status.disruptionsAllowed // 0) | tostring)] | @tsv
    ' "$(pdb_file)" | sort -k1,1 -k2,2)
    if [[ -z "$data" ]]; then empty_state 'No PodDisruptionBudgets configured.'; else print_namespace_table "$data" $'PDB\tPOLICY\tHEALTHY/EXP\tALLOWED DISRUPT'; fi
}

section_network() {
    section_header "NETWORK — ${SECTION_TITLES[network]}"
    local svcs_f pods_f slices_f
    svcs_f=$(services_file)
    pods_f=$(pods_file)
    load_resource_optional endpointslices endpointslices.discovery.k8s.io namespaced || true
    slices_f="${CACHE_FILE[endpointslices]}"

    subsection_header 'SERVICES & READY ENDPOINTS (VIA ENDPOINTSLICE)'
    local svc_rows zero_ep_rows
    svc_rows=$(jq -rn --slurpfile svcs "$svcs_f" --slurpfile slices "$slices_f" --slurpfile pods "$pods_f" --argjson excl "$EXCLUDE_SYSTEM" '
        ($slices[0].items | group_by("\(.metadata.namespace)/\(.metadata.labels["kubernetes.io/service-name"] // "")") |
            map({
                (.[0].metadata.namespace + "/" + (.[0].metadata.labels["kubernetes.io/service-name"] // "")):
                    ([.[].endpoints[]? | select(.conditions.ready == true) | .addresses[]] | unique | length)
            }) | add // {}
        ) as $epmap |
        $svcs[0].items[] |
        select($excl == false or .metadata.namespace != "kube-system") |
        .metadata.namespace as $ns |
        ($ns + "/" + .metadata.name) as $key |
        (.spec.type // "-") as $type |
        (.spec.selector // {}) as $sel |
        ($epmap[$key] // 0) as $ready_ep |
        (if $type == "ExternalName" or ($sel | length) == 0 then 0
         else ([$pods[0].items[] | select(.metadata.namespace == $ns) | .metadata.labels as $pl | select($sel | to_entries | all($pl[.key] == .value))] | length)
         end) as $matching_pods |
        (if $type == "ExternalName" or ($sel | length) == 0 then "-"
         elif $ready_ep == 0 and $matching_pods == 0 then "0 (scaled 0)"
         else ($ready_ep | tostring) end) as $ep_col |
        (if $type == "LoadBalancer" then
            ([.status.loadBalancer.ingress[]? | (.ip // .hostname // empty)] | join(",")) | if . == "" then "<pending>" else . end
         elif (.spec.externalIPs // [] | length) > 0 then (.spec.externalIPs | join(","))
         else "-" end) as $ext |
        [
            $ns,
            .metadata.name,
            $type,
            (.spec.clusterIP // "-"),
            $ext,
            ([.spec.ports[]? | "\(.port)/\(.protocol)"] | join(",")),
            $ep_col
        ] | @tsv
    ' | sort -k1,1 -k2,2)
    if [[ -z "$svc_rows" ]]; then
        empty_state 'No services found.'
    else
        print_namespace_table "$svc_rows" $'NAME\tTYPE\tCLUSTER-IP\tEXTERNAL-IP\tPORTS\tREADY EPs'
    fi

    zero_ep_rows=$(awk -F'\t' '$7 == "0" {print $1 "\t" $2 "\t" $3 "\t" $6}' <<< "$svc_rows")
    if [[ -n "$zero_ep_rows" ]]; then
        subsection_header 'SERVICES WITH 0 READY ENDPOINTS (MATCHING PODS EXIST)'
        record_issue "Service(s) with selector have 0 Ready endpoints"
        print_namespace_table "$zero_ep_rows" $'SERVICE\tTYPE\tPORTS'
    fi

    subsection_header 'INGRESSES'
    load_resource_optional ingresses ingresses.networking.k8s.io namespaced || true
    local ing_rows
    ing_rows=$(jq -r '
        .items[] |
        [
            .metadata.namespace,
            .metadata.name,
            (.spec.ingressClassName // .metadata.annotations["kubernetes.io/ingress.class"] // "-"),
            ([.spec.rules[]?.host // "*"] | unique | join(", ")),
            (if (.spec.tls // [] | length) > 0 then "TLS" else "-" end),
            ([.status.loadBalancer.ingress[]? | (.ip // .hostname // empty)] | join(", ") | if . == "" then "-" else . end)
        ] | @tsv
    ' "${CACHE_FILE[ingresses]}" | sort -k1,1 -k2,2)
    if [[ -z "$ing_rows" ]]; then empty_state 'No Ingress resources configured.'; else print_namespace_table "$ing_rows" $'NAME\tCLASS\tHOSTS\tTLS\tADDRESS'; fi

    subsection_header 'NETWORK POLICIES'
    load_resource_optional netpol networkpolicies.networking.k8s.io namespaced || true
    local np_rows
    np_rows=$(jq -r --argjson excl "$EXCLUDE_SYSTEM" '
        .items |
        map(select($excl == false or .metadata.namespace != "kube-system")) |
        group_by(.metadata.namespace)[] |
        [
            .[0].metadata.namespace,
            (length | tostring),
            (map(.metadata.name) | sort | join(", "))
        ] | @tsv
    ' "${CACHE_FILE[netpol]}")
    if [[ -z "$np_rows" ]]; then empty_state 'No NetworkPolicies configured.'; else print_simple_table "$np_rows" $'NAMESPACE\tCOUNT\tPOLICIES'; fi
}

section_storage() {
    section_header "STORAGE — ${SECTION_TITLES[storage]}"
    local claims mounts node node_claims pvcs_f pods_f
    pvcs_f=$(pvc_file)
    pods_f=$(pods_file)

    subsection_header 'STORAGE CLASSES'
    load_resource_optional sc storageclasses.storage.k8s.io cluster || true
    local sc_rows
    sc_rows=$(jq -r '
        .items[] |
        [
            .metadata.name,
            (.provisioner // "-"),
            (.reclaimPolicy // "-"),
            (.volumeBindingMode // "-"),
            (if .metadata.annotations["storageclass.kubernetes.io/is-default-class"] == "true" then "default" else "-" end)
        ] | @tsv
    ' "${CACHE_FILE[sc]}" | sort)
    if [[ -z "$sc_rows" ]]; then empty_state 'No StorageClasses found.'; else print_simple_table "$sc_rows" $'NAME\tPROVISIONER\tRECLAIM\tBINDING MODE\tDEFAULT'; fi

    claims=$(jq -r '.items[] | [
        .metadata.namespace,
        .metadata.name,
        (.status.phase // "Unknown"),
        (.spec.storageClassName // "-"),
        ((.spec.accessModes // []) | join(",") | gsub("ReadWriteOnce";"RWO") | gsub("ReadWriteMany";"RWX") | gsub("ReadOnlyMany";"ROX")),
        (.status.capacity.storage // .spec.resources.requests.storage // "-")
    ] | @tsv' "$pvcs_f" | sort -k1,1 -k2,2)

    mounts=$(jq -r '
        .items[] |
        .spec.nodeName as $node | .metadata.namespace as $namespace |
        (.spec.volumes[]? | select(.persistentVolumeClaim != null) | .persistentVolumeClaim.claimName) as $claim |
        select($claim != null and $node != null) |
        [$namespace, $claim, $node] | @tsv
    ' "$pods_f" | sort -u)

    subsection_header 'PERSISTENT VOLUME CLAIMS BY NODE'
    while IFS= read -r node; do
        echo -e "     ${ORANGE}>> $node${NC}"
        node_claims=$(awk -F'\t' -v node="$node" '
            NR == FNR { if ($3 == node) mounted[$1 FS $2] = 1; next }
            mounted[$1 FS $2] { print }
        ' <(printf '%s\n' "$mounts") <(printf '%s\n' "$claims"))
        if [[ -z "$node_claims" ]]; then
            empty_state 'No mounted PVCs.'
        else
            print_namespace_table "$node_claims" $'NAME\tSTATUS\tCLASS\tACCESS\tSIZE' '        ' '             '
        fi
    done < <(sorted_nodes)

    local unmounted
    unmounted=$(awk -F'\t' '
        NR == FNR { mounted[$1 FS $2] = 1; next }
        !mounted[$1 FS $2] { print }
    ' <(printf '%s\n' "$mounts") <(printf '%s\n' "$claims"))
    if [[ -n "$unmounted" ]]; then
        subsection_header 'UNMOUNTED PVCs'
        print_namespace_table "$unmounted" $'NAME\tSTATUS\tCLASS\tACCESS\tSIZE'
    fi

    load_resource_optional pv persistentvolumes cluster || true
    local bad_pvs
    bad_pvs=$(jq -r '
        .items[] | select(.status.phase != "Bound") |
        [.metadata.name, (.status.phase // "-"), (.spec.storageClassName // "-"), (.spec.capacity.storage // "-"), (if .spec.claimRef then "\(.spec.claimRef.namespace)/\(.spec.claimRef.name)" else "-" end)] | @tsv
    ' "${CACHE_FILE[pv]}" | sort)
    if [[ -n "$bad_pvs" ]]; then
        subsection_header 'NON-BOUND PERSISTENT VOLUMES'
        print_simple_table "$bad_pvs" $'PV NAME\tSTATUS\tCLASS\tSIZE\tCLAIM REF'
    fi
}

section_addon() {
    section_header "ADDON — ${SECTION_TITLES[addon]}"
    check_kubernetes_connection
    local found_any=false

    if has_api_resource "applications" "argoproj.io"; then
        if load_resource_optional argo_apps applications.argoproj.io namespaced && \
           [[ $(jq '.items | length' "${CACHE_FILE[argo_apps]}") -gt 0 ]]; then
            found_any=true
            subsection_header 'ARGOCD APPLICATIONS'
            local rows bad
            rows=$(jq -r '.items[] | [.metadata.namespace, .metadata.name, (.status.sync.status // "-"), (.status.health.status // "-"), (.spec.destination.namespace // "-")] | @tsv' "${CACHE_FILE[argo_apps]}" | sort)
            print_namespace_table "$rows" $'APPLICATION\tSYNC\tHEALTH\tDEST NS'
            bad=$(jq -r '[.items[] | select(.status.sync.status != "Synced" or .status.health.status != "Healthy")] | length' "${CACHE_FILE[argo_apps]}")
            ((bad > 0)) && record_issue "$bad ArgoCD Application(s) not Synced/Healthy"
        fi
    fi

    if has_api_resource "externalsecrets" "external-secrets.io"; then
        if load_resource_optional eso externalsecrets.external-secrets.io namespaced && \
           [[ $(jq '.items | length' "${CACHE_FILE[eso]}") -gt 0 ]]; then
            found_any=true
            subsection_header 'EXTERNAL SECRETS (ESO)'
            local rows bad
            rows=$(jq -r '
                .items[] |
                ([.status.conditions[]? | select(.type == "Ready") | .status] | first // "Unknown") as $rdy |
                ([.status.conditions[]? | select(.type == "Ready") | .reason] | first // "-") as $rsn |
                [.metadata.namespace, .metadata.name, (.spec.secretStoreRef.name // "-"), $rsn, $rdy] | @tsv
            ' "${CACHE_FILE[eso]}" | sort)
            print_namespace_table "$rows" $'NAME\tSTORE\tSTATUS\tREADY'
            bad=$(jq -r '[.items[] | select((([.status.conditions[]? | select(.type == "Ready") | .status] | first) // "False") != "True")] | length' "${CACHE_FILE[eso]}")
            ((bad > 0)) && record_issue "$bad ExternalSecret(s) not Ready"
        fi
    fi

    if has_api_resource "volumes" "longhorn.io"; then
        if load_resource_optional lh_vols volumes.longhorn.io namespaced && \
           [[ $(jq '.items | length' "${CACHE_FILE[lh_vols]}") -gt 0 ]]; then
            found_any=true
            subsection_header 'LONGHORN VOLUMES'
            local rows bad
            rows=$(jq -r '
                .items[] |
                [
                    (.status.kubernetesStatus.namespace // "-"),
                    (.status.kubernetesStatus.pvcName // .metadata.name),
                    (.status.state // "-"),
                    (.status.robustness // "-"),
                    (.status.currentNodeID // "-"),
                    "\(((.spec.size | tonumber) / 1073741824 * 10 | round) / 10)Gi"
                ] | @tsv
            ' "${CACHE_FILE[lh_vols]}" | sort)
            print_namespace_table "$rows" $'PVC\tSTATE\tROBUSTNESS\tNODE\tSIZE'
            bad=$(jq -r '[.items[] | select(.status.state == "attached" and .status.robustness != "healthy")] | length' "${CACHE_FILE[lh_vols]}")
            ((bad > 0)) && record_issue "$bad Longhorn volume(s) degraded/faulted"
        fi
    fi

    if has_api_resource "certificates" "cert-manager.io"; then
        if load_resource_optional certs certificates.cert-manager.io namespaced && \
           [[ $(jq '.items | length' "${CACHE_FILE[certs]}") -gt 0 ]]; then
            found_any=true
            subsection_header 'CERT-MANAGER CERTIFICATES'
            local rows
            rows=$(jq -r '.items[] | [.metadata.namespace, .metadata.name, ([.status.conditions[]? | select(.type == "Ready") | .status] | first // "Unknown"), (.spec.secretName // "-"), (.status.notAfter // "-")] | @tsv' "${CACHE_FILE[certs]}" | sort)
            print_namespace_table "$rows" $'NAME\tREADY\tSECRET\tEXPIRES'
        fi
    fi

    local kyv_rows=""
    if has_api_resource "validatingpolicies" "policies.kyverno.io"; then
        if load_resource_optional kyv_vp validatingpolicies.policies.kyverno.io cluster; then
            kyv_rows+=$(jq -r '.items[] | ["ValidatingPolicy", .metadata.name, ((.spec.validationActions // ["Audit"]) | join(","))] | @tsv' "${CACHE_FILE[kyv_vp]}")
        fi
    fi
    if has_api_resource "clusterpolicies" "kyverno.io"; then
        if load_resource_optional kyv_cp clusterpolicies.kyverno.io cluster; then
            [[ -n "$kyv_rows" ]] && kyv_rows+=$'\n'
            kyv_rows+=$(jq -r '.items[] | ["ClusterPolicy", .metadata.name, (.spec.validationFailureAction // "Audit")] | @tsv' "${CACHE_FILE[kyv_cp]}")
        fi
    fi
    kyv_rows=$(awk 'NF' <<< "$kyv_rows")
    if [[ -n "$kyv_rows" ]]; then
        found_any=true
        subsection_header 'KYVERNO POLICIES'
        print_simple_table "$kyv_rows" $'KIND\tNAME\tACTION'
    fi

    if has_api_resource "servicemonitors" "monitoring.coreos.com"; then
        if load_resource_optional sm servicemonitors.monitoring.coreos.com namespaced && \
           [[ $(jq '.items | length' "${CACHE_FILE[sm]}") -gt 0 ]]; then
            found_any=true
            subsection_header 'PROMETHEUS SERVICEMONITORS'
            local rows
            rows=$(jq -r '.items | group_by(.metadata.namespace)[] | [.[0].metadata.namespace, (length | tostring)] | @tsv' "${CACHE_FILE[sm]}" | sort)
            print_simple_table "$rows" $'NAMESPACE\tSERVICEMONITORS'
        fi
    fi

    "$found_any" || empty_state 'No recognized platform addon CRDs (ArgoCD, ESO, Longhorn, cert-manager, Kyverno, Prometheus) detected.'
}

section_image() {
    section_header "IMAGE — ${SECTION_TITLES[image]}"
    local nodes_f pods_f node latest_rows
    nodes_f=$(nodes_file)
    pods_f=$(pods_file)

    latest_rows=$(jq -r '
        .items[] | select(.status.phase == "Running") |
        .metadata.namespace as $ns | .metadata.name as $pod |
        (.spec.containers[], .spec.initContainers[]?) |
        select((.image | split("/") | last | endswith(":latest")) or ((.image | split("/") | last | contains(":")) | not)) |
        [$ns, $pod, .name, .image] | @tsv
    ' "$pods_f" | sort -u)
    if [[ -n "$latest_rows" ]]; then
        subsection_header 'RUNNING CONTAINERS USING :latest OR UNTAGGED IMAGES'
        print_namespace_table "$latest_rows" $'POD\tCONTAINER\tIMAGE'
    fi

    subsection_header 'IMAGES BY NODE (SORTED BY SIZE)'
    while IFS= read -r node; do
        local total_gib img_count node_rows
        total_gib=$(jq -r --arg n "$node" '.items[] | select(.metadata.name == $n) | ((([.status.images[]?.sizeBytes // 0] | add // 0) / 1073741824 * 100 | round) / 100)' "$nodes_f")
        img_count=$(jq -r --arg n "$node" '.items[] | select(.metadata.name == $n) | (.status.images // [] | length)' "$nodes_f")
        echo -e "     ${ORANGE}>> $node${NC} ${DIM}(${img_count} images, ${total_gib} GiB cached)${NC}"

        node_rows=$(jq -rn --arg node "$node" --slurpfile nodes "$nodes_f" --slurpfile pods "$pods_f" '
            [
                $pods[0].items[] | select(.spec.nodeName == $node) |
                .metadata.name as $pod |
                ((.spec.containers // []) + (.spec.initContainers // [])) as $specs |
                ((.status.containerStatuses // []) + (.status.initContainerStatuses // [])) as $stats |
                ($specs[] | {ref: .image, pod: $pod}),
                ($stats[] | select(.imageID? != null and .imageID != "") | {ref: .imageID, pod: $pod})
            ] as $refs |
            ($nodes[0].items[] | select(.metadata.name == $node) | .status.images // []) |
            sort_by(-(.sizeBytes // 0))[] |
            (.names // []) as $names |
            (($names | map(select(contains("@") | not)) | first) // ($names | first) // "-") as $disp |
            ([$refs[] | select(.ref as $r | any($names[]; . == $r or (($r | sub("^docker\\.io/library/"; "")) == .) or (. == ("docker.io/library/" + $r)))) | .pod] | unique) as $used_by |
            [
                $disp,
                "\((((.sizeBytes // 0) / 1073741824 * 100 | round) / 100)) GiB",
                (if ($used_by | length) > 0 then
                    ("In use (" + (if ($used_by | length) > 2 then "\($used_by[0]), \($used_by[1]) +\(($used_by|length)-2)" else ($used_by | join(", ")) end) + ")")
                 else "Cached only" end)
            ] | @tsv
        ')
        if [[ -z "$node_rows" ]]; then
            empty_state 'No image inventory reported by kubelet.'
        else
            print_simple_table "$node_rows" $'IMAGE\tSIZE\tSTATUS' '        '
        fi
    done < <(sorted_nodes)
}

section_helm() {
    section_header "HELM — ${SECTION_TITLES[helm]}"
    require_commands jq
    if ! command -v helm >/dev/null 2>&1; then
        empty_state 'Helm is not installed on this client host.'
        return
    fi

    local -a helm_flags=()
    [[ -n "$KUBE_CONFIG" ]] && helm_flags+=(--kubeconfig "$KUBE_CONFIG")
    [[ -n "$KUBE_CONTEXT" ]] && helm_flags+=(--kube-context "$KUBE_CONTEXT")

    local releases repositories
    subsection_header 'RELEASES'
    local -a list_args=("${helm_flags[@]}" -o json)
    if [[ -n "$FILTER_NS" ]]; then list_args+=(-n "$FILTER_NS"); else list_args+=(-A); fi

    if ! releases=$(helm list "${list_args[@]}" 2>/dev/null); then
        warn_msg 'Unable to read Helm releases (check cluster connectivity/RBAC).'
    elif [[ $(jq 'length' <<< "$releases" 2>/dev/null || echo 0) -eq 0 ]]; then
        empty_state 'No Helm releases found.'
    else
        local bad_rel
        bad_rel=$(jq '[.[] | select(.status != "deployed")] | length' <<< "$releases")
        ((bad_rel > 0)) && record_issue "$bad_rel Helm release(s) not in deployed status"
        releases=$(jq -r '.[] | [.namespace, .name, (.revision | tostring), (.updated | split(".")[0] | sub("T"; " ")), .status, .chart, .app_version] | @tsv' <<< "$releases" | sort -k1,1 -k2,2)
        print_namespace_table "$releases" $'NAME\tREVISION\tUPDATED\tSTATUS\tCHART\tAPP VERSION'
    fi

    subsection_header 'REPOSITORIES (CLIENT HOST)'
    if ! repositories=$(helm repo list -o json 2>/dev/null) || [[ $(jq 'length' <<< "$repositories" 2>/dev/null || echo 0) -eq 0 ]]; then
        empty_state 'No Helm repositories configured on this host.'
    else
        repositories=$(jq -r '.[] | [.name, .url] | @tsv' <<< "$repositories" | sort)
        print_simple_table "$repositories" $'NAME\tURL'
    fi
}

section_secret() {
    section_header "SECRET — ${SECTION_TITLES[secret]}"
    local secrets_f data omitted
    secrets_f=$(secrets_file)
    subsection_header 'SECRET METADATA (KEYS ONLY — VALUES NEVER DISPLAYED)'
    if [[ -n "${CACHE_ERR[secrets]:-}" ]]; then
        warn_msg "Cannot read secrets: ${CACHE_ERR[secrets]}"
        return
    fi
    omitted=$(jq -r '[.items[] | select(.type == "kubernetes.io/service-account-token" or (.type | startswith("helm.sh/release")))] | length' "$secrets_f")
    data=$(jq -r --argjson excl "$EXCLUDE_SYSTEM" '
        .items[] |
        select(.type != "kubernetes.io/service-account-token" and (.type | startswith("helm.sh/release") | not)) |
        select($excl == false or .metadata.namespace != "kube-system") |
        [.metadata.namespace, .metadata.name, .type, ((.data // {}) | keys | join(", "))] | @tsv
    ' "$secrets_f" | sort -k1,1 -k2,2)
    if [[ -z "$data" ]]; then
        empty_state 'No application/TLS secrets found.'
    else
        print_namespace_table "$data" $'NAME\tTYPE\tKEYS'
    fi
    ((omitted > 0)) && echo -e "     ${DIM}(Omitted $omitted service-account-token / helm.sh/release secret(s))${NC}"
}

section_system() {
    section_header "SYSTEM — ${SECTION_TITLES[system]} (CLIENT HOST)"
    local os_name cores load1 load5 load15 load_pct ram_used ram_total ram_pct swap_used swap_total swap_pct disk_used disk_total disk_pct uptime_text
    os_name=$(uname -s)
    if command -v nproc >/dev/null 2>&1; then
        cores=$(nproc 2>/dev/null || echo 1)
    elif command -v getconf >/dev/null 2>&1; then
        cores=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)
    elif command -v sysctl >/dev/null 2>&1; then
        cores=$(sysctl -n hw.ncpu 2>/dev/null || echo 1)
    else
        cores=1
    fi
    uptime_text=$(uptime -p 2>/dev/null || uptime 2>/dev/null || echo '-')
    printf "  ${CYAN}%-14s${NC} %s (%s / %s)\n" 'Hostname:' "$(hostname)" "$os_name" "$(uname -m)"
    printf "  ${CYAN}%-14s${NC} %s\n" 'Kernel:' "$(uname -r)"
    printf "  ${CYAN}%-14s${NC} %s\n" 'Uptime:' "$uptime_text"
    printf "  ${CYAN}%-14s${NC} %s cores\n" 'CPU:' "$cores"
    read -r load1 load5 load15 < <(uptime | awk -F'load averages?:' 'NF > 1 {gsub(",", "", $2); print $2}' | awk '{print $1, $2, $3}')
    load1=${load1:-0}; load5=${load5:-0}; load15=${load15:-0}
    load_pct=$(awk -v l="$load1" -v c="$cores" 'BEGIN {if (c < 1) c=1; printf "%d", l * 100 / c}')
    printf "  ${CYAN}%-14s${NC} %s  %s / %s / %s\n" 'Load average:' "$(bar_pct "$load_pct" 20)" "$load1" "$load5" "$load15"

    if command -v free >/dev/null 2>&1; then
        read -r ram_used ram_total ram_pct < <(free -m | awk 'NR == 2 {printf "%d %d %d", $3, $2, ($2 ? $3 * 100 / $2 : 0)}')
        read -r swap_used swap_total swap_pct < <(free -m | awk 'NR == 3 {printf "%d %d %d", $3, $2, ($2 ? $3 * 100 / $2 : 0)}')
        printf "  ${CYAN}%-14s${NC} %s  %s/%s MiB\n" 'Memory:' "$(bar_pct "$ram_pct" 20)" "$ram_used" "$ram_total"
        if ((swap_total > 0)); then
            printf "  ${CYAN}%-14s${NC} %s  %s/%s MiB\n" 'Swap:' "$(bar_pct "$swap_pct" 20)" "$swap_used" "$swap_total"
        else
            printf "  ${CYAN}%-14s${NC} ${GREEN}disabled${NC}\n" 'Swap:'
        fi
    else
        printf "  ${CYAN}%-14s${NC} ${ORANGE}unavailable${NC}\n" 'Memory:'
    fi
    read -r disk_used disk_total disk_pct < <(df -hP / | awk 'NR == 2 {pct=$(NF-1); gsub("%", "", pct); print $(NF-3), $(NF-4), pct}')
    printf "  ${CYAN}%-14s${NC} %s  %s/%s\n" 'Root disk:' "$(bar_pct "$disk_pct" 20)" "$disk_used" "$disk_total"
}

# ======================== STATIC LEGENDS ========================
legend_item() { printf "  ${CYAN}%-22s${NC} %s\n" "$1" "$2"; }

explain_health() {
    subsection_header 'HEALTH LEGEND'
    legend_item 'Nodes Ready' 'Nodes whose Ready condition is True.'
    legend_item 'Healthy Pods' 'Succeeded pods, or Running pods with ALL containers Ready=True.'
    legend_item 'Problem Pods' 'Terminating, Pending/Failed, waiting errors, or Running with NotReady containers.'
    legend_item 'OOMKilled Containers' 'Containers whose current or last termination reason was OOMKilled.'
    legend_item 'APIServices Ready' 'Aggregated Kubernetes API groups reporting Available=True.'
}
explain_resource() {
    subsection_header 'RESOURCE LEGEND'
    legend_item 'NODE ALLOCATION' 'Effective pod requests & limits summed from K8s API (no metrics-server needed).'
    legend_item 'MISSING LIMITS' 'Running containers missing CPU/memory requests or limits.'
    legend_item 'LIVE METRICS' 'Auto-uses Metrics API if installed, else auto-discovers Prometheus proxy.'
    legend_item 'MEM > 80% / THROTTLE' 'Catches cgroup memory thrashing (Anon+PageCache) and CPU CFS throttling.'
}
explain_event() {
    subsection_header 'EVENT LEGEND'
    legend_item 'WARNING EVENTS' 'Recent non-Normal cluster events sorted newest-first (last 25).'
    legend_item 'LAST TERMINATED' 'Abnormal container exit reasons (OOMKilled, Error, Unknown) & exit codes.'
}
explain_object() {
    subsection_header 'OBJECT LEGEND'
    legend_item 'STATUS' 'Node Ready state and SchedulingDisabled (cordoned) status.'
    legend_item 'PRESSURE / TAINTS' 'Active Memory/Disk/PID/Network pressure conditions and node taints.'
    legend_item '<unscheduled>' 'Pending pods not yet bound to any node.'
}
explain_workload() {
    subsection_header 'WORKLOAD LEGEND'
    legend_item 'DESIRED / READY' 'Spec replicas vs currently ready replicas.'
    legend_item 'CRONJOBS / JOBS' 'Scheduled CronJobs and currently active or failed Jobs.'
    legend_item 'HPA / PDB' 'Autoscaler ranges and PodDisruptionBudget disruption allowances.'
}
explain_network() {
    subsection_header 'NETWORK LEGEND'
    legend_item 'READY EPs' 'Unique ready addresses from discovery.k8s.io/v1 EndpointSlices.'
    legend_item '0 READY ENDPOINTS' 'Selector-based Services with zero Ready endpoints (likely 503 source).'
    legend_item 'INGRESS / NETPOL' 'Ingress hosts/TLS/LB address and NetworkPolicy counts per namespace.'
}
explain_storage() {
    subsection_header 'STORAGE LEGEND'
    legend_item 'STORAGE CLASSES' 'Cluster provisioners, reclaim policies, binding modes, and default class.'
    legend_item 'MOUNTED PVCs' 'PVCs mounted by pods on each node (supports RWX multi-node mounts).'
    legend_item 'NON-BOUND PVs' 'PersistentVolumes in Released, Available, or Failed state.'
}
explain_addon() {
    subsection_header 'ADDON LEGEND'
    legend_item 'AUTO-DETECTED CRDs' 'Only queries ecosystem CRDs present in cluster api-resources (no errors if absent).'
    legend_item 'SUPPORTED ADDONS' 'ArgoCD, External Secrets (ESO), Longhorn, cert-manager, Kyverno, ServiceMonitors.'
}
explain_image() {
    subsection_header 'IMAGE LEGEND'
    legend_item ':latest / UNTAGGED' 'Running containers without immutable image tags.'
    legend_item 'In use / Cached only' 'Matches all kubelet image names & digests against running pod specs/imageIDs.'
}
explain_helm() {
    subsection_header 'HELM LEGEND'
    legend_item 'RELEASES' 'Installed Helm charts in the selected context/namespace; flags non-deployed.'
    legend_item 'REPOSITORIES' 'Helm repositories configured on this client host.'
}
explain_secret() {
    subsection_header 'SECRET LEGEND'
    legend_item 'KEYS ONLY' 'Prints secret types and key names; secret values are never read or printed.'
    legend_item 'OMITTED' 'Service-account tokens and Helm release metadata secrets are counted only.'
}
explain_system() {
    subsection_header 'SYSTEM LEGEND'
    legend_item 'CLIENT HOST' 'CPU, load average, RAM, swap, and root disk of the machine running this script.'
}

run_section() { "section_$1"; }
run_explanation() { section_header "EXPLAIN — ${SECTION_TITLES[$1]}"; "explain_$1"; }

# ======================== MAIN & ARG PARSER ========================
main() {
    local action="" target=""
    local -a positional=()

    while (($# > 0)); do
        case "$1" in
            -h|--help|help)
                [[ ${#positional[@]} -eq 0 ]] || die 'Help does not accept additional arguments.'
                usage
                return 0
                ;;
            -n|--namespace)
                [[ -n "${2:-}" ]] || die "Option $1 requires a namespace."
                FILTER_NS="$2"
                shift 2
                ;;
            --context)
                [[ -n "${2:-}" ]] || die "Option $1 requires a context name."
                KUBE_CONTEXT="$2"
                shift 2
                ;;
            --kubeconfig)
                [[ -n "${2:-}" ]] || die "Option $1 requires a file path."
                KUBE_CONFIG="$2"
                shift 2
                ;;
            --exclude-system)
                EXCLUDE_SYSTEM=true
                shift
                ;;
            --include-system)
                EXCLUDE_SYSTEM=false
                shift
                ;;
            --prometheus)
                [[ -n "${2:-}" ]] || die "Option $1 requires <namespace>/<service>:<port>."
                [[ "$2" == */*:* ]] || die "--prometheus must be formatted as <namespace>/<service>:<port>."
                PROM_OVERRIDE="$2"
                shift 2
                ;;
            --timeout)
                [[ -n "${2:-}" ]] || die "Option $1 requires a duration (e.g. 15s)."
                KCTL_TIMEOUT="$2"
                shift 2
                ;;
            --strict)
                STRICT_MODE=true
                shift
                ;;
            --no-color)
                DISABLE_COLOR=true
                shift
                ;;
            -A|--all)
                positional+=("$1")
                shift
                ;;
            -*)
                die "Unknown option: $1 (use './${SCRIPT_NAME} --help' for usage)"
                ;;
            *)
                positional+=("$1")
                shift
                ;;
        esac
    done

    if [[ ! -t 1 || -n "${NO_COLOR:-}" || "$DISABLE_COLOR" == true ]]; then
        disable_colors
    fi

    action="${positional[0]:-}"
    target="${positional[1]:-}"

    case "$action" in
        '')
            usage
            exit 1
            ;;
        list)
            [[ ${#positional[@]} -eq 1 ]] || die "'list' does not accept additional arguments."
            list_sections
            ;;
        get)
            [[ ${#positional[@]} -eq 2 ]] || die "Use 'get' with --all, -A, or a comma-separated section list."
            case "$target" in
                --all|-A) select_all_sections ;;
                *) validate_sections "$target" ;;
            esac
            local needs_banner=false section
            for section in "${SELECTED_SECTIONS[@]}"; do
                [[ "$section" != system ]] && needs_banner=true && break
            done
            "$needs_banner" && print_cluster_banner
            for section in "${SELECTED_SECTIONS[@]}"; do
                run_section "$section"
            done
            if "$needs_banner"; then
                echo ""
                if ((CRITICAL_ISSUES == 0)); then
                    echo -e "${GREEN}${BOLD}[VERDICT] Cluster check passed: 0 critical issues detected.${NC}"
                else
                    echo -e "${RED}${BOLD}[VERDICT] Cluster check detected ${CRITICAL_ISSUES} issue(s):${NC}"
                    local item
                    for item in "${ISSUE_LIST[@]}"; do
                        echo -e "  ${RED}-${NC} $item"
                    done
                    if "$STRICT_MODE"; then
                        exit 2
                    fi
                fi
            fi
            ;;
        explain)
            [[ ${#positional[@]} -eq 2 ]] || die "Use 'explain' with --all, -A, or a comma-separated section list."
            case "$target" in
                --all|-A) select_all_sections ;;
                *) validate_sections "$target" ;;
            esac
            local section
            for section in "${SELECTED_SECTIONS[@]}"; do
                run_explanation "$section"
            done
            ;;
        *)
            die "Unknown command: $action. Run './${SCRIPT_NAME} --help' for usage."
            ;;
    esac
}

main "$@"
