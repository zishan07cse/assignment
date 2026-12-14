#!/usr/bin/env bash
#
# system_health.sh - collect CPU / memory / disk / load / top processes, append a
# timestamped entry to a log file, warn on thresholds and exit with a status code
# usable by monitoring tools (cron, systemd, Nagios-style checks).
#
# Exit codes: 0 = healthy, 1 = warning, 2 = critical.
set -euo pipefail

# ---- defaults (override with flags) ------------------------------------------
CPU_WARN=90;  CPU_CRIT=98
MEM_WARN=85;  MEM_CRIT=95
DISK_WARN=80; DISK_CRIT=95
LOG_FILE="./health_log.txt"
MAX_SIZE_KB=1024   # rotate when the log exceeds this size
KEEP=5             # number of rotated files to keep
JSON=0
QUIET=0

usage() {
  cat <<USAGE
Usage: ${0##*/} [options]

Thresholds (percent; warning is reported when value > threshold):
  --cpu N          CPU warning threshold   (default ${CPU_WARN})
  --mem N          Memory warning          (default ${MEM_WARN})
  --disk N         Disk warning, per mount (default ${DISK_WARN})
  --crit-cpu N     CPU critical threshold  (default ${CPU_CRIT})
  --crit-mem N     Memory critical         (default ${MEM_CRIT})
  --crit-disk N    Disk critical           (default ${DISK_CRIT})

Output:
  --json           Emit one JSON object per run (log entry and stdout)
  --log FILE       Log file (default ${LOG_FILE})
  --max-size KB    Rotate log above this size (default ${MAX_SIZE_KB})
  --keep N         Rotated files to keep (default ${KEEP})
  --quiet          Do not print to stdout (log file only; warnings still go to stderr)
  -h, --help       Show this help

Environment:
  HEALTH_WEBHOOK_URL   If set, POST a short message to this Slack/Discord-style
                       webhook when status is warning or critical (needs curl).

Exit codes: 0 healthy, 1 warning, 2 critical, 64 usage error.
USAGE
}

die_usage() { echo "error: $*" >&2; usage >&2; exit 64; }

is_num() { [[ "${1:-}" =~ ^[0-9]+$ ]] && (( $1 >= 1 && $1 <= 100 )); }

need_val() { [[ $# -ge 2 ]] || die_usage "$1 requires a value"; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --cpu)       need_val "$@"; CPU_WARN=$2; shift 2 ;;
    --mem)       need_val "$@"; MEM_WARN=$2; shift 2 ;;
    --disk)      need_val "$@"; DISK_WARN=$2; shift 2 ;;
    --crit-cpu)  need_val "$@"; CPU_CRIT=$2; shift 2 ;;
    --crit-mem)  need_val "$@"; MEM_CRIT=$2; shift 2 ;;
    --crit-disk) need_val "$@"; DISK_CRIT=$2; shift 2 ;;
    --log)       need_val "$@"; LOG_FILE=$2; shift 2 ;;
    --max-size)  need_val "$@"; MAX_SIZE_KB=$2; shift 2 ;;
    --keep)      need_val "$@"; KEEP=$2; shift 2 ;;
    --json)      JSON=1; shift ;;
    --quiet)     QUIET=1; shift ;;
    -h|--help)   usage; exit 0 ;;
    *)           die_usage "unknown option: $1" ;;
  esac
done

for v in "$CPU_WARN" "$CPU_CRIT" "$MEM_WARN" "$MEM_CRIT" "$DISK_WARN" "$DISK_CRIT"; do
  is_num "$v" || die_usage "thresholds must be integers between 1 and 100 (got '$v')"
done
[[ "$MAX_SIZE_KB" =~ ^[0-9]+$ ]] || die_usage "--max-size must be an integer"
[[ "$KEEP" =~ ^[0-9]+$ ]] || die_usage "--keep must be an integer"

[[ -r /proc/stat && -r /proc/meminfo && -r /proc/loadavg ]] || {
  echo "error: /proc is not available; this script supports Linux only" >&2
  exit 64
}

# ---- helpers -----------------------------------------------------------------
# float compare: gt A B -> true when A > B
gt() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a > b) }'; }

json_escape() {
  local s=${1//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\t'/ }
  printf '%s' "$s"
}

# ---- metrics -----------------------------------------------------------------
cpu_usage() {
  local u1 n1 s1 i1 w1 q1 sq1 st1 u2 n2 s2 i2 w2 q2 sq2 st2
  read -r _ u1 n1 s1 i1 w1 q1 sq1 st1 _ < /proc/stat
  sleep 1
  read -r _ u2 n2 s2 i2 w2 q2 sq2 st2 _ < /proc/stat
  awk -v t1="$((u1 + n1 + s1 + i1 + w1 + q1 + sq1 + st1))" -v id1="$((i1 + w1))" \
      -v t2="$((u2 + n2 + s2 + i2 + w2 + q2 + sq2 + st2))" -v id2="$((i2 + w2))" \
      'BEGIN { dt = t2 - t1; di = id2 - id1; printf "%.1f", (dt > 0) ? (dt - di) * 100 / dt : 0 }'
}

mem_usage() {
  awk '/^MemTotal:/ { t = $2 } /^MemAvailable:/ { a = $2 }
       END { printf "%.1f %d %d", (t > 0) ? (t - a) * 100 / t : 0, t / 1024, (t - a) / 1024 }' /proc/meminfo
}

# prints "mount percent" lines for real filesystems
disk_usage() {
  df -P -x tmpfs -x devtmpfs -x squashfs -x overlay -x efivarfs 2>/dev/null |
    awk 'NR > 1 { pct = $5; sub(/%/, "", pct); mnt = $6; for (i = 7; i <= NF; i++) mnt = mnt " " $i; print pct "\t" mnt }'
}

top_procs() {
  ps -eo pid=,comm=,%mem=,rss= --sort=-%mem | awk 'NR <= 5 { printf "%s\t%s\t%s\t%d\n", $1, $2, $3, $4 / 1024 }'
}

# ---- log rotation ------------------------------------------------------------
rotate_log() {
  [[ -f "$LOG_FILE" ]] || return 0
  local size_kb
  size_kb=$(( $(wc -c < "$LOG_FILE") / 1024 ))
  (( size_kb >= MAX_SIZE_KB )) || return 0
  local i
  if (( KEEP == 0 )); then : > "$LOG_FILE"; return 0; fi
  for (( i = KEEP - 1; i >= 1; i-- )); do
    [[ -f "$LOG_FILE.$i" ]] && mv -f "$LOG_FILE.$i" "$LOG_FILE.$((i + 1))"
  done
  mv -f "$LOG_FILE" "$LOG_FILE.1"
}

# ---- collect -----------------------------------------------------------------
TS=$(date -u +%Y-%m-%dT%H:%M:%SZ)
HOST=$(hostname)
CPU=$(cpu_usage)
read -r MEM MEM_TOTAL_MB MEM_USED_MB <<< "$(mem_usage)"
read -r LOAD1 LOAD5 LOAD15 _ < /proc/loadavg
CORES=$(nproc 2>/dev/null || echo 1)

STATUS=0
WARNINGS=()
raise() { (( $1 > STATUS )) && STATUS=$1; return 0; }

if gt "$CPU" "$CPU_CRIT"; then raise 2; WARNINGS+=("[CRITICAL] CPU usage ${CPU}% > ${CPU_CRIT}%")
elif gt "$CPU" "$CPU_WARN"; then raise 1; WARNINGS+=("[WARNING] CPU usage ${CPU}% > ${CPU_WARN}%"); fi

if gt "$MEM" "$MEM_CRIT"; then raise 2; WARNINGS+=("[CRITICAL] Memory usage ${MEM}% > ${MEM_CRIT}%")
elif gt "$MEM" "$MEM_WARN"; then raise 1; WARNINGS+=("[WARNING] Memory usage ${MEM}% > ${MEM_WARN}%"); fi

if gt "$LOAD1" "$CORES"; then raise 1; WARNINGS+=("[WARNING] Load average ${LOAD1} exceeds CPU cores (${CORES})"); fi

DISK_JSON=""
DISK_TEXT=""
while IFS=$'\t' read -r pct mnt; do
  [[ -n "$pct" ]] || continue
  DISK_TEXT+="${mnt}=${pct}% "
  DISK_JSON+="${DISK_JSON:+,}{\"mount\":\"$(json_escape "$mnt")\",\"used_percent\":${pct}}"
  if (( pct > DISK_CRIT )); then raise 2; WARNINGS+=("[CRITICAL] Disk ${mnt} at ${pct}% > ${DISK_CRIT}%")
  elif (( pct > DISK_WARN )); then raise 1; WARNINGS+=("[WARNING] Disk ${mnt} at ${pct}% > ${DISK_WARN}%"); fi
done < <(disk_usage)

PROC_JSON=""
PROC_TEXT=""
while IFS=$'\t' read -r pid comm pmem rss; do
  [[ -n "$pid" ]] || continue
  PROC_TEXT+="${comm}(pid=${pid},mem=${pmem}%,rss=${rss}MB) "
  PROC_JSON+="${PROC_JSON:+,}{\"pid\":${pid},\"command\":\"$(json_escape "$comm")\",\"mem_percent\":${pmem},\"rss_mb\":${rss}}"
done < <(top_procs)

case $STATUS in 0) LABEL=healthy ;; 1) LABEL=warning ;; *) LABEL=critical ;; esac

# ---- render ------------------------------------------------------------------
if (( JSON )); then
  W_JSON=""
  for w in ${WARNINGS[@]+"${WARNINGS[@]}"}; do W_JSON+="${W_JSON:+,}\"$(json_escape "$w")\""; done
  OUT="{\"timestamp\":\"${TS}\",\"host\":\"$(json_escape "$HOST")\",\"status\":\"${LABEL}\",\"exit_code\":${STATUS},\"cpu_percent\":${CPU},\"memory\":{\"used_percent\":${MEM},\"used_mb\":${MEM_USED_MB},\"total_mb\":${MEM_TOTAL_MB}},\"load_average\":{\"1m\":${LOAD1},\"5m\":${LOAD5},\"15m\":${LOAD15},\"cores\":${CORES}},\"disks\":[${DISK_JSON}],\"top_processes_by_memory\":[${PROC_JSON}],\"warnings\":[${W_JSON}]}"
else
  OUT="${TS} host=${HOST} status=${LABEL} cpu=${CPU}% mem=${MEM}% (${MEM_USED_MB}/${MEM_TOTAL_MB}MB) load=${LOAD1},${LOAD5},${LOAD15} cores=${CORES} disks=[${DISK_TEXT% }] top5=[${PROC_TEXT% }]"
fi

# ---- persist (rotate first, then append) ---------------------------------------
mkdir -p "$(dirname "$LOG_FILE")"
rotate_log
printf '%s\n' "$OUT" >> "$LOG_FILE"

(( QUIET )) || printf '%s\n' "$OUT"
for w in ${WARNINGS[@]+"${WARNINGS[@]}"}; do printf '%s\n' "$w" >&2; done

# ---- optional webhook (bonus): URL comes from the environment, never from flags -
if (( STATUS > 0 )) && [[ -n "${HEALTH_WEBHOOK_URL:-}" ]] && command -v curl >/dev/null 2>&1; then
  MSG="${HOST}: ${LABEL}: ${WARNINGS[*]}"
  PAYLOAD="{\"content\":\"$(json_escape "$MSG")\",\"text\":\"$(json_escape "$MSG")\"}"
  curl -fsS --max-time 10 -H 'Content-Type: application/json' -d "$PAYLOAD" "$HEALTH_WEBHOOK_URL" >/dev/null || \
    echo "warning: webhook delivery failed" >&2
fi

exit "$STATUS"
