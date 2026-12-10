#!/usr/bin/env bash
# Service module. Never disables a keep-list unit.
if [[ -z "${VENTUNO_COMMON_LOADED:-}" ]]; then
  _here=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
  # shellcheck source=SCRIPTDIR/common.sh
  source "$_here/common.sh"
fi

plan_disable_row() {
  local u=$1 st ac
  if in_keep "$u"; then
    plan_add services disable_unit "$u" skipped "on the keep list"
    return 0
  fi
  case "$u" in
    apt-daily.timer|apt-daily-upgrade.timer)
      plan_add services disable_unit "$u" skipped "never disable apt daily timers"
      return 0
      ;;
  esac
  if ! unit_exists "$u"; then
    plan_add services disable_unit "$u" skipped "not installed"
    return 0
  fi
  if keep_depends_on "$u"; then
    plan_add services disable_unit "$u" skipped "a keep-list unit depends on it"
    return 0
  fi
  st=$(unit_enabled_state "$u")
  ac=$(unit_active_state "$u")
  if [[ "$st" == "masked" && "$ac" != "active" ]]; then
    plan_add services disable_unit "$u" already_applied "already masked"
  elif [[ "$st" == "disabled" && "$ac" != "active" ]]; then
    plan_add services disable_unit "$u" already_applied "already disabled"
  elif unit_is_static "$u"; then
    plan_add services disable_unit "$u" will_change "mask static unit"
  else
    plan_add services disable_unit "$u" will_change "disable and stop"
  fi
}

# The socket can start multipathd at boot after the service unit is disabled.
# ponytail: no plan row when the socket unit does not exist.
plan_multipath_socket() {
  in_keep multipathd.service && return 0
  unit_exists multipathd.service || return 0
  keep_depends_on multipathd.service && return 0
  unit_exists multipathd.socket || return 0
  plan_disable_row multipathd.socket
}

mod_services_plan() {
  local u
  while IFS= read -r u; do
    [[ -n "$u" ]] || continue
    # Stop the socket before the service so it cannot start the service again.
    if [[ "$u" == "multipathd.service" ]]; then
      plan_multipath_socket
    fi
    plan_disable_row "$u"
  done < <(read_list "$CONFIG_DIR/candidate-units.txt")
}

apply_services_one() {
  local action=$1 target=$2 before verb
  case "$action" in
    disable_unit)
      before=$(unit_combo "$target")
      verb=disabled
      unit_is_static "$target" && verb=masked
      disable_guarded "$target" || die 1 "did not $verb $target"
      manifest_add services disable_unit "$target" "$before" "$(unit_combo "$target")" "-"
      note "$verb $target ($(prop_show "$target" MemoryCurrent) memory, $(prop_show "$target" CPUUsageNSec) cpu ns)"
      ;;
    *)
      note "skip unknown services action $action"
      ;;
  esac
}
