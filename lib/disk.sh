#!/usr/bin/env bash
# Disk module: journald cap, rsyslog, old snap revisions, optional desktop snaps and docker.
if [[ -z "${VENTUNO_COMMON_LOADED:-}" ]]; then
  _here=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
  # shellcheck source=SCRIPTDIR/common.sh
  source "$_here/common.sh"
fi

journal_bytes() {
  local line num unit
  line=$(journalctl --disk-usage 2>/dev/null || true)
  if [[ "$line" =~ ([0-9]+([.][0-9]+)?)[[:space:]]*([KMGT]) ]]; then
    num="${BASH_REMATCH[1]}"
    unit="${BASH_REMATCH[3]}"
  else
    printf '%s\n' "-1"
    return 0
  fi
  awk -v n="$num" -v u="$unit" 'BEGIN {
    m = 1
    if (u == "K") m = 1024
    else if (u == "M") m = 1024 * 1024
    else if (u == "G") m = 1024 * 1024 * 1024
    else if (u == "T") m = 1024 * 1024 * 1024 * 1024
    printf "%.0f\n", n * m
  }'
}

rsyslog_custom() {
  local dir f base
  dir=$(p /etc/rsyslog.d)
  [[ -d "$dir" ]] || return 1
  while IFS= read -r f; do
    base=$(basename -- "$f")
    case "$base" in
      20-ufw.conf|21-cloudinit.conf|50-default.conf) ;;
      *) return 0 ;;
    esac
  done < <(find "$dir" -type f | sort)
  return 1
}

snap_disabled_revs() {
  local out
  out=$(timeout 30 snap list --all 2>/dev/null || true)
  awk 'NR > 1 && $NF ~ /(^|,)disabled(,|$)/ { print $1, $3 }' <<< "$out"
}

snap_installed() {
  timeout 30 snap list 2>/dev/null | awk 'NR > 1 { print $1 }' | grep -Fxq -- "$1"
}

mod_disk_plan() {
  local dest tmpl bytes cap st ac name rev
  dest=/etc/systemd/journald.conf.d/90-ventuno-optimized.conf
  tmpl=$CONFIG_DIR/journald-90-ventuno-optimized.conf
  if [[ -f "$(p "$dest")" ]] && cmp -s -- "$tmpl" "$(p "$dest")"; then
    plan_add disk journal_conf "$dest" already_applied "journald config matches"
  else
    plan_add disk journal_conf "$dest" will_change "cap journald at 200M and stop syslog forwarding"
  fi
  bytes=$(journal_bytes)
  cap=$((200 * 1024 * 1024))
  if [[ "$bytes" -ge 0 && "$bytes" -le "$cap" ]]; then
    plan_add disk journal_vacuum journal already_applied "journal is already within 200M"
  else
    plan_add disk journal_vacuum journal will_change "vacuum journal to 200M"
  fi

  if ! unit_exists rsyslog.service; then
    plan_add disk rsyslog rsyslog.service skipped "not installed"
  elif in_keep rsyslog.service; then
    plan_add disk rsyslog rsyslog.service skipped "on the keep list"
  elif rsyslog_custom; then
    plan_add disk rsyslog rsyslog.service skipped "custom config in /etc/rsyslog.d"
  else
    st=$(unit_enabled_state rsyslog.service)
    ac=$(unit_active_state rsyslog.service)
    if [[ "$st" == "disabled" || "$st" == "masked" ]] && [[ "$ac" != "active" ]]; then
      plan_add disk rsyslog rsyslog.service already_applied "rsyslog already disabled"
    else
      plan_add disk rsyslog rsyslog.service will_change "disable rsyslog without purging it"
    fi
  fi

  while read -r name rev; do
    [[ -n "${name:-}" ]] || continue
    plan_add disk snap_revision "${name}:${rev}" will_change "remove disabled snap revision"
  done < <(snap_disabled_revs)

  if [[ "$REMOVE_DESKTOP" -ne 1 ]]; then
    plan_add disk desktop_snaps config/desktop-snaps.txt skipped "flag off"
  else
    while IFS= read -r name; do
      [[ -n "$name" ]] || continue
      if snap_installed "$name"; then
        plan_add disk snap_remove "$name" will_change "remove desktop snap"
      else
        plan_add disk snap_remove "$name" already_applied "not installed"
      fi
    done < <(read_list "$CONFIG_DIR/desktop-snaps.txt")
  fi

  if [[ "$WITH_DOCKER" -ne 1 ]]; then
    plan_add disk docker docker.service skipped "flag off"
    return 0
  fi
  local u running
  running=0
  if command -v docker >/dev/null 2>&1; then
    if [[ -n "$(docker ps -q 2>/dev/null || true)" ]]; then
      running=1
    fi
  fi
  if [[ "$running" -eq 1 ]]; then
    plan_add disk docker docker.service skipped "a container is running"
    return 0
  fi
  for u in docker.service docker.socket containerd.service; do
    if ! unit_exists "$u"; then
      plan_add disk docker_disable "$u" skipped "not installed"
      continue
    fi
    st=$(unit_enabled_state "$u")
    ac=$(unit_active_state "$u")
    if [[ "$st" == "disabled" || "$st" == "masked" ]] && [[ "$ac" != "active" ]]; then
      plan_add disk docker_disable "$u" already_applied "already disabled"
    else
      plan_add disk docker_disable "$u" will_change "disable without removing images"
    fi
  done
}

apply_disk_one() {
  local action=$1 target=$2 bak name rev before
  case "$action" in
    journal_conf)
      bak=""
      if bak=$(install_template "$target" "$CONFIG_DIR/journald-90-ventuno-optimized.conf"); then
        manifest_add disk write_file "$target" "previous" "installed" "$bak"
        systemctl restart systemd-journald </dev/null || note "could not restart systemd-journald"
        note "wrote $target"
      fi
      ;;
    journal_vacuum)
      journalctl --vacuum-size=200M </dev/null || die 1 "journal vacuum failed"
      manifest_add disk vacuum_journal "$target" "over-cap" "200M" "-"
      note "vacuumed journal to 200M"
      ;;
    rsyslog)
      before=$(unit_combo "$target")
      disable_guarded "$target" || die 1 "did not disable $target"
      manifest_add disk disable_unit "$target" "$before" "$(unit_combo "$target")" "-"
      note "disabled $target"
      ;;
    snap_revision)
      name=${target%%:*}
      rev=${target#*:}
      timeout 60 snap remove "$name" --revision="$rev" </dev/null || die 1 "snap remove $target failed"
      manifest_add disk snap_revision "$target" "disabled" "removed" "-"
      note "removed snap revision $target"
      ;;
    snap_remove)
      timeout 120 snap remove "$target" </dev/null || die 1 "snap remove $target failed"
      manifest_add disk snap_remove "$target" "installed" "removed" "-"
      note "removed snap $target"
      ;;
    docker_disable)
      before=$(unit_combo "$target")
      disable_guarded "$target" || die 1 "did not disable $target"
      manifest_add disk disable_unit "$target" "$before" "$(unit_combo "$target")" "-"
      note "disabled $target (images left in place)"
      ;;
    *)
      note "skip unknown disk action $action"
      ;;
  esac
}
