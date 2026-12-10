#!/usr/bin/env bash
# CPU module: report the governor, disable noisy timers, raise NVMe read-ahead.
if [[ -z "${VENTUNO_COMMON_LOADED:-}" ]]; then
  _here=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
  # shellcheck source=SCRIPTDIR/common.sh
  source "$_here/common.sh"
fi

governors_performance() {
  local f g found=0
  shopt -s nullglob
  for f in "$(p /sys/devices/system/cpu/cpufreq)"/policy*/scaling_governor; do
    found=1
    g=$(tr -d '[:space:]' < "$f")
    if [[ "$g" != "performance" ]]; then
      shopt -u nullglob
      return 1
    fi
  done
  shopt -u nullglob
  [[ "$found" -eq 1 ]]
}

mod_cpu_plan() {
  local dest tmpl u st ac dev kb when
  if governors_performance; then
    plan_add cpu governor scaling_governor already_applied "performance; report only, not changed"
  else
    plan_add cpu governor scaling_governor skipped "not performance; report only, tf-cpu-governor-performance owns it"
  fi

  when=$(timeout 30 snap refresh --time 2>/dev/null || true)
  plan_add cpu snap_refresh snap skipped "report only: ${when:-unknown}"

  while IFS= read -r u; do
    [[ -n "$u" ]] || continue
    case "$u" in
      apt-daily.timer|apt-daily-upgrade.timer)
        plan_add cpu disable_timer "$u" skipped "never disable apt daily timers"
        continue
        ;;
    esac
    if in_keep "$u"; then
      plan_add cpu disable_timer "$u" skipped "on the keep list"
      continue
    fi
    if ! unit_exists "$u"; then
      plan_add cpu disable_timer "$u" skipped "not installed"
      continue
    fi
    st=$(unit_enabled_state "$u")
    ac=$(unit_active_state "$u")
    if [[ "$st" == "disabled" || "$st" == "masked" ]] && [[ "$ac" != "active" ]]; then
      plan_add cpu disable_timer "$u" already_applied "already disabled"
    else
      plan_add cpu disable_timer "$u" will_change "disable timer"
    fi
  done < <(read_list "$CONFIG_DIR/candidate-timers.txt")

  dest=/etc/udev/rules.d/99-nvme-read-ahead.rules
  tmpl=$CONFIG_DIR/udev-99-nvme-read-ahead.rules
  if [[ -f "$(p "$dest")" ]] && cmp -s -- "$tmpl" "$(p "$dest")"; then
    plan_add cpu udev_rule "$dest" already_applied "nvme read-ahead rule matches"
  else
    plan_add cpu udev_rule "$dest" will_change "install nvme read-ahead udev rule"
  fi
  while IFS= read -r dev; do
    [[ -n "$dev" ]] || continue
    kb=$(tr -d '[:space:]' < "$(p "/sys/block/$dev/queue/read_ahead_kb")")
    if [[ "$kb" == "8192" ]]; then
      plan_add cpu set_readahead "$dev" already_applied "read_ahead_kb is 8192"
    else
      plan_add cpu set_readahead "$dev" will_change "read_ahead_kb ${kb} -> 8192"
    fi
  done < <(nvme_devs)
}

apply_cpu_one() {
  local action=$1 target=$2 bak before f
  case "$action" in
    governor|snap_refresh)
      ;;
    disable_timer)
      before=$(unit_combo "$target")
      disable_guarded "$target" || die 1 "did not disable $target"
      manifest_add cpu disable_unit "$target" "$before" "$(unit_combo "$target")" "-"
      note "disabled $target"
      ;;
    udev_rule)
      bak=""
      if bak=$(install_template "$target" "$CONFIG_DIR/udev-99-nvme-read-ahead.rules"); then
        manifest_add cpu write_file "$target" "previous" "installed" "$bak"
        udevadm control --reload-rules </dev/null || note "udevadm reload failed"
        udevadm trigger --subsystem-match=block </dev/null || note "udevadm trigger failed"
        note "wrote $target"
      fi
      ;;
    set_readahead)
      f=$(p "/sys/block/$target/queue/read_ahead_kb")
      before=$(tr -d '[:space:]' < "$f")
      printf '%s\n' "8192" > "$f"
      # 512-byte sectors: 8192 KiB is 16384 sectors. Never touch mmcblk.
      case "$target" in
        nvme*)
          blockdev --setra 16384 "/dev/$target" </dev/null || note "blockdev --setra failed for $target"
          ;;
        *)
          die 1 "refusing to change read-ahead on $target"
          ;;
      esac
      manifest_add cpu set_readahead "$target" "$before" "8192" "-"
      note "set read-ahead $target to 8192"
      ;;
    *)
      note "skip unknown cpu action $action"
      ;;
  esac
}
