#!/usr/bin/env bash
set -euo pipefail

label="${1:-ci}"
log_file="${2:-}"
interval="${INTERVAL_SECONDS:-60}"
sleep_pid=""

cleanup() {
  if [ -n "$sleep_pid" ]; then
    kill "$sleep_pid" 2>/dev/null || true
    wait "$sleep_pid" 2>/dev/null || true
  fi
  exit 0
}
trap cleanup TERM INT

emit_snapshot() {
  local timestamp load_avg mem_info disk_info top_procs snapshot
  timestamp="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  load_avg="$(sysctl -n vm.loadavg 2>/dev/null || uptime)"
  mem_info="$(memory_pressure -Q 2>/dev/null | tail -n 1 || vm_stat 2>/dev/null | head -n 6)"
  disk_info="$(df -h / 2>/dev/null | tail -n 1)"
  top_procs="$(ps -axo pid,pcpu,pmem,rss,ucomm -r 2>/dev/null | head -n 11)"

  snapshot="$(printf '[monitor:%s %s] load=%s | %s | disk=%s\n%s\n' \
    "$label" "$timestamp" "$load_avg" "$mem_info" "$disk_info" "$top_procs")"

  printf '%s\n' "$snapshot"
  if [ -n "$log_file" ]; then
    printf '%s\n' "$snapshot" >> "$log_file"
  fi
}

while true; do
  emit_snapshot || true
  sleep "$interval" &
  sleep_pid=$!
  wait "$sleep_pid" || true
  sleep_pid=""
done
