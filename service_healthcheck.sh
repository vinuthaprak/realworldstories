#!/usr/bin/env bash
# =============================================================================
# service_healthcheck.sh 
#
# Parallel health checker for a list of services (HTTP endpoints, TCP ports,
# systemd units, or K8s deployments). Designed for:
#   - Pre-deployment validation gates
#   - On-call runbook automation
#   - SLO-based availability checks
#
# Features:
#   - Parallel checks (configurable workers) for fast execution
#   - HTTP: checks status code, response time, optional body pattern
#   - TCP: port reachability check
#   - Systemd: unit active state
#   - Kubernetes: deployment ready replicas vs desired
#   - Per-check timeout and retry logic
#   - Structured JSON or table output
#   - Exit non-zero if any check fails
#   - Services defined via config file or inline args
#
# Usage:
#   ./service_healthcheck.sh [OPTIONS] [config_file]
#
# Options:
#   -w <N>       Parallel workers            (default: 10)
#   -t <secs>    Timeout per check           (default: 5)
#   -r <N>       Retries on failure          (default: 2)
#   -d <ms>      Delay between retries (ms)  (default: 500)
#   -j           JSON output
#   -q           Quiet: only show failures
#   -n <ns>      Kubernetes namespace        (default: default)
#   -h           Help
#
# Config file format (one service per line):
#   # Comment
#   http  api-gateway         https://api.example.com/health       200
#   http  payment-svc         https://pay.example.com/health       200  '"'"'{"status":"ok"}'"'"'
#   tcp   postgres             db.internal:5432
#   tcp   redis                cache.internal:6379
#   svc   nginx                nginx                                # systemd unit
#   k8s   user-service         user-service                        # K8s deployment name
#
# Inline example (no config file):
#   ./service_healthcheck.sh -j <<< "http api https://api.example.com/health 200"
# =============================================================================
set -euo pipefail
IFS=$'\n\t'

# ── Defaults ──────────────────────────────────────────────────────────────────
readonly SCRIPT_NAME="$(basename "$0")"
WORKERS=10
TIMEOUT=5
RETRIES=2
RETRY_DELAY_MS=500
JSON_OUTPUT=false
QUIET=false
K8S_NAMESPACE="default"
CONFIG_FILE=""

# ── Colours ───────────────────────────────────────────────────────────────────
if [[ -t 1 ]]; then
    RED='\033[0;31m'; YELLOW='\033[1;33m'; GREEN='\033[0;32m'
    CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'
else
    RED=''; YELLOW=''; GREEN=''; CYAN=''; BOLD=''; RESET=''
fi

# ── Temp dir & cleanup ────────────────────────────────────────────────────────
TMPDIR_WORK=""
cleanup() {
    local code=$?
    [[ -n "${TMPDIR_WORK:-}" && -d "${TMPDIR_WORK:-}" ]] && rm -rf "$TMPDIR_WORK"
    exit "$code"
}
trap cleanup EXIT INT TERM

# ── Usage ─────────────────────────────────────────────────────────────────────
usage() {
    grep '^#' "$0" | grep -v '^#!/' | sed 's/^# \{0,1\}//'
    exit "${1:-0}"
}

# ── Arg parsing ───────────────────────────────────────────────────────────────
parse_args() {
    while getopts ":w:t:r:d:n:jqh" opt; do
        case "$opt" in
            w) WORKERS="$OPTARG" ;;
            t) TIMEOUT="$OPTARG" ;;
            r) RETRIES="$OPTARG" ;;
            d) RETRY_DELAY_MS="$OPTARG" ;;
            n) K8S_NAMESPACE="$OPTARG" ;;
            j) JSON_OUTPUT=true ;;
            q) QUIET=true ;;
            h) usage 0 ;;
            :) echo "Option -$OPTARG requires an argument" >&2; usage 1 ;;
            \?) echo "Unknown option: -$OPTARG" >&2; usage 1 ;;
        esac
    done
    shift $((OPTIND - 1))
    # IMPORTANT: use `if` not `&&` with `set -e` — short-circuit false exits the script
    if [[ $# -gt 0 ]]; then CONFIG_FILE="$1"; fi
}

# ── Millisecond sleep (portable) ──────────────────────────────────────────────
sleep_ms() {
    local ms="$1"
    sleep "$(awk "BEGIN{printf \"%.3f\", ${ms}/1000}")"
}

# ── HTTP health check ─────────────────────────────────────────────────────────
# Returns: status_code|response_time_ms|body_match (1=ok,0=fail,-=skip)
check_http() {
    local url="$1" expected_code="${2:-200}" body_pattern="${3:-}"

    local http_code elapsed body
    local start_ms
    start_ms=$(date +%s%3N 2>/dev/null || date +%s)

    # curl: -s silent, -o capture body, -w write-out, --max-time timeout
    # -L follow redirects, -k allow self-signed (configurable in prod)
    local tmp_body
    tmp_body="${TMPDIR_WORK}/body_$$_${RANDOM}"

    http_code=$(curl -sS -L \
        --max-time "$TIMEOUT" \
        --connect-timeout "$(( TIMEOUT / 2 + 1 ))" \
        -o "$tmp_body" \
        -w "%{http_code}" \
        --retry 0 \
        "${url}" 2>/dev/null) || http_code="000"

    local end_ms
    end_ms=$(date +%s%3N 2>/dev/null || date +%s)
    elapsed=$(( end_ms - start_ms ))

    body=""
    [[ -f "$tmp_body" ]] && body=$(cat "$tmp_body" 2>/dev/null) && rm -f "$tmp_body"

    # Status code check
    [[ "$http_code" != "$expected_code" ]] && \
        echo "${http_code}|${elapsed}|-|Expected ${expected_code} got ${http_code}" && return 1

    # Body pattern check (optional)
    local body_match="-"
    if [[ -n "$body_pattern" ]]; then
        if echo "$body" | grep -q "$body_pattern" 2>/dev/null; then
            body_match="1"
        else
            echo "${http_code}|${elapsed}|0|Body did not match pattern '${body_pattern}'"
            return 1
        fi
    fi

    echo "${http_code}|${elapsed}|${body_match}|"
    return 0
}

# ── TCP health check ──────────────────────────────────────────────────────────
check_tcp() {
    local host_port="$1"
    local host port
    host=$(echo "$host_port" | cut -d: -f1)
    port=$(echo "$host_port" | cut -d: -f2)

    local start_ms end_ms elapsed
    start_ms=$(date +%s%3N 2>/dev/null || date +%s)

    # Use /dev/tcp bash built-in or nc as fallback
    if timeout "$TIMEOUT" bash -c "echo >/dev/tcp/${host}/${port}" 2>/dev/null; then
        end_ms=$(date +%s%3N 2>/dev/null || date +%s)
        elapsed=$(( end_ms - start_ms ))
        echo "OPEN|${elapsed}|-|"
        return 0
    elif nc -z -w "$TIMEOUT" "$host" "$port" 2>/dev/null; then
        end_ms=$(date +%s%3N 2>/dev/null || date +%s)
        elapsed=$(( end_ms - start_ms ))
        echo "OPEN|${elapsed}|-|"
        return 0
    else
        end_ms=$(date +%s%3N 2>/dev/null || date +%s)
        elapsed=$(( end_ms - start_ms ))
        echo "CLOSED|${elapsed}|-|Port ${port} on ${host} unreachable"
        return 1
    fi
}

# ── Systemd service check ─────────────────────────────────────────────────────
check_systemd() {
    local unit="$1"
    local state
    state=$(systemctl is-active "$unit" 2>/dev/null || echo "unknown")

    if [[ "$state" == "active" ]]; then
        echo "active|-|-|"
        return 0
    else
        echo "${state}|-|-|Unit is ${state}"
        return 1
    fi
}

# ── Kubernetes deployment check ───────────────────────────────────────────────
check_k8s() {
    local deployment="$1"

    if ! command -v kubectl &>/dev/null; then
        echo "N/A|-|-|kubectl not found"
        return 1
    fi

    local ready desired
    ready=$(kubectl get deployment "$deployment" \
        -n "$K8S_NAMESPACE" \
        -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo "0")
    desired=$(kubectl get deployment "$deployment" \
        -n "$K8S_NAMESPACE" \
        -o jsonpath='{.spec.replicas}' 2>/dev/null || echo "0")

    # Handle null/empty (no pods yet)
    ready="${ready:-0}"
    desired="${desired:-0}"

    if [[ "$desired" -gt 0 && "$ready" -ge "$desired" ]]; then
        echo "${ready}/${desired}|-|-|"
        return 0
    else
        echo "${ready}/${desired}|-|-|Only ${ready}/${desired} replicas ready"
        return 1
    fi
}

# ── Single service check with retry ──────────────────────────────────────────
# Writes result file: <tmpdir>/<name>.result
# Result file format: NAME|TYPE|TARGET|STATUS|DETAIL|ELAPSED|ATTEMPTS
run_check() {
    local type="$1" name="$2" target="$3"
    shift 3
    local extra_args=("$@")

    local attempt=0 success=false
    local detail="" status="" elapsed=0

    while [[ $attempt -le $RETRIES ]]; do
        (( attempt++ )) || true

        local result rc
        rc=0
        case "$type" in
            http)
                result=$(check_http "$target" "${extra_args[0]:-200}" "${extra_args[1]:-}") || rc=$?
                ;;
            tcp)
                result=$(check_tcp "$target") || rc=$?
                ;;
            svc)
                result=$(check_systemd "$target") || rc=$?
                ;;
            k8s)
                result=$(check_k8s "$target") || rc=$?
                ;;
            *)
                result="UNKNOWN|-|-|Unsupported check type: ${type}"
                rc=1
                ;;
        esac

        status=$(echo "$result" | cut -d'|' -f1)
        elapsed=$(echo "$result" | cut -d'|' -f2)
        detail=$(echo "$result" | cut -d'|' -f4)

        if [[ $rc -eq 0 ]]; then
            success=true
            break
        fi

        [[ $attempt -le $RETRIES ]] && sleep_ms "$RETRY_DELAY_MS"
    done

    local final_status
    $success && final_status="HEALTHY" || final_status="UNHEALTHY"

    # Write result atomically
    echo "${name}|${type}|${target}|${final_status}|${status}|${detail}|${elapsed:-0}|${attempt}" \
        > "${TMPDIR_WORK}/${name//\//_}.result"
}
export -f run_check check_http check_tcp check_systemd check_k8s sleep_ms
export TMPDIR_WORK TIMEOUT RETRIES RETRY_DELAY_MS K8S_NAMESPACE

# ── Load config ───────────────────────────────────────────────────────────────
load_config() {
    local file="$1"
    # Returns lines: type|name|target|[extra...]
    grep -v '^[[:space:]]*#' "$file" 2>/dev/null \
        | grep -v '^[[:space:]]*$' \
        | awk '{
            type=$1; name=$2; target=$3
            extra=""
            if (NF > 3) { for(i=4;i<=NF;i++) extra=extra" "$i }
            printf "%s|%s|%s|%s\n", type, name, target, extra
        }'
}

# ── Run all checks in parallel ─────────────────────────────────────────────────
run_all_checks() {
    local -a check_args=("$@")
    local total=${#check_args[@]}
    local pids=()
    local active=0

    for entry in "${check_args[@]}"; do
        IFS='|' read -r type name target extra <<< "$entry"
        IFS=$'\n\t'

        # Parse extra args (space-separated)
        local -a ea=()
        [[ -n "$extra" ]] && IFS=' ' read -ra ea <<< "$extra" && IFS=$'\n\t'

        # Wait for a slot if at max workers
        while [[ ${#pids[@]} -ge $WORKERS ]]; do
            local new_pids=()
            for pid in "${pids[@]}"; do
                if kill -0 "$pid" 2>/dev/null; then
                    new_pids+=("$pid")
                fi
            done
            pids=("${new_pids[@]+"${new_pids[@]}"}")
            [[ ${#pids[@]} -ge $WORKERS ]] && sleep 0.1
        done

        # Launch check in background
        (run_check "$type" "$name" "$target" "${ea[@]+"${ea[@]}"}") &
        pids+=($!)
    done

    # Wait for all remaining
    wait "${pids[@]+"${pids[@]}"}" 2>/dev/null || true
}

# ── Collect and display results ────────────────────────────────────────────────
collect_results() {
    local -a result_rows=()
    local healthy=0 unhealthy=0

    # Read all result files
    for f in "${TMPDIR_WORK}"/*.result; do
        [[ -f "$f" ]] || continue
        result_rows+=("$(cat "$f")")
    done

    # Sort by name
    IFS=$'\n' result_rows=($(printf '%s\n' "${result_rows[@]}" | sort -t'|' -k1))
    IFS=$'\n\t'

    for row in "${result_rows[@]}"; do
        IFS='|' read -r name type target final status detail elapsed attempts <<< "$row"
        IFS=$'\n\t'
        if [[ "$final" == "HEALTHY" ]]; then (( healthy++ )) || true; else (( unhealthy++ )) || true; fi
    done

    # Pass counts FIRST so print functions can read them as $1/$2, then rows as remaining "$@"
    if $JSON_OUTPUT; then
        print_json_results "$healthy" "$unhealthy" "${result_rows[@]+"${result_rows[@]}"}"
    else
        print_table_results "$healthy" "$unhealthy" "${result_rows[@]+"${result_rows[@]}"}"
    fi

    [[ "$unhealthy" -eq 0 ]] && return 0 || return 1
}

# ── Table output ──────────────────────────────────────────────────────────────
print_table_results() {
    local -a rows=()
    local healthy="$1" unhealthy="$2"
    shift 2
    rows=("$@")

    local now
    now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    local total=$(( healthy + unhealthy ))

    echo
    echo -e "${BOLD}Service Health Report — ${now}${RESET}"
    echo -e "Total: ${total}  |  ${GREEN}Healthy: ${healthy}${RESET}  |  ${RED}Unhealthy: ${unhealthy}${RESET}"
    echo
    printf "${BOLD}%-28s %-6s %-30s %-12s %8s %6s %s${RESET}\n" \
        "Service" "Type" "Target" "Status" "Response" "Tries" "Detail"
    printf '%0.s─' {1..110}; echo

    for row in "${rows[@]}"; do
        IFS='|' read -r name type target final status detail elapsed attempts <<< "$row"
        IFS=$'\n\t'

        $QUIET && [[ "$final" == "HEALTHY" ]] && continue

        local col
        [[ "$final" == "HEALTHY" ]] && col=$GREEN || col=$RED

        # Truncate long fields
        local short_target short_detail
        short_target="${target:0:28}"
        short_detail="${detail:0:35}"

        printf "${col}%-28s %-6s %-30s %-12s %7dms %6s %s${RESET}\n" \
            "${name:0:28}" "$type" "$short_target" "$final ($status)" \
            "${elapsed:-0}" "$attempts" "$short_detail"
    done

    echo
    if [[ "$unhealthy" -gt 0 ]]; then
        echo -e "${RED}${BOLD}!! ${unhealthy}/${total} services UNHEALTHY !!${RESET}"
    else
        echo -e "${GREEN}All ${total} services healthy.${RESET}"
    fi
    echo
}

# ── JSON output ───────────────────────────────────────────────────────────────
print_json_results() {
    local -a rows=()
    local healthy="$1" unhealthy="$2"
    shift 2
    rows=("$@")

    local now
    now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    local overall
    [[ "$unhealthy" -eq 0 ]] && overall="HEALTHY" || overall="UNHEALTHY"

    local svc_json=()
    for row in "${rows[@]}"; do
        IFS='|' read -r name type target final status detail elapsed attempts <<< "$row"
        IFS=$'\n\t'
        detail=$(echo "$detail" | sed 's/"/\\"/g')
        svc_json+=("{\"name\":\"${name}\",\"type\":\"${type}\",\"target\":\"${target}\",\"status\":\"${final}\",\"detail\":\"${status}\",\"message\":\"${detail}\",\"response_ms\":${elapsed:-0},\"attempts\":${attempts}}")
    done

    local svc_array
    IFS=',' svc_array="${svc_json[*]:-}"
    IFS=$'\n\t'

    cat <<EOF
{
  "checked_at": "${now}",
  "overall": "${overall}",
  "summary": {
    "total": $((healthy + unhealthy)),
    "healthy": ${healthy},
    "unhealthy": ${unhealthy}
  },
  "services": [${svc_array}]
}
EOF
}

# ── Default built-in demo config (used when no config file given) ──────────────
default_checks() {
    cat <<'EOF'
http  google-dns    https://dns.google/resolve?name=example.com&type=A    200
http  cloudflare    https://1.1.1.1/dns-query?name=example.com&type=A     200
tcp   dns-udp-8888  8.8.8.8:53
EOF
}

# ── Main ──────────────────────────────────────────────────────────────────────
main() {
    parse_args "$@"

    TMPDIR_WORK=$(mktemp -d)

    # Load checks from file, stdin, or use default demo
    local -a checks=()
    local config_data=""

    if [[ -n "$CONFIG_FILE" ]]; then
        [[ -f "$CONFIG_FILE" ]] || { echo "Config file not found: $CONFIG_FILE" >&2; exit 1; }
        config_data=$(load_config "$CONFIG_FILE")
    elif [[ ! -t 0 ]]; then
        # Reading from stdin / heredoc
        config_data=$(cat /dev/stdin | grep -v '^[[:space:]]*#' | grep -v '^[[:space:]]*$' | \
            awk '{type=$1;name=$2;target=$3;extra="";if(NF>3){for(i=4;i<=NF;i++)extra=extra" "$i};printf "%s|%s|%s|%s\n",type,name,target,extra}')
    else
        echo "No config file provided. Running built-in demo checks..." >&2
        config_data=$(default_checks | grep -v '^#' | grep -v '^$' | \
            awk '{type=$1;name=$2;target=$3;extra="";if(NF>3){for(i=4;i<=NF;i++)extra=extra" "$i};printf "%s|%s|%s|%s\n",type,name,target,extra}')
    fi

    # Convert to array
    while IFS= read -r line; do
        [[ -n "$line" ]] && checks+=("$line")
    done <<< "$config_data"

    if [[ ${#checks[@]} -eq 0 ]]; then
        echo "No checks to run." >&2
        exit 0
    fi

    echo "Running ${#checks[@]} health checks (workers=${WORKERS}, timeout=${TIMEOUT}s, retries=${RETRIES})..." >&2

    run_all_checks "${checks[@]}"
    collect_results
}

main "$@"
