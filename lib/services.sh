#!/usr/bin/env bash
# Service module. Never disables a keep-list unit.
if [[ -z "${VENTUNO_COMMON_LOADED:-}" ]]; then
  _here=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
  # shellcheck source=SCRIPTDIR/common.sh
  source "$_here/common.sh"
fi

mod_services_plan() {
  local u st ac
  while IFS= read -r u; do
    [[ -n "$u" ]] || continue
    if in_keep "$u"; then
      plan_add services disable_unit "$u" skipped "on the keep list"
      continue
    fi
    case "$u" in
      apt-daily.timer|apt-daily-upgrade.timer)
        plan_add services disable_unit "$u" skipped "never disable apt daily timers"
        continue
        ;;
    esac
    if ! unit_exists "$u"; then
      plan_add services disable_unit "$u" skipped "not installed"
      continue
    fi
    if keep_depends_on "$u"; then
      plan_add services disable_unit "$u" skipped "a keep-list unit depends on it"
      continue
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
