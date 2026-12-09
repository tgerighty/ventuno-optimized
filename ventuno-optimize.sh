#!/usr/bin/env bash
# Safe, idempotent RAM, disk, and CPU tuning for Arduino Ventuno boards.
# Default mode is --check. It changes nothing. The script never reboots.
set -euo pipefail
export LANG=C LC_ALL=C

VERSION=1.0.0
SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
CONFIG_DIR=${VENTUNO_CONFIG_DIR:-$SCRIPT_DIR/config}

# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"
# shellcheck source=lib/duplicates.sh
source "$SCRIPT_DIR/lib/duplicates.sh"
# shellcheck source=lib/report.sh
source "$SCRIPT_DIR/lib/report.sh"
# shellcheck source=lib/disk.sh
source "$SCRIPT_DIR/lib/disk.sh"
# shellcheck source=lib/memory.sh
source "$SCRIPT_DIR/lib/memory.sh"
# shellcheck source=lib/services.sh
source "$SCRIPT_DIR/lib/services.sh"
# shellcheck source=lib/cpu.sh
source "$SCRIPT_DIR/lib/cpu.sh"
# shellcheck source=lib/rollback.sh
source "$SCRIPT_DIR/lib/rollback.sh"

usage() {
  cat <<'EOF'
usage: ventuno-optimize.sh [--check | --apply | --rollback [TS]]
       [--memory] [--disk] [--services] [--cpu]
       [--with-docker-removal] [--with-nvme-swap] [--remove-desktop-snaps]
       [--backup-dir DIR] [--data-dir DIR]
       [--json] [--yes] [--force]
       [-h|--help] [--version]

Default mode is --check (change nothing). With no module flag, all four run.
--apply and --rollback need root. --yes skips the apply confirmation.
EOF
}

parse_args() {
  local module_flag=0
  MODE=check
  JSON=0
  YES=0
  FORCE=0
  DO_MEM=0
  DO_DISK=0
  DO_SVC=0
  DO_CPU=0
  WITH_DOCKER=0
  WITH_NVME_SWAP=0
  REMOVE_DESKTOP=0
  ROLLBACK_TS=
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --check)
        MODE=check
        shift
        ;;
      --apply)
        MODE=apply
        shift
        ;;
      --rollback)
        MODE=rollback
        shift
        if [[ $# -ge 1 && "$1" != -* ]]; then
          ROLLBACK_TS=$1
          shift
        fi
        ;;
      --memory)
        DO_MEM=1
        module_flag=1
        shift
        ;;
      --disk)
        DO_DISK=1
        module_flag=1
        shift
        ;;
      --services)
        DO_SVC=1
        module_flag=1
        shift
        ;;
      --cpu)
        DO_CPU=1
        module_flag=1
        shift
        ;;
      --with-docker-removal)
        WITH_DOCKER=1
        shift
        ;;
      --with-nvme-swap)
        WITH_NVME_SWAP=1
        shift
        ;;
      --remove-desktop-snaps)
        REMOVE_DESKTOP=1
        shift
        ;;
      --backup-dir)
        [[ $# -ge 2 ]] || die 2 "--backup-dir needs a directory"
        BACKUP_DIR=$2
        shift 2
        ;;
      --data-dir)
        [[ $# -ge 2 ]] || die 2 "--data-dir needs a directory"
        DATA_DIR=$2
        shift 2
        ;;
      --json)
        JSON=1
        shift
        ;;
      --yes)
        YES=1
        shift
        ;;
      --force)
        FORCE=1
        shift
        ;;
      --version)
        printf 'ventuno-optimize %s\n' "$VERSION"
        exit 0
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        printf 'error: unknown argument: %s\n' "$1" >&2
        usage >&2
        exit 2
        ;;
    esac
  done
  if [[ "$module_flag" -eq 0 ]]; then
    DO_MEM=1
    DO_DISK=1
    DO_SVC=1
    DO_CPU=1
  fi
}

build_plans() {
  plan_init
  if [[ "$DO_DISK" -eq 1 ]]; then
    mod_disk_plan
  fi
  if [[ "$DO_MEM" -eq 1 ]]; then
    mod_memory_plan
  fi
  if [[ "$DO_SVC" -eq 1 ]]; then
    mod_services_plan
  fi
  if [[ "$DO_CPU" -eq 1 ]]; then
    mod_cpu_plan
  fi
}

apply_all() {
  local module action target state detail
  while IFS=$'\t' read -r module action target state detail || [[ -n "${module:-}" ]]; do
    [[ "${state:-}" == "will_change" ]] || continue
    case "$module" in
      disk) apply_disk_one "$action" "$target" ;;
      memory) apply_memory_one "$action" "$target" "$detail" ;;
      services) apply_services_one "$action" "$target" ;;
      cpu) apply_cpu_one "$action" "$target" ;;
      *) note "skip unknown module $module" ;;
    esac
  done < "$PLAN_FILE"
}

print_reboot_notes() {
  local module action target state detail zram=0
  note "== Reboot =="
  note "This script does not reboot."
  while IFS=$'\t' read -r module action target state detail; do
    if [[ "$state" == "will_change" && "$action" == "zram_on" ]]; then
      zram=1
    fi
  done < "$PLAN_FILE"
  if [[ "$zram" -eq 1 ]]; then
    note "reboot needed: zram (if /dev/zram0 is not active yet)"
  fi
}

main() {
  check_ventuno_root
  load_keep
  check_overlap
  validate_earlyoom
  if [[ "$MODE" == "apply" || "$MODE" == "rollback" ]]; then
    require_root "$MODE"
  fi
  check_os
  if [[ "$MODE" == "rollback" ]]; then
    do_rollback
    exit 0
  fi

  PLAN_FILE=$(mktemp)
  TEXT_REPORT=$(mktemp)
  BEFORE_FILE=$(mktemp)
  trap 'rm -f "${PLAN_FILE:-}" "${TEXT_REPORT:-}" "${BEFORE_FILE:-}"' EXIT

  build_plans
  : > "$TEXT_REPORT"
  build_report
  cp -- "$TEXT_REPORT" "$BEFORE_FILE"

  if [[ "$MODE" == "check" ]]; then
    if [[ "$JSON" -eq 1 ]]; then
      print_json
    fi
    exit 0
  fi

  local n after
  n=$(count_will_change)
  if [[ "$n" -eq 0 ]]; then
    say "already applied"
    if [[ "$JSON" -eq 1 ]]; then
      print_json
    fi
    exit 0
  fi

  begin_snapshot
  confirm_apply
  apply_all

  after=$(mktemp)
  : > "$TEXT_REPORT"
  build_report
  cp -- "$TEXT_REPORT" "$after"
  say "== Diff against before =="
  diff -u "$BEFORE_FILE" "$after" | while IFS= read -r line; do
    say "$line"
  done || true
  rm -f -- "$after"
  print_reboot_notes
  if [[ "$JSON" -eq 1 ]]; then
    print_json
  fi
}

parse_args "$@"
main
