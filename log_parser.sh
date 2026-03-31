#!/usr/bin/env bash
# =============================================================================
# log_parser.sh 
#
# Parses application log files to produce:
#   - Per-level counts (ERROR, WARN, INFO)
#   - Error rate % over total lines
#   - Top N error patterns (deduped, ranked by frequency)
#   - Timeline of errors per minute (spike detection)
#   - Exit non-zero if error rate exceeds a threshold
#
# Usage:
#   ./log_parser.sh [OPTIONS] <logfile>
#
# Options:
#   -n <N>         Top N error patterns to show  (default: 10)
#   -t <threshold> Error rate % to trigger alert  (default: 5)
#   -w <minutes>   Time window for spike detection (default: 5)
#   -f <pattern>   Filter: only lines matching this pattern (optional)
#   -j             Output JSON instead of human-readable
#   -h             Show this help
#
# Example:
#   ./log_parser.sh -n 20 -t 2 /var/log/app/service.log
#   ./log_parser.sh -j /var/log/app/service.log | jq '.error_rate'
#
# Log format supported (common patterns):
#   2026-03-30T14:22:01.123Z [ERROR] com.example.Service - Connection refused
#   2026-03-30 14:22:01 ERROR some.module - Timeout after 30s
#   [2026-03-30 14:22:01] [WARN] message here
# =============================================================================
set -euo pipefail
IFS=$'\n\t'

# ── Constants ────────────────────────────────────────────────────────────────
readonly SCRIPT_NAME="$(basename "$0")"
readonly VERSION="1.0.0"

# ── Defaults ─────────────────────────────────────────────────────────────────
TOP_N=10
ERROR_THRESHOLD=5      # percent
SPIKE_WINDOW=5         # minutes
FILTER_PATTERN=""
JSON_OUTPUT=false
LOGFILE=""

# ── Colour codes (disabled when not a terminal) ──────────────────────────────
if [[ -t 1 ]]; then
    RED='\033[0;31m'; YELLOW='\033[1;33m'; GREEN='\033[0;32m'
    BLUE='\033[0;34m'; BOLD='\033[1m'; RESET='\033[0m'
else
    RED=''; YELLOW=''; GREEN=''; BLUE=''; BOLD=''; RESET=''
fi

# ── Logging ──────────────────────────────────────────────────────────────────
log_info()  { echo -e "${BLUE}[INFO]${RESET}  $*" >&2; }
log_warn()  { echo -e "${YELLOW}[WARN]${RESET}  $*" >&2; }
log_error() { echo -e "${RED}[ERROR]${RESET} $*" >&2; }

# ── Cleanup ──────────────────────────────────────────────────────────────────
TMPDIR_WORK=""
cleanup() {
    local exit_code=$?
    [[ -n "$TMPDIR_WORK" && -d "$TMPDIR_WORK" ]] && rm -rf "$TMPDIR_WORK"
    exit "$exit_code"
}
trap cleanup EXIT INT TERM

# ── Usage ─────────────────────────────────────────────────────────────────────
usage() {
    grep '^#' "$0" | grep -v '^#!/' | sed 's/^# \{0,1\}//'
    exit "${1:-0}"
}

# ── Argument parsing ──────────────────────────────────────────────────────────
parse_args() {
    while getopts ":n:t:w:f:jh" opt; do
        case "$opt" in
            n) TOP_N="$OPTARG" ;;
            t) ERROR_THRESHOLD="$OPTARG" ;;
            w) SPIKE_WINDOW="$OPTARG" ;;
            f) FILTER_PATTERN="$OPTARG" ;;
            j) JSON_OUTPUT=true ;;
            h) usage 0 ;;
            :) log_error "Option -$OPTARG requires an argument"; usage 1 ;;
            \?) log_error "Unknown option: -$OPTARG"; usage 1 ;;
        esac
    done
    shift $((OPTIND - 1))

    [[ $# -eq 0 ]] && { log_error "No logfile specified."; usage 1; }
    LOGFILE="$1"
    [[ -f "$LOGFILE" ]] || { log_error "File not found: $LOGFILE"; exit 1; }
    [[ -r "$LOGFILE" ]] || { log_error "File not readable: $LOGFILE"; exit 1; }
}

# ── Normalise log lines to consistent format ──────────────────────────────────
# Output: LEVEL|timestamp_minute|rest_of_message
normalise_log() {
    local file="$1"
    local filter="${2:-}"

    # Apply optional grep filter first
    local input
    if [[ -n "$filter" ]]; then
        input=$(grep -i "$filter" "$file" 2>/dev/null || true)
    else
        input=$(cat "$file")
    fi

    # Normalise multiple timestamp formats to LEVEL|YYYY-MM-DDTHH:MM|message
    # Handles: ISO8601, space-separated date+time, bracketed timestamps
    echo "$input" | awk '
    {
        level = "UNKNOWN"
        ts    = "0000-00-00T00:00"
        msg   = $0

        # Extract log level
        if      ($0 ~ /\[?ERROR\]?/)  level = "ERROR"
        else if ($0 ~ /\[?WARN\]?/)   level = "WARN"
        else if ($0 ~ /\[?INFO\]?/)   level = "INFO"
        else if ($0 ~ /\[?DEBUG\]?/)  level = "DEBUG"
        else if ($0 ~ /\[?FATAL\]?/)  level = "FATAL"
        else if ($0 ~ /\[?CRITICAL\]?/) level = "CRITICAL"

        # Extract timestamp (first token that looks like YYYY-MM-DD[T ]HH:MM)
        if (match($0, /[0-9]{4}-[0-9]{2}-[0-9]{2}[T ][0-9]{2}:[0-9]{2}/)) {
            ts = substr($0, RSTART, RLENGTH)
            gsub(/ /, "T", ts)
        }

        # Strip timestamp + level from message for pattern analysis
        # Remove leading date/time/level tokens
        msg = $0
        gsub(/^[[:space:]]*(\[[^\]]+\][[:space:]]*)+/, "", msg)
        gsub(/^[[:space:]]*[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9][T ][0-9][0-9]:[0-9][0-9]:[0-9][0-9][.Z0-9]*[[:space:]]*/, "", msg)
        gsub(/^[[:space:]]*(FATAL|CRITICAL|ERROR|WARN|INFO|DEBUG)[[:space:]]*/, "", msg)
        gsub(/^[[:space:]]*[-–|:]+[[:space:]]*/, "", msg)

        printf "%s|%s|%s\n", level, ts, msg
    }'
}

# ── Core analysis ─────────────────────────────────────────────────────────────
analyse() {
    local normalised_data="$1"

    # Line counts per level
    local total error warn info debug fatal other
    total=$(echo "$normalised_data" | wc -l | tr -d ' ')
    error=$(echo "$normalised_data" | awk -F'|' '$1=="ERROR"'  | wc -l | tr -d ' ')
    fatal=$(echo "$normalised_data" | awk -F'|' '$1=="FATAL" || $1=="CRITICAL"' | wc -l | tr -d ' ')
    warn=$(echo  "$normalised_data" | awk -F'|' '$1=="WARN"'   | wc -l | tr -d ' ')
    info=$(echo  "$normalised_data" | awk -F'|' '$1=="INFO"'   | wc -l | tr -d ' ')
    debug=$(echo "$normalised_data" | awk -F'|' '$1=="DEBUG"'  | wc -l | tr -d ' ')
    other=$(echo "$normalised_data" | awk -F'|' '$1=="UNKNOWN"' | wc -l | tr -d ' ')

    local total_errors=$(( error + fatal ))
    local error_rate=0
    [[ "$total" -gt 0 ]] && \
        error_rate=$(awk "BEGIN{printf \"%.2f\", (${total_errors}/${total})*100}")

    # Top N error patterns — strip variable parts (IDs, IPs, numbers) for grouping
    local top_errors
    top_errors=$(echo "$normalised_data" \
        | awk -F'|' '$1=="ERROR" || $1=="FATAL" || $1=="CRITICAL" {print $3}' \
        | awk '{
            # Normalise: replace UUIDs, IPs, numbers, hex with placeholders
            gsub(/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/, "<UUID>")
            gsub(/[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}(:[0-9]+)?/, "<IP>")
            gsub(/0x[0-9a-fA-F]+/, "<HEX>")
            gsub(/\b[0-9]{5,}\b/, "<NUM>")
            # Trim to first 120 chars to avoid huge pattern lines
            print substr($0, 1, 120)
          }' \
        | sort | uniq -c | sort -rn | head -"${TOP_N}")

    # Error timeline — count errors per minute bucket
    local timeline
    timeline=$(echo "$normalised_data" \
        | awk -F'|' '$1=="ERROR" || $1=="FATAL" {print $2}' \
        | sort | uniq -c | sort -k2 \
        | awk '{printf "%s %s\n", $2, $1}')

    # Spike detection — find minute buckets with unusually high counts
    local avg_per_min spike_threshold spikes
    avg_per_min=$(echo "$timeline" | awk '{sum+=$2; n++} END{if(n>0) printf "%.1f", sum/n; else print 0}')
    spike_threshold=$(awk "BEGIN{printf \"%d\", ${avg_per_min:-0} * 3}")
    spikes=$(echo "$timeline" \
        | awk -v thresh="${spike_threshold}" '$2 > thresh {print $1, "→", $2, "errors (spike!)"}')

    # Assemble result as associative data
    echo "TOTAL=$total"
    echo "ERROR=$error"
    echo "FATAL=$fatal"
    echo "WARN=$warn"
    echo "INFO=$info"
    echo "DEBUG=$debug"
    echo "OTHER=$other"
    echo "TOTAL_ERRORS=$total_errors"
    echo "ERROR_RATE=$error_rate"
    echo "AVG_PER_MIN=${avg_per_min:-0}"
    echo "---TOP_ERRORS---"
    echo "$top_errors"
    echo "---TIMELINE---"
    echo "$timeline"
    echo "---SPIKES---"
    echo "${spikes:-none}"
}

# ── Human-readable output ─────────────────────────────────────────────────────
print_human() {
    local results="$1"

    # Parse key=value pairs
    declare -A kv
    while IFS='=' read -r key val; do
        [[ "$key" =~ ^--- ]] && break
        kv["$key"]="$val"
    done < <(echo "$results")

    local total="${kv[TOTAL]:-0}"
    local total_errors="${kv[TOTAL_ERRORS]:-0}"
    local error_rate="${kv[ERROR_RATE]:-0}"

    echo
    echo -e "${BOLD}════════════════════════════════════════════════════${RESET}"
    echo -e "${BOLD}  Log Analysis Report: $(basename "$LOGFILE")${RESET}"
    echo -e "${BOLD}════════════════════════════════════════════════════${RESET}"
    echo
    echo -e "${BOLD}── Line Counts ──────────────────────────────────────${RESET}"
    printf "  %-12s %s\n" "Total:"  "$total"
    printf "  ${RED}%-12s %s${RESET}\n" "ERROR+FATAL:" "$total_errors  (${error_rate}%)"
    printf "  ${YELLOW}%-12s %s${RESET}\n" "WARN:"   "${kv[WARN]:-0}"
    printf "  ${GREEN}%-12s %s${RESET}\n" "INFO:"   "${kv[INFO]:-0}"
    printf "  %-12s %s\n" "DEBUG:"  "${kv[DEBUG]:-0}"
    printf "  %-12s %s\n" "Other:"  "${kv[OTHER]:-0}"
    echo

    echo -e "${BOLD}── Top ${TOP_N} Error Patterns ──────────────────────────${RESET}"
    local in_top=false
    while IFS= read -r line; do
        [[ "$line" == "---TOP_ERRORS---" ]] && { in_top=true; continue; }
        [[ "$line" == "---TIMELINE---" ]] && break
        $in_top && printf "  %s\n" "$line"
    done < <(echo "$results")
    echo

    echo -e "${BOLD}── Error Timeline (per minute) ──────────────────────${RESET}"
    local in_timeline=false
    while IFS= read -r line; do
        [[ "$line" == "---TIMELINE---" ]] && { in_timeline=true; continue; }
        [[ "$line" == "---SPIKES---" ]] && break
        if $in_timeline && [[ -n "$line" ]]; then
            # Simple bar chart
            local ts count bar
            ts=$(echo "$line" | awk '{print $1}')
            count=$(echo "$line" | awk '{print $2}')
            bar=$(printf '#%.0s' $(seq 1 $((count > 50 ? 50 : count))))
            printf "  %-20s %3d  ${RED}%s${RESET}\n" "$ts" "$count" "$bar"
        fi
    done < <(echo "$results")
    echo

    echo -e "${BOLD}── Spikes Detected ──────────────────────────────────${RESET}"
    local in_spikes=false found_spikes=false
    while IFS= read -r line; do
        [[ "$line" == "---SPIKES---" ]] && { in_spikes=true; continue; }
        if $in_spikes && [[ -n "$line" && "$line" != "none" ]]; then
            echo -e "  ${RED}${line}${RESET}"
            found_spikes=true
        fi
    done < <(echo "$results")
    $found_spikes || echo "  No spikes detected."
    echo

    # Alert if error rate exceeds threshold
    local alert_exit=0
    local rate_int
    rate_int=$(awk "BEGIN{printf \"%d\", ${error_rate}}")
    if [[ "$rate_int" -ge "$ERROR_THRESHOLD" ]]; then
        echo -e "${RED}${BOLD}!! ALERT: Error rate ${error_rate}% exceeds threshold ${ERROR_THRESHOLD}% !!${RESET}"
        echo
        alert_exit=1
    else
        echo -e "${GREEN}OK: Error rate ${error_rate}% is within threshold ${ERROR_THRESHOLD}%${RESET}"
        echo
    fi

    return "$alert_exit"
}

# ── JSON output ───────────────────────────────────────────────────────────────
print_json() {
    local results="$1"
    declare -A kv
    while IFS='=' read -r key val; do
        [[ "$key" =~ ^--- ]] && break
        kv["$key"]="$val"
    done < <(echo "$results")

    local top_errors=()
    local in_top=false
    while IFS= read -r line; do
        [[ "$line" == "---TOP_ERRORS---" ]] && { in_top=true; continue; }
        [[ "$line" == "---TIMELINE---" ]] && break
        if $in_top && [[ -n "$line" ]]; then
            # Parse "  <count> <pattern>" from uniq -c output
            local cnt pat
            cnt=$(echo "$line" | awk '{print $1}')
            pat=$(echo "$line" | awk '{$1=""; print $0}' | sed 's/^ //')
            # Escape for JSON
            pat=$(echo "$pat" | sed 's/\\/\\\\/g; s/"/\\"/g')
            top_errors+=("{\"count\":${cnt},\"pattern\":\"${pat}\"}")
        fi
    done < <(echo "$results")

    local errors_json
    IFS=',' errors_json="${top_errors[*]}"
    IFS=$'\n\t'

    local alert=false
    local rate_int
    rate_int=$(awk "BEGIN{printf \"%d\", ${kv[ERROR_RATE]:-0}}")
    [[ "$rate_int" -ge "$ERROR_THRESHOLD" ]] && alert=true

    cat <<EOF
{
  "file": "$(basename "$LOGFILE")",
  "analysed_at": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "counts": {
    "total": ${kv[TOTAL]:-0},
    "error": ${kv[ERROR]:-0},
    "fatal": ${kv[FATAL]:-0},
    "warn": ${kv[WARN]:-0},
    "info": ${kv[INFO]:-0},
    "debug": ${kv[DEBUG]:-0}
  },
  "error_rate_pct": ${kv[ERROR_RATE]:-0},
  "error_threshold_pct": ${ERROR_THRESHOLD},
  "alert": ${alert},
  "top_errors": [${errors_json}]
}
EOF
    $alert && return 1
    return 0
}

# ── Main ──────────────────────────────────────────────────────────────────────
main() {
    parse_args "$@"

    TMPDIR_WORK=$(mktemp -d)

    log_info "Parsing log file: $LOGFILE"
    [[ -n "$FILTER_PATTERN" ]] && log_info "Applying filter: $FILTER_PATTERN"

    local normalised
    normalised=$(normalise_log "$LOGFILE" "$FILTER_PATTERN")

    local line_count
    line_count=$(echo "$normalised" | wc -l | tr -d ' ')
    log_info "Normalised $line_count lines"

    if [[ "$line_count" -eq 0 ]]; then
        log_warn "No lines matched. Check filter pattern or log format."
        exit 0
    fi

    local results
    results=$(analyse "$normalised")

    if $JSON_OUTPUT; then
        print_json "$results"
    else
        print_human "$results"
    fi
}

main "$@"
