#!/usr/bin/env bash
# Before/after board report. Read-only.
if [[ -z "${VENTUNO_COMMON_LOADED:-}" ]]; then
  _here=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
  # shellcheck source=SCRIPTDIR/common.sh
  source "$_here/common.sh"
fi

meminfo_kb() {
  local key=$1 file
  file=$(p /proc/meminfo)
  [[ -r "$file" ]] || return 1
  awk -v k="$key" '$1 == k { print $2; found=1 } END { exit !found }' "$file"
}

print_board() {
  local swaps z
  say "== Board =="
  say "OS: ${BOARD_OS:-unknown}"
  say "kernel: ${BOARD_KERNEL:-unknown}"
  say "arch: ${BOARD_ARCH:-unknown}"
  if kb=$(meminfo_kb "MemTotal:"); then
    say "RAM total KiB: $kb"
  else
    say "RAM total: unknown (needs root)"
  fi
  if kb=$(meminfo_kb "SwapTotal:"); then
    say "swap total KiB: $kb"
  else
    say "swap total: unknown (needs root)"
  fi
  swaps=$(p /proc/swaps)
  if [[ -r "$swaps" ]]; then
    say "swaps:"
    while IFS= read -r line; do
      say "  $line"
    done < "$swaps"
  else
    say "swaps: unknown (needs root)"
  fi
  z=$(zramctl 2>/dev/null || true)
  if [[ -n "$z" ]]; then
    say "zram:"
    while IFS= read -r line; do
      say "  $line"
    done <<< "$z"
  else
    say "zram: none"
  fi
}

print_ram() {
  local kb psi proc dir tmp rss pss comm pid unit mem out ppid cmd
  say "== RAM =="
  for key in MemTotal: MemAvailable: SwapTotal: SwapFree:; do
    if kb=$(meminfo_kb "$key"); then
      say "$key $kb kB"
    else
      say "$key unknown (needs root)"
    fi
  done
  psi=$(p /proc/pressure/memory)
  if [[ -r "$psi" ]]; then
    say "PSI memory:"
    while IFS= read -r line; do
      say "  $line"
    done < "$psi"
  else
    say "PSI memory: unknown (needs root)"
  fi
  proc=$(p /proc)
  tmp=$(track_temp)
  shopt -s nullglob
  for dir in "$proc"/[0-9]*; do
    [[ -r "$dir/status" ]] || continue
    # ponytail: kernel threads (PPID 2 or empty cmdline). procfs st_size is 0
    # even when cmdline has bytes, so -s skips every process. Read the bytes.
    # A failed read must not abort under set -e.
    ppid=$(awk '/^PPid:/ { print $2; exit }' "$dir/status" 2>/dev/null || true)
    if [[ "$ppid" == "2" ]]; then
      continue
    fi
    cmd=$(tr -d '\0' < "$dir/cmdline" 2>/dev/null || true)
    [[ -n "$cmd" ]] || continue
    comm=$(awk -F '\t' '/^Name:/ { print $2; exit }' "$dir/status" 2>/dev/null || true)
    rss=$(awk '/^VmRSS:/ { print $2; exit }' "$dir/status" 2>/dev/null || true)
    pss="n/a"
    if [[ -r "$dir/smaps_rollup" ]]; then
      pss=$(awk '/^Pss:/ { print $2; exit }' "$dir/smaps_rollup" 2>/dev/null || true)
      [[ -n "$pss" ]] || pss="n/a"
    fi
    [[ -n "$rss" ]] || rss=0
    pid=$(basename -- "$dir")
    printf '%s\t%s\t%s\t%s\n' "$rss" "$pss" "$comm" "$pid" >> "$tmp"
  done
  shopt -u nullglob
  if [[ ! -s "$tmp" ]]; then
    say "top RSS: none"
  else
    say "top RSS (kB) and PSS:"
    while IFS=$'\t' read -r rss pss comm pid; do
      say "  pid=$pid comm=$comm rss=$rss pss=$pss"
    done < <(sort -nr "$tmp" | sed -n '1,15p')
  fi
  say "RAM per service:"
  if ! out=$(systemctl list-units --type=service --state=running --no-legend --plain 2>/dev/null); then
    say "  unknown (needs root)"
    return 0
  fi
  if [[ -z "$out" ]]; then
    say "  none"
    return 0
  fi
  while read -r unit _; do
    [[ -n "$unit" ]] || continue
    mem=$(prop_show "$unit" MemoryCurrent)
    say "  $unit $mem"
  done <<< "$out"
}

print_disk() {
  local target logdir
  say "== Disk =="
  for target in / "$DATA_DIR"; do
    say "df $target:"
    if ! df -h -P -- "$(p "$target")" 2>/dev/null | while IFS= read -r line; do
      say "  $line"
    done; then
      say "  unknown (needs root)"
    fi
  done
  say "journal:"
  if out=$(journalctl --disk-usage 2>/dev/null); then
    say "  $out"
  else
    say "  unknown (needs root)"
  fi
  logdir=$(p /var/log)
  say "rsyslog log sizes:"
  if [[ -d "$logdir" ]]; then
    timeout 30 du -sb "$logdir/syslog" "$logdir/kern.log" "$logdir/messages" 2>/dev/null \
      | while IFS= read -r line; do
        say "  $line"
      done || true
  else
    say "  none"
  fi
  say "snap sizes:"
  if [[ -d "$(p /var/lib/snapd/snaps)" ]]; then
    timeout 30 du -sb "$(p /var/lib/snapd/snaps)" 2>/dev/null \
      | while IFS= read -r line; do
        say "  $line"
      done || true
  else
    say "  snap dir missing"
  fi
  if command -v docker >/dev/null 2>&1; then
    say "docker disk:"
    docker system df 2>/dev/null | while IFS= read -r line; do
      say "  $line"
    done || say "  unknown"
  else
    say "docker disk: docker not installed"
  fi
}

# ponytail: tests set VENTUNO_CPU_SAMPLE_SECONDS=0 to skip the 5s idle sample.
print_top_cpu() {
  local proc dir tmp comm pid ticks
  proc=$(p /proc)
  tmp=$(track_temp)
  shopt -s nullglob
  for dir in "$proc"/[0-9]*; do
    [[ -r "$dir/stat" ]] || continue
    ticks=$(awk '{
      match($0, /\(.*\)/)
      rest = substr($0, RSTART + RLENGTH + 1)
      split(rest, f, " ")
      print (f[12] + f[13]) + 0
    }' "$dir/stat")
    comm=$(awk -F '\t' '/^Name:/ { print $2; exit }' "$dir/status" 2>/dev/null || basename -- "$dir")
    pid=$(basename -- "$dir")
    printf '%s\t%s\t%s\n' "${ticks:-0}" "$comm" "$pid" >> "$tmp"
  done
  shopt -u nullglob
  if [[ ! -s "$tmp" ]]; then
    say "top CPU: none"
  else
    say "top CPU:"
    while IFS=$'\t' read -r ticks comm pid; do
      say "  pid=$pid comm=$comm ticks=$ticks"
    done < <(sort -nr "$tmp" | sed -n '1,10p')
  fi
}

cpu_idle_sample() {
  local secs file a b
  secs=${VENTUNO_CPU_SAMPLE_SECONDS:-5}
  file=$(p /proc/stat)
  if [[ ! -r "$file" ]]; then
    say "idle CPU: unknown (needs root)"
    return 0
  fi
  if [[ "$secs" == "0" ]]; then
    say "idle CPU: sample skipped"
    return 0
  fi
  a=$(awk '/^cpu / { idle=$5; total=0; for (i=2; i<=NF; i++) total+=$i; print idle, total }' "$file")
  sleep "$secs"
  b=$(awk '/^cpu / { idle=$5; total=0; for (i=2; i<=NF; i++) total+=$i; print idle, total }' "$file")
  awk -v a="$a" -v b="$b" 'BEGIN {
    split(a, x, " "); split(b, y, " ");
    di = y[1] - x[1]; dt = y[2] - x[2];
    if (dt <= 0) { print "n/a"; exit }
    printf "%.1f%%\n", 100 * di / dt
  }' | while IFS= read -r line; do
    say "idle CPU over ${secs}s: $line"
  done
}

print_cpu() {
  local f g load nfile
  say "== CPU =="
  load=$(p /proc/loadavg)
  if [[ -r "$load" ]]; then
    say "load: $(cat "$load")"
  else
    say "load: unknown (needs root)"
  fi
  say "cpus: $(nproc 2>/dev/null || printf 'unknown')"
  print_top_cpu
  shopt -s nullglob
  local found=0
  for f in "$(p /sys/devices/system/cpu/cpufreq)"/policy*/scaling_governor; do
    found=1
    g=$(cat "$f")
    say "governor $(basename -- "$(dirname -- "$f")"): $g"
  done
  shopt -u nullglob
  if [[ "$found" -eq 0 ]]; then
    say "governor: unknown (needs root)"
  fi
  cpu_idle_sample
  nfile=$(track_temp)
  if systemctl list-timers --all --no-legend > "$nfile" 2>/dev/null; then
    say "active timers:"
    if [[ -s "$nfile" ]]; then
      while IFS= read -r line; do
        say "  $line"
      done < "$nfile"
    else
      say "  none"
    fi
  else
    say "active timers: unknown (needs root)"
  fi
}

build_report() {
  print_board
  print_ram
  print_disk
  print_cpu
  print_plan
  dup_report
}
