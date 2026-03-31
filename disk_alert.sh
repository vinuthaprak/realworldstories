#!/usr/bin/env bash
# =============================================================================
# disk_alert.sh
#
# Monitors disk usage across all mounted filesystems and:
#   - Alerts at configurable WARN and CRIT thresholds
#   - Checks inode usage (often missed — causes "disk full" with space remaining)
#   - Predicts time-to-full using usage trend (requires 2+ runs via state file)
#   - Outputs structured JSON or human-readable table
#   - Can send webhook alerts (Slack-compatible)
#   - Designed as a cron job or Kubernetes CronJob
#
# Usage:
#   ./disk_alert.sh [OPTIONS]
#
# Options:
#   -w <pct>      WARN threshold %          (default: 75)
#   -c <pct>      CRIT threshold %          (default: 90)
#   -W <pct>      Inode WARN threshold %    (default: 70)
#   -C <pct>      Inode CRIT threshold %    (default: 85)
#   -x <types>    Extra fstype patterns to exclude (comma-separated)
#   -s <file>     State file for trend tracking (default: /tmp/.disk_alert_state)
#   -u <url>      Webhook URL for alerts
#   -j            JSON output
#   -q            Quiet: only output on alert
#   -h            Help
#
# Exit codes:  0=OK  1=WARN  2=CRIT
#
# Cron example (every 15 min):
#   */15 * * * * /opt/scripts/disk_alert.sh -c 85 -u https://hooks.slack.com/xxx
# =============================================================================
set -euo pipefail
IFS=$'\n\t'

readonly SCRIPT_NAME="$(basename "$0")"
WARN_PCT=75; CRIT_PCT=90; INODE_WARN_PCT=70; INODE_CRIT_PCT=85
EXCLUDE_EXTRA=""
STATE_FILE="/tmp/.disk_alert_state"
WEBHOOK_URL=""
JSON_OUTPUT=false
QUIET=false

if [[ -t 1 ]]; then
    RED='\033[0;31m'; YELLOW='\033[1;33m'; GREEN='\033[0;32m'
    BOLD='\033[1m'; RESET='\033[0m'
else
    RED=''; YELLOW=''; GREEN=''; BOLD=''; RESET=''
fi

cleanup() { :; }
trap cleanup EXIT INT TERM

usage() { grep '^#' "$0" | grep -v '^#!/' | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

parse_args() {
    while getopts ":w:c:W:C:x:s:u:jqh" opt; do
        case "$opt" in
            w) WARN_PCT="$OPTARG" ;; c) CRIT_PCT="$OPTARG" ;;
            W) INODE_WARN_PCT="$OPTARG" ;; C) INODE_CRIT_PCT="$OPTARG" ;;
            x) EXCLUDE_EXTRA="$OPTARG" ;; s) STATE_FILE="$OPTARG" ;;
            u) WEBHOOK_URL="$OPTARG" ;; j) JSON_OUTPUT=true ;; q) QUIET=true ;;
            h) usage 0 ;;
            :) echo "Option -$OPTARG requires argument" >&2; usage 1 ;;
            \?) echo "Unknown option: -$OPTARG" >&2; usage 1 ;;
        esac
    done
}

# ── Severity helper ───────────────────────────────────────────────────────────
severity() {
    local pct="$1" warn="$2" crit="$3"
    awk -v p="$pct" -v w="$warn" -v c="$crit" \
        'BEGIN{if(p+0>=c+0)print "CRIT"; else if(p+0>=w+0)print "WARN"; else print "OK"}'
}

# ── State file: track usage over time for trend prediction ────────────────────
read_state()  { [[ -f "$STATE_FILE" ]] && grep "^${1}|" "$STATE_FILE" | tail -1 || true; }
write_state() {
    local mount="$1" pct="$2" now; now=$(date +%s)
    local tmp; tmp=$(mktemp)
    { grep -v "^${mount}|" "$STATE_FILE" 2>/dev/null || true; echo "${mount}|${now}|${pct}"; } > "$tmp"
    mv "$tmp" "$STATE_FILE"
}

predict_hours() {
    local mount="$1" cur="$2"
    local prev; prev=$(read_state "$mount")
    [[ -z "$prev" ]] && echo "-" && return
    local prev_ts prev_pct now; now=$(date +%s)
    prev_ts=$(echo "$prev" | cut -d'|' -f2)
    prev_pct=$(echo "$prev" | cut -d'|' -f3)
    awk -v now="$now" -v prev_ts="$prev_ts" -v cur="$cur" -v prev_pct="$prev_pct" '
    BEGIN {
        dt = now - prev_ts
        if (dt <= 0) { print "-"; exit }
        dp = cur - prev_pct
        if (dp <= 0) { print "shrinking"; exit }
        rate = dp / dt
        secs_to_full = (100 - cur) / rate
        h = secs_to_full / 3600
        if (h > 8760) print ">1yr"
        else if (h > 720) printf "%.0fd\n", h/24
        else printf "%.1fh\n", h
    }'
}

# ── Webhook (Slack-compatible) ────────────────────────────────────────────────
send_webhook() {
    [[ -z "$WEBHOOK_URL" ]] && return 0
    curl -fsS -X POST -H 'Content-Type: application/json' \
        -d "$1" "$WEBHOOK_URL" --max-time 10 --retry 2 2>/dev/null \
        && echo "[INFO] Webhook sent" >&2 || echo "[WARN] Webhook failed" >&2
}

# ── Main ──────────────────────────────────────────────────────────────────────
main() {
    parse_args "$@"
    local now_ts; now_ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    local hostname; hostname=$(hostname -f 2>/dev/null || hostname)

    # Build fstype exclude pattern
    local base_excl="tmpfs|devtmpfs|udev|squashfs|overlay|shm|proc|sysfs|cgroup|fuse\\.lxcfs"
    [[ -n "$EXCLUDE_EXTRA" ]] && base_excl="${base_excl}|$(echo "$EXCLUDE_EXTRA" | tr ',' '|')"

    # Collect data
    declare -a mounts=() pcts=() inodes=() useds=() avails=() totals=() fstypes=() sevs=() trends=()
    local max_sev="OK"

    while IFS=' ' read -r mount pct_raw used_kb avail_kb total_kb fstype; do
        [[ -z "$mount" || ! "$pct_raw" =~ ^[0-9]+$ ]] && continue

        # Convert KB to human-readable inline
        local used avail total
        used=$(awk -v k="$used_kb" 'BEGIN{
            if(k>=1073741824){printf "%.1fTiB",k/1073741824}
            else if(k>=1048576){printf "%.1fGiB",k/1048576}
            else if(k>=1024){printf "%.1fMiB",k/1024}
            else printf "%dKiB",k}')
        avail=$(awk -v k="$avail_kb" 'BEGIN{
            if(k>=1073741824){printf "%.1fTiB",k/1073741824}
            else if(k>=1048576){printf "%.1fGiB",k/1048576}
            else if(k>=1024){printf "%.1fMiB",k/1024}
            else printf "%dKiB",k}')
        total=$(awk -v k="$total_kb" 'BEGIN{
            if(k>=1073741824){printf "%.1fTiB",k/1073741824}
            else if(k>=1048576){printf "%.1fGiB",k/1048576}
            else if(k>=1024){printf "%.1fMiB",k/1024}
            else printf "%dKiB",k}')

        # Inode check
        local inode_pct
        inode_pct=$(df -i "$mount" 2>/dev/null | awk 'NR==2{gsub(/%/,"",$5); print $5+0}' || echo 0)

        local sev_disk sev_inode sev
        sev_disk=$(severity "$pct_raw" "$WARN_PCT" "$CRIT_PCT")
        sev_inode=$(severity "$inode_pct" "$INODE_WARN_PCT" "$INODE_CRIT_PCT")
        if [[ "$sev_disk" == "CRIT" || "$sev_inode" == "CRIT" ]]; then sev="CRIT"
        elif [[ "$sev_disk" == "WARN" || "$sev_inode" == "WARN" ]]; then sev="WARN"
        else sev="OK"; fi

        local trend; trend=$(predict_hours "$mount" "$pct_raw")
        write_state "$mount" "$pct_raw"

        if [[ "$sev" == "CRIT" ]]; then max_sev="CRIT"
        elif [[ "$sev" == "WARN" && "$max_sev" == "OK" ]]; then max_sev="WARN"; fi

        mounts+=("$mount"); pcts+=("$pct_raw"); inodes+=("$inode_pct")
        useds+=("$used"); avails+=("$avail"); totals+=("$total")
        fstypes+=("$fstype"); sevs+=("$sev"); trends+=("$trend")

    done < <(df -PT 2>/dev/null | awk -v excl="$base_excl" '
        NR>1 && $2 !~ excl && $7 !~ /^\/dev\// && $3+0 > 0 {
            gsub(/%/,"",$6)
            print $7, $6+0, $4, $5, $3, $2
        }')

    local n=${#mounts[@]}

    if $JSON_OUTPUT; then
        # ── JSON output ──────────────────────────────────────────────────────
        local fs_json="" sep=""
        for (( i=0; i<n; i++ )); do
            local detail_esc; detail_esc=$(echo "${mounts[$i]}" | sed 's/"/\\"/g')
            fs_json+="${sep}{\"mount\":\"${detail_esc}\",\"disk_pct\":${pcts[$i]},\"inode_pct\":${inodes[$i]},\"used\":\"${useds[$i]}\",\"avail\":\"${avails[$i]}\",\"total\":\"${totals[$i]}\",\"fstype\":\"${fstypes[$i]}\",\"status\":\"${sevs[$i]}\",\"est_full\":\"${trends[$i]}\"}"
            sep=","
        done
        cat <<EOF
{
  "checked_at": "${now_ts}",
  "hostname": "${hostname}",
  "overall_status": "${max_sev}",
  "thresholds": {"disk_warn":${WARN_PCT},"disk_crit":${CRIT_PCT},"inode_warn":${INODE_WARN_PCT},"inode_crit":${INODE_CRIT_PCT}},
  "filesystems": [${fs_json}]
}
EOF
    else
        # ── Table output ─────────────────────────────────────────────────────
        $QUIET && [[ "$max_sev" == "OK" ]] && exit 0

        echo
        echo -e "${BOLD}Disk Usage Report — ${now_ts} — ${hostname}${RESET}"
        echo -e "${BOLD}Thresholds: Disk WARN=${WARN_PCT}% CRIT=${CRIT_PCT}%  |  Inode WARN=${INODE_WARN_PCT}% CRIT=${INODE_CRIT_PCT}%${RESET}"
        echo
        printf "${BOLD}%-35s %6s %7s %8s %8s %9s %-12s %-8s %s${RESET}\n" \
            "Mount" "Disk%" "Inode%" "Used" "Avail" "Total" "FSType" "Status" "Est.Full"
        printf '%s\n' "$(printf '─%.0s' {1..105})"

        for (( i=0; i<n; i++ )); do
            local col
            case "${sevs[$i]}" in
                CRIT) col=$RED ;; WARN) col=$YELLOW ;; *) col=$GREEN ;;
            esac
            $QUIET && [[ "${sevs[$i]}" == "OK" ]] && continue
            printf "${col}%-35s %5d%% %6d%% %8s %8s %9s %-12s %-8s %s${RESET}\n" \
                "${mounts[$i]:0:35}" "${pcts[$i]}" "${inodes[$i]}" \
                "${useds[$i]}" "${avails[$i]}" "${totals[$i]}" \
                "${fstypes[$i]:0:12}" "${sevs[$i]}" "${trends[$i]}"
        done

        echo
        case "$max_sev" in
            CRIT) echo -e "${RED}${BOLD}!! ALERT: CRITICAL disk usage detected !!${RESET}" ;;
            WARN) echo -e "${YELLOW}${BOLD}WARNING: Disk usage above warning threshold${RESET}" ;;
            *)    echo -e "${GREEN}OK: All ${n} filesystems within thresholds.${RESET}" ;;
        esac
        echo
    fi

    # ── Webhook on alert ─────────────────────────────────────────────────────
    if [[ "$max_sev" != "OK" && -n "$WEBHOOK_URL" ]]; then
        local fields="" emoji="⚠️" color="warning"
        [[ "$max_sev" == "CRIT" ]] && emoji="🚨" && color="danger"
        for (( i=0; i<n; i++ )); do
            [[ "${sevs[$i]}" == "OK" ]] && continue
            fields+="{\"title\":\"${mounts[$i]} [${sevs[$i]}]\",\"value\":\"Disk:${pcts[$i]}% Inode:${inodes[$i]}% Avail:${avails[$i]} Est.Full:${trends[$i]}\",\"short\":false},"
        done
        fields="${fields%,}"
        send_webhook "{\"attachments\":[{\"color\":\"${color}\",\"title\":\"${emoji} Disk ${max_sev} on ${hostname}\",\"text\":\"${now_ts}\",\"fields\":[${fields}]}]}"
    fi

    case "$max_sev" in CRIT) exit 2;; WARN) exit 1;; *) exit 0;; esac
}

main "$@"
