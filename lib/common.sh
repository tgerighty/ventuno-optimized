#!/usr/bin/env bash
# Shared helpers for ventuno-optimize.sh. Sourced, not executed.
if [[ -n "${VENTUNO_COMMON_LOADED:-}" ]]; then
  return 0
fi
VENTUNO_COMMON_LOADED=1

set -euo pipefail

: "${MODE:=check}"
: "${JSON:=0}"
: "${YES:=0}"
: "${FORCE:=0}"
: "${DO_MEM:=0}"
: "${DO_DISK:=0}"
: "${DO_SVC:=0}"
: "${DO_CPU:=0}"
: "${WITH_DOCKER:=0}"
: "${WITH_NVME_SWAP:=0}"
: "${REMOVE_DESKTOP:=0}"
: "${BACKUP_DIR:=/var/backups/ventuno-optimized}"
: "${DATA_DIR:=/data}"
: "${ROLLBACK_TS:=}"
: "${CONFIG_DIR:=}"
: "${SCRIPT_DIR:=}"
: "${SNAP:=}"
: "${PLAN_FILE:=}"
: "${TEXT_REPORT:=}"
: "${APPLY_LOG:=}"
: "${BEFORE_FILE:=}"
: "${BOARD_OS:=}"
: "${BOARD_KERNEL:=}"
: "${BOARD_ARCH:=}"

declare -gA KEEP_SET=()

# Scratch files. The EXIT trap removes them, including when the script dies mid-run.
# ponytail: callers use $(track_temp), a subshell, so an array would not survive. A file does.
_TEMP_LIST=$(mktemp)

track_temp() {
  local f
  f=$(mktemp)
  printf '%s\n' "$f" >> "$_TEMP_LIST"
  printf '%s\n' "$f"
}

cleanup_temps() {
  local f
  [[ -n "${_TEMP_LIST:-}" && -f "$_TEMP_LIST" ]] || return 0
  while IFS= read -r f || [[ -n "${f:-}" ]]; do
    [[ -n "$f" ]] || continue
    rm -f -- "$f"
  done < "$_TEMP_LIST"
  rm -f -- "$_TEMP_LIST"
}

trap cleanup_temps EXIT

die() {
  local code=$1
  shift
  printf 'error: %s\n' "$*" >&2
  exit "$code"
}

# VENTUNO_ROOT prefixes absolute paths. Tests only. Never set this on a board.
check_ventuno_root() {
  [[ -z "${VENTUNO_ROOT:-}" ]] && return 0
  case "$VENTUNO_ROOT" in
    /) die 1 "VENTUNO_ROOT must not be /" ;;
    /*) ;;
    *) die 1 "VENTUNO_ROOT must be an absolute path" ;;
  esac
  [[ -d "$VENTUNO_ROOT" ]] || die 1 "VENTUNO_ROOT is not a directory"
}

p() {
  local path=$1
  if [[ -z "${VENTUNO_ROOT:-}" ]]; then
    printf '%s' "$path"
    return 0
  fi
  case "$path" in
    "${VENTUNO_ROOT}"|"${VENTUNO_ROOT}"/*)
      printf '%s' "$path"
      ;;
    /*)
      printf '%s%s' "${VENTUNO_ROOT%/}" "$path"
      ;;
    *)
      printf '%s' "$path"
      ;;
  esac
}

# ponytail: bats on the dev box is not root. VENTUNO_ASSUME_ROOT is honored
# only together with VENTUNO_ROOT, so it cannot grant host root.
effectively_root() {
  if [[ "${EUID}" -eq 0 ]]; then
    return 0
  fi
  if [[ -n "${VENTUNO_ROOT:-}" && "${VENTUNO_ASSUME_ROOT:-}" == "1" ]]; then
    return 0
  fi
  return 1
}

require_root() {
  local mode=$1
  if effectively_root; then
    return 0
  fi
  printf 'error: %s needs root. Re-run with sudo.\n' "$mode" >&2
  exit 2
}

# Report lines. Hidden on stdout when --json is set (the JSON printer emits them).
say() {
  local line=$*
  if [[ -n "${TEXT_REPORT:-}" ]]; then
    printf '%s\n' "$line" >> "$TEXT_REPORT"
  fi
  if [[ "${JSON:-0}" -eq 0 ]]; then
    printf '%s\n' "$line"
  fi
  if [[ -n "${APPLY_LOG:-}" ]]; then
    printf '%s\n' "$line" >> "$APPLY_LOG"
  fi
}

# Action log. Always visible.
note() {
  printf '%s\n' "$*"
  if [[ -n "${APPLY_LOG:-}" ]]; then
    printf '%s\n' "$*" >> "$APPLY_LOG"
  fi
}

json_escape() {
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\n'/\\n}
  s=${s//$'\r'/\\r}
  s=${s//$'\t'/\\t}
  printf '%s' "$s"
}

read_list() {
  sed -e 's/\r$//' -e 's/[[:space:]]*$//' -e '/^[[:space:]]*$/d' -e '/^[[:space:]]*#/d' "$1"
}

load_keep() {
  local u
  [[ -f "$CONFIG_DIR/keep-units.txt" ]] || die 1 "missing keep list"
  [[ -f "$CONFIG_DIR/candidate-units.txt" ]] || die 1 "missing candidate list"
  KEEP_SET=()
  while IFS= read -r u; do
    [[ -n "$u" ]] || continue
    KEEP_SET["$u"]=1
  done < <(read_list "$CONFIG_DIR/keep-units.txt")
}

in_keep() {
  [[ -n "${KEEP_SET[$1]+x}" ]]
}

check_overlap() {
  local o
  o=$(comm -12 \
    <(read_list "$CONFIG_DIR/keep-units.txt" | sort -u) \
    <(read_list "$CONFIG_DIR/candidate-units.txt" | sort -u))
  if [[ -n "$o" ]]; then
    printf 'error: keep list and candidate list overlap:\n%s\n' "$o" >&2
    exit 1
  fi
}

plan_init() {
  : > "$PLAN_FILE"
}

plan_add() {
  local module=$1 action=$2 target=$3 state=$4 detail=$5
  detail=${detail//$'\t'/ }
  detail=${detail//$'\n'/ }
  printf '%s\t%s\t%s\t%s\t%s\n' "$module" "$action" "$target" "$state" "$detail" >> "$PLAN_FILE"
}

count_will_change() {
  awk -F '\t' '$4 == "will_change" { n++ } END { print n + 0 }' "$PLAN_FILE"
}

unit_enabled_state() {
  local out
  out=$(systemctl is-enabled "$1" 2>/dev/null) || true
  if [[ -z "$out" ]]; then
    printf 'not-found'
    return 0
  fi
  printf '%s' "$out"
  return 0
}

unit_active_state() {
  local out
  out=$(systemctl is-active "$1" 2>/dev/null) || true
  if [[ -z "$out" ]]; then
    printf 'not-found'
    return 0
  fi
  printf '%s' "$out"
}

unit_exists() {
  systemctl cat "$1" >/dev/null 2>&1
}

unit_file_state() {
  prop_show "$1" UnitFileState
}

# is-enabled and UnitFileState both report static when the unit has no [Install] section.
unit_is_static() {
  [[ "$(unit_file_state "$1")" == "static" || "$(unit_enabled_state "$1")" == "static" ]]
}

prop_show() {
  local out
  out=$(systemctl show -p "$2" "$1" 2>/dev/null || true)
  out=${out#*=}
  out=${out#"${out%%[![:space:]]*}"}
  out=${out%"${out##*[![:space:]]}"}
  # ponytail: MemoryCurrent is UINT64_MAX when the cgroup value is unset.
  if [[ -z "$out" || "$out" == "[not set]" || ( "$2" == "MemoryCurrent" && "$out" == "18446744073709551615" ) ]]; then
    printf 'n/a'
  else
    printf '%s' "$out"
  fi
}

unit_combo() {
  local u=$1 st ac mem cpu
  st=$(unit_enabled_state "$u")
  ac=$(unit_active_state "$u")
  mem=$(prop_show "$u" MemoryCurrent)
  cpu=$(prop_show "$u" CPUUsageNSec)
  printf '%s:%s:mem=%s:cpu=%s' "$st" "$ac" "$mem" "$cpu"
}

# Direct Requires/Wants/BindsTo of keep-list units only.
# ponytail: list-dependencies --reverse walks sysinit.target and treats unrelated units as keep deps.
keep_depends_on() {
  local u=$1 k line names name
  local -a dep_names=()
  for k in "${!KEEP_SET[@]}"; do
    while IFS= read -r line || [[ -n "${line:-}" ]]; do
      [[ "$line" == *=* ]] || continue
      names=${line#*=}
      [[ -n "$names" ]] || continue
      read -r -a dep_names <<< "$names"
      for name in "${dep_names[@]}"; do
        [[ "$name" == "$u" ]] && return 0
      done
    done < <(systemctl show -p Requires,Wants,BindsTo "$k" 2>/dev/null || true)
  done
  return 1
}

# Refuse keep-list units and the apt daily timers. Returns non-zero if refused.
disable_guarded() {
  local u=$1
  if in_keep "$u"; then
    note "refusing to disable keep-list unit $u"
    return 1
  fi
  case "$u" in
    apt-daily.timer|apt-daily-upgrade.timer)
      note "refusing to disable $u"
      return 1
      ;;
  esac
  if keep_depends_on "$u"; then
    note "refusing to disable $u; a keep-list unit depends on it"
    return 1
  fi
  # ponytail: static units have no [Install] section, so disable does not stick. Mask does.
  if unit_is_static "$u"; then
    systemctl mask --now "$u" </dev/null || return $?
  else
    systemctl disable --now "$u" </dev/null || return $?
  fi
  # Failure here must not fail apply. The unit is already stopped.
  systemctl reset-failed "$u" </dev/null || note "could not reset-failed $u"
}

pkg_installed() {
  local st
  st=$(dpkg-query -W -f '${Status}' "$1" 2>/dev/null || true)
  [[ "$st" == *"install ok installed"* ]]
}

apt_install() {
  local pkg=$1
  if pkg_installed "$pkg"; then
    return 1
  fi
  if ! DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends -- "$pkg" </dev/null; then
    note "skipped ($pkg install failed, maybe offline)"
    return 2
  fi
  return 0
}

manifest_add() {
  local module=$1 action=$2 target=$3 before=$4 after=$5 bak=$6
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$module" "$action" "$target" "$before" "$after" "$bak" >> "$SNAP/manifest.tsv"
}

backup_existing() {
  local logical=$1 phys rel dest
  phys=$(p "$logical")
  if [[ ! -f "$phys" ]]; then
    printf '%s\n' "-"
    return 0
  fi
  rel=${logical#/}
  dest="$SNAP/files/$rel"
  mkdir -p -- "$(dirname -- "$dest")"
  cp -a -- "$phys" "$dest"
  printf '%s\n' "$dest"
}

# Print the backup path and return 0 if the file changed, 1 if it already matched.
install_template() {
  local logical=$1 src=$2 phys tmp bak
  phys=$(p "$logical")
  mkdir -p -- "$(dirname -- "$phys")"
  if [[ -f "$phys" ]] && cmp -s -- "$src" "$phys"; then
    return 1
  fi
  bak=$(backup_existing "$logical")
  tmp=$(track_temp)
  cp -- "$src" "$tmp"
  chmod 644 -- "$tmp"
  mv -f -- "$tmp" "$phys" || die 1 "failed to install $logical"
  printf '%s\n' "$bak"
  return 0
}

# Remove one regular file the script created. Never rm -rf, never a variable path
# outside the allow-list.
safe_rm_file() {
  local logical=$1 phys
  case "$logical" in
    /etc/*) ;;
    *)
      if [[ "$logical" == "$DATA_DIR/swapfile" ]]; then
        :
      else
        note "refusing to remove unexpected path $logical"
        return 1
      fi
      ;;
  esac
  phys=$(p "$logical")
  if [[ -n "${VENTUNO_ROOT:-}" ]]; then
    case "$phys" in
      "${VENTUNO_ROOT}"/*) ;;
      *)
        note "refusing to remove path outside VENTUNO_ROOT"
        return 1
        ;;
    esac
  fi
  [[ "$phys" != "/" ]] || return 1
  if [[ -L "$phys" || -f "$phys" ]]; then
    rm -f -- "$phys"
  fi
  return 0
}

nvme_devs() {
  local d
  shopt -s nullglob
  for d in "$(p /sys/block)"/nvme*; do
    [[ -d "$d" ]] || continue
    basename -- "$d"
  done
  shopt -u nullglob
}

check_os() {
  local osf id ver arch
  osf=$(p /etc/os-release)
  id=""
  ver=""
  if [[ -f "$osf" ]]; then
    id=$(awk -F= '/^ID=/ { gsub(/"/, "", $2); print $2; exit }' "$osf")
    ver=$(awk -F= '/^VERSION_ID=/ { gsub(/"/, "", $2); print $2; exit }' "$osf")
  fi
  arch=$(uname -m)
  BOARD_OS="${id:-unknown} ${ver:-unknown}"
  BOARD_KERNEL=$(uname -r 2>/dev/null || printf 'unknown')
  BOARD_ARCH=$arch
  if [[ "$id" == "ubuntu" && "$ver" == "24.04" && "$arch" == "aarch64" ]]; then
    return 0
  fi
  printf 'warning: unsupported board or OS (%s, %s). This script targets Ubuntu 24.04 arm64.\n' \
    "$BOARD_OS" "$arch" >&2
  if [[ "${FORCE:-0}" -eq 1 ]]; then
    printf 'warning: continuing because --force was set\n' >&2
    return 0
  fi
  exit 3
}

write_snapshot_metadata() {
  local out u dev kb swaps k v
  out="$SNAP/units-state.tsv"
  printf 'unit\tenabled\tactive\tmemory\tcpu_ns\n' > "$out"
  while IFS= read -r u; do
    [[ -n "$u" ]] || continue
    if unit_exists "$u"; then
      printf '%s\t%s\t%s\t%s\t%s\n' \
        "$u" "$(unit_enabled_state "$u")" "$(unit_active_state "$u")" \
        "$(prop_show "$u" MemoryCurrent)" "$(prop_show "$u" CPUUsageNSec)" >> "$out"
    else
      printf '%s\tnot-found\tnot-found\tn/a\tn/a\n' "$u" >> "$out"
    fi
  done < <(
    {
      read_list "$CONFIG_DIR/keep-units.txt"
      read_list "$CONFIG_DIR/candidate-units.txt"
      read_list "$CONFIG_DIR/candidate-timers.txt"
      printf '%s\n' rsyslog.service docker.service docker.socket containerd.service apt-daily.timer apt-daily-upgrade.timer
    } | sort -u
  )

  out="$SNAP/timers-state.tsv"
  printf 'unit\tenabled\tactive\n' > "$out"
  while IFS= read -r u; do
    [[ -n "$u" ]] || continue
    if unit_exists "$u"; then
      printf '%s\t%s\t%s\n' "$u" "$(unit_enabled_state "$u")" "$(unit_active_state "$u")" >> "$out"
    else
      printf '%s\tnot-found\tnot-found\n' "$u" >> "$out"
    fi
  done < <(read_list "$CONFIG_DIR/candidate-timers.txt")

  if ! timeout 30 snap list --all > "$SNAP/snaps.tsv" 2>/dev/null; then
    printf 'snap list failed\n' > "$SNAP/snaps.tsv"
  fi

  out="$SNAP/sysctl-before.tsv"
  : > "$out"
  for k in vm.swappiness vm.page-cluster vm.watermark_boost_factor; do
    v=$(sysctl -n "$k" 2>/dev/null || printf 'unknown')
    printf '%s\t%s\n' "$k" "$v" >> "$out"
  done

  swaps=$(p /proc/swaps)
  if [[ -r "$swaps" ]]; then
    cp -- "$swaps" "$SNAP/swap-before.txt"
  else
    printf 'unknown\n' > "$SNAP/swap-before.txt"
  fi

  out="$SNAP/read-ahead-before.tsv"
  : > "$out"
  while IFS= read -r dev; do
    [[ -n "$dev" ]] || continue
    kb=$(cat "$(p "/sys/block/$dev/queue/read_ahead_kb")" 2>/dev/null || printf 'unknown')
    printf '%s\t%s\n' "$dev" "$kb" >> "$out"
  done < <(nvme_devs)
}

begin_snapshot() {
  local parent ts
  ts=$(date -u +%Y%m%dT%H%M%SZ)
  parent=$(p "$BACKUP_DIR")
  mkdir -p -- "$parent"
  chmod 0700 -- "$parent"
  SNAP="$parent/$ts"
  mkdir -m 0700 -- "$SNAP"
  chmod 0700 -- "$SNAP"
  APPLY_LOG="$SNAP/apply.log"
  : > "$APPLY_LOG"
  printf '# module\taction\ttarget\tbefore\tafter\tbackup_path\n' > "$SNAP/manifest.tsv"
  cp -- "$BEFORE_FILE" "$SNAP/before-report.txt"
  write_snapshot_metadata
  note "snapshot $SNAP"
}

discard_snapshot() {
  local f name
  [[ -n "${SNAP:-}" && -d "$SNAP" ]] || return 0
  for name in manifest.tsv before-report.txt apply.log units-state.tsv timers-state.tsv snaps.tsv sysctl-before.tsv swap-before.txt read-ahead-before.tsv; do
    f="$SNAP/$name"
    if [[ -f "$f" ]]; then
      rm -f -- "$f"
    fi
  done
  rmdir -- "$SNAP" 2>/dev/null || note "could not remove unused snapshot $SNAP"
  SNAP=""
  APPLY_LOG=""
}

confirm_apply() {
  local ans
  if [[ "${YES:-0}" -eq 1 ]]; then
    note "confirmation skipped (--yes)"
    return 0
  fi
  if [[ ! -t 0 ]]; then
    discard_snapshot
    printf 'error: refusing to apply without --yes when stdin is not a terminal\n' >&2
    exit 2
  fi
  read -r -p "Apply these changes? [y/N] " ans || true
  case "${ans:-}" in
    y|Y|yes|YES) note "confirmed" ;;
    *)
      discard_snapshot
      printf 'aborted\n' >&2
      exit 1
      ;;
  esac
}

print_plan() {
  local module action target state detail label
  say "== Planned changes =="
  if [[ ! -s "$PLAN_FILE" ]]; then
    say "(none)"
    return 0
  fi
  while IFS=$'\t' read -r module action target state detail; do
    [[ -n "${module:-}" ]] || continue
    case "$state" in
      will_change) label="will change" ;;
      already_applied) label="already applied" ;;
      skipped) label="skipped (${detail})" ;;
      *) label="$state" ;;
    esac
    if [[ "$state" == "skipped" ]]; then
      say "${label}: ${module} ${action} ${target}"
    else
      say "${label}: ${module} ${action} ${target} - ${detail}"
    fi
  done < "$PLAN_FILE"
}

print_json() {
  local module action target state detail first esc
  esc=$(json_escape "$(cat "$TEXT_REPORT")")
  printf '{\n'
  printf '  "mode": "%s",\n' "$(json_escape "$MODE")"
  printf '  "os": "%s",\n' "$(json_escape "$BOARD_OS")"
  printf '  "kernel": "%s",\n' "$(json_escape "$BOARD_KERNEL")"
  printf '  "arch": "%s",\n' "$(json_escape "$BOARD_ARCH")"
  printf '  "planned": [\n'
  first=1
  while IFS=$'\t' read -r module action target state detail; do
    [[ -n "${module:-}" ]] || continue
    if [[ "$first" -eq 0 ]]; then
      printf ',\n'
    fi
    first=0
    printf '    {"module":"%s","action":"%s","target":"%s","state":"%s","detail":"%s"}' \
      "$(json_escape "$module")" "$(json_escape "$action")" "$(json_escape "$target")" \
      "$(json_escape "$state")" "$(json_escape "$detail")"
  done < "$PLAN_FILE"
  printf '\n  ],\n'
  printf '  "report": "%s"\n' "$esc"
  printf '}\n'
}
