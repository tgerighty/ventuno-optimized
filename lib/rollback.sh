#!/usr/bin/env bash
# Roll back one snapshot from its manifest, last action first.
if [[ -z "${VENTUNO_COMMON_LOADED:-}" ]]; then
  _here=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
  # shellcheck source=SCRIPTDIR/common.sh
  source "$_here/common.sh"
fi

restore_unit() {
  local target=$1 before=$2 en rest ac
  en=${before%%:*}
  rest=${before#*:}
  ac=${rest%%:*}
  systemctl unmask "$target" </dev/null || true
  case "$en" in
    enabled|enabled-runtime|indirect)
      systemctl enable "$target" </dev/null || note "could not enable $target"
      ;;
    static)
      # ponytail: unmask above is the rollback. enable cannot stick without [Install].
      ;;
    disabled|not-found)
      systemctl disable "$target" </dev/null || true
      ;;
    masked)
      systemctl mask "$target" </dev/null || note "could not mask $target"
      ;;
  esac
  if [[ "$ac" == "active" ]]; then
    systemctl start "$target" </dev/null || note "could not start $target"
  else
    systemctl stop "$target" </dev/null || true
  fi
  note "restored unit $target to ${en}:${ac}"
}

remove_fstab_marker() {
  local f tmp
  f=$(p /etc/fstab)
  [[ -f "$f" ]] || return 0
  tmp=$(track_temp)
  grep -v 'ventuno-optimized-nvme-swap' "$f" > "$tmp" || true
  mv -f -- "$tmp" "$f"
}

rollback_one() {
  local line=$1 action target before bak f
  # module and after are recorded for humans; rollback keys off action and before.
  IFS=$'\t' read -r _ action target before _ bak <<< "$line"
  [[ -n "${action:-}" ]] || return 0
  case "$action" in
    write_file)
      if [[ "$bak" == "-" || -z "$bak" ]]; then
        safe_rm_file "$target" || note "could not remove $target"
        note "removed $target"
      elif [[ -f "$bak" ]]; then
        mkdir -p -- "$(dirname -- "$(p "$target")")"
        cp -a -- "$bak" "$(p "$target")"
        note "restored $target"
      else
        note "could not restore: missing backup for $target"
      fi
      if [[ "$target" == /etc/systemd/journald.conf.d/90-ventuno-optimized.conf ]]; then
        systemctl restart systemd-journald </dev/null || note "could not restart systemd-journald"
      fi
      if [[ "$target" == /etc/default/earlyoom ]]; then
        # try-restart: do not start earlyoom if rollback already stopped it.
        systemctl try-restart earlyoom.service </dev/null || note "could not restart earlyoom"
      fi
      ;;
    sysctl_set)
      sysctl -w "${target}=${before}" >/dev/null || note "could not restore sysctl $target"
      note "restored sysctl ${target}=${before}"
      ;;
    disable_unit|enable_unit)
      restore_unit "$target" "$before"
      ;;
    vacuum_journal)
      note "could not restore: vacuumed journal logs ($target)"
      ;;
    snap_revision)
      note "could not restore: removed snap revision $target"
      ;;
    snap_remove)
      if snap install "$target" </dev/null; then
        note "reinstalled snap $target"
      else
        note "could not restore: snap install $target failed. Run: snap install $target"
      fi
      ;;
    install_pkg)
      note "could not restore: package $target was installed and was left in place"
      ;;
    set_readahead)
      f=$(p "/sys/block/$target/queue/read_ahead_kb")
      if [[ -f "$f" ]]; then
        printf '%s\n' "$before" > "$f"
      fi
      case "$target" in
        nvme*)
          blockdev --setra $((before * 2)) "/dev/$target" </dev/null || true
          ;;
      esac
      note "restored read-ahead $target to $before"
      ;;
    zram_on)
      swapoff /dev/zram0 </dev/null || true
      systemctl stop systemd-zram-setup@zram0.service </dev/null || true
      note "stopped zram"
      ;;
    swapfile_on)
      swapoff "$DATA_DIR/swapfile" </dev/null || true
      swapoff "$(p "$DATA_DIR/swapfile")" </dev/null || true
      remove_fstab_marker
      safe_rm_file "$DATA_DIR/swapfile" || note "could not remove swapfile"
      note "removed nvme swapfile"
      ;;
    *)
      note "could not restore: unknown action $action for $target"
      ;;
  esac
}

do_rollback() {
  local base snap ts i line
  base=$(p "$BACKUP_DIR")
  if [[ ! -d "$base" ]]; then
    die 1 "no backup dir $BACKUP_DIR"
  fi
  if [[ -n "${ROLLBACK_TS:-}" ]]; then
    snap="$base/$ROLLBACK_TS"
  else
    ts=$(find "$base" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort | tail -n 1)
    [[ -n "$ts" ]] || die 1 "no snapshot to roll back"
    snap="$base/$ts"
  fi
  [[ -f "$snap/manifest.tsv" ]] || die 1 "snapshot has no manifest: $snap"
  note "rolling back $snap"
  mapfile -t lines < "$snap/manifest.tsv"
  i=${#lines[@]}
  while ((i > 0)); do
    i=$((i - 1))
    line=${lines[$i]}
    [[ -n "$line" ]] || continue
    [[ "$line" == \#* ]] && continue
    rollback_one "$line"
  done
  note "rollback finished"
  note "This script does not reboot."
}
