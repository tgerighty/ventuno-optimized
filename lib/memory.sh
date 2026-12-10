#!/usr/bin/env bash
# Memory module: zram, sysctl, earlyoom, optional NVMe swap. Never swap on the eMMC root.
if [[ -z "${VENTUNO_COMMON_LOADED:-}" ]]; then
  _here=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
  # shellcheck source=SCRIPTDIR/common.sh
  source "$_here/common.sh"
fi

EARLYOOM_AVOID='^(sshd|systemd|NetworkManager|adsprpcd|cdsprpcd)$'
EARLYOOM_PREFER='^(llama-server|tensorfold|python.*)$'

validate_earlyoom() {
  local sample tmpl
  for sample in sshd systemd NetworkManager adsprpcd cdsprpcd; do
    [[ "$sample" =~ $EARLYOOM_AVOID ]] || die 1 "earlyoom avoid regex rejected $sample"
  done
  for sample in llama-server tensorfold python3; do
    [[ "$sample" =~ $EARLYOOM_PREFER ]] || die 1 "earlyoom prefer regex rejected $sample"
  done
  tmpl=$CONFIG_DIR/earlyoom.default
  [[ -f "$tmpl" ]] || die 1 "missing earlyoom template"
  grep -q -- '-m 5,2' "$tmpl" || die 1 "earlyoom template missing -m 5,2"
  grep -q -- '-s 10,5' "$tmpl" || die 1 "earlyoom template missing -s 10,5"
  grep -q -- '-r 300' "$tmpl" || die 1 "earlyoom template missing -r 300"
  # systemd splits $EARLYOOM_ARGS and does not strip quotes (earlyoom #380).
  if grep -q "'" "$tmpl"; then
    die 1 "earlyoom template quotes a regex"
  fi
  # earlyoom uses the lower of -m and -M, so -M must not cap the percent.
  if grep -q -- '-M' "$tmpl"; then
    die 1 "earlyoom template sets -M"
  fi
  grep -Fq -- "$EARLYOOM_AVOID" "$tmpl" || die 1 "earlyoom template avoid list mismatch"
  grep -Fq -- "$EARLYOOM_PREFER" "$tmpl" || die 1 "earlyoom template prefer list mismatch"
}

zram_present() {
  local out
  out=$(zramctl 2>/dev/null || true)
  [[ "$out" == *zram* ]]
}

ours_zram() {
  local conf
  conf=$(p /etc/systemd/zram-generator.conf)
  zram_present && [[ -f "$conf" ]] && grep -q 'ventuno-optimized' "$conf"
}

has_foreign_swap() {
  local swaps s
  swaps=$(p /proc/swaps)
  [[ -r "$swaps" ]] || return 1
  while read -r s _; do
    [[ -n "$s" ]] || continue
    [[ "$s" == "Filename" ]] && continue
    if [[ "$s" == *zram* ]] && ours_zram; then
      continue
    fi
    if [[ "$s" == "$DATA_DIR/swapfile" || "$s" == "$(p "$DATA_DIR/swapfile")" ]]; then
      continue
    fi
    return 0
  done < "$swaps"
  return 1
}

data_on_nvme() {
  local mounts dev mp best_len best_dev
  mounts=$(p /proc/mounts)
  [[ -r "$mounts" ]] || return 1
  best_len=0
  best_dev=""
  while read -r dev mp _; do
    [[ -n "${mp:-}" ]] || continue
    case "$DATA_DIR" in
      "$mp"|"$mp"/*)
        if ((${#mp} > best_len)); then
          best_len=${#mp}
          best_dev=$dev
        fi
        ;;
    esac
  done < "$mounts"
  [[ "$best_dev" == *nvme* ]]
}

df_avail() {
  df -B1 -P -- "$1" 2>/dev/null | awk 'NR == 2 { print $4 }'
}

sysctl_value() {
  sysctl -n "$1" 2>/dev/null || true
}

want_sysctl() {
  case "$1" in
    vm.swappiness) printf '150' ;;
    vm.page-cluster) printf '0' ;;
    vm.watermark_boost_factor) printf '0' ;;
    *) return 1 ;;
  esac
}

mod_memory_plan() {
  local conf tmpl key cur want dest st ac avail need
  if has_foreign_swap; then
    plan_add memory zram_pkg systemd-zram-generator skipped "existing swap kept"
    plan_add memory zram_conf /etc/systemd/zram-generator.conf skipped "existing swap kept"
    plan_add memory zram_on /dev/zram0 skipped "existing swap kept"
  else
    if pkg_installed systemd-zram-generator; then
      plan_add memory zram_pkg systemd-zram-generator already_applied "package installed"
    else
      plan_add memory zram_pkg systemd-zram-generator will_change "install systemd-zram-generator"
    fi
    conf=/etc/systemd/zram-generator.conf
    tmpl=$CONFIG_DIR/zram-generator.conf
    if [[ -f "$(p "$conf")" ]] && cmp -s -- "$tmpl" "$(p "$conf")"; then
      plan_add memory zram_conf "$conf" already_applied "zram config matches"
    else
      plan_add memory zram_conf "$conf" will_change "zram zstd at half of RAM, priority 100"
    fi
    if ours_zram || { zram_present && [[ -f "$(p "$conf")" ]] && cmp -s -- "$tmpl" "$(p "$conf")"; }; then
      plan_add memory zram_on /dev/zram0 already_applied "zram device present"
    else
      plan_add memory zram_on /dev/zram0 will_change "start zram0"
    fi
  fi

  conf=/etc/sysctl.d/90-ventuno-optimized.conf
  tmpl=$CONFIG_DIR/sysctl-90-ventuno-optimized.conf
  if [[ -f "$(p "$conf")" ]] && cmp -s -- "$tmpl" "$(p "$conf")"; then
    plan_add memory sysctl_conf "$conf" already_applied "sysctl file matches"
  else
    plan_add memory sysctl_conf "$conf" will_change "write swappiness, page-cluster, watermark"
  fi
  for key in vm.swappiness vm.page-cluster vm.watermark_boost_factor; do
    want=$(want_sysctl "$key")
    cur=$(sysctl_value "$key")
    if [[ "$cur" == "$want" ]]; then
      plan_add memory sysctl_set "$key" already_applied "already $want"
    else
      plan_add memory sysctl_set "$key" will_change "$want"
    fi
  done

  if pkg_installed earlyoom; then
    plan_add memory earlyoom_pkg earlyoom already_applied "package installed"
  else
    plan_add memory earlyoom_pkg earlyoom will_change "install earlyoom"
  fi
  dest=/etc/default/earlyoom
  tmpl=$CONFIG_DIR/earlyoom.default
  if [[ -f "$(p "$dest")" ]] && cmp -s -- "$tmpl" "$(p "$dest")"; then
    plan_add memory earlyoom_conf "$dest" already_applied "earlyoom config matches"
  else
    plan_add memory earlyoom_conf "$dest" will_change "write earlyoom args"
  fi
  if unit_exists earlyoom.service; then
    st=$(unit_enabled_state earlyoom.service)
    ac=$(unit_active_state earlyoom.service)
    if [[ "$st" == "enabled" && "$ac" == "active" ]]; then
      plan_add memory earlyoom_on earlyoom.service already_applied "earlyoom enabled and active"
    else
      plan_add memory earlyoom_on earlyoom.service will_change "enable and start earlyoom"
    fi
  else
    plan_add memory earlyoom_on earlyoom.service will_change "enable and start earlyoom"
  fi

  if [[ "$WITH_NVME_SWAP" -ne 1 ]]; then
    plan_add memory nvme_swap "$DATA_DIR/swapfile" skipped "flag off"
    return 0
  fi
  if ! data_on_nvme; then
    plan_add memory nvme_swap "$DATA_DIR/swapfile" skipped "data dir is not on NVMe (refusing eMMC swap)"
    return 0
  fi
  avail=$(df_avail "$(p "$DATA_DIR")")
  need=$(((4 + 20) * 1024 * 1024 * 1024))
  if [[ -z "$avail" || "$avail" -lt "$need" ]]; then
    plan_add memory nvme_swap "$DATA_DIR/swapfile" skipped "free space below 4 GiB plus 20 GiB reserve"
  elif [[ -f "$(p "$DATA_DIR/swapfile")" ]]; then
    plan_add memory nvme_swap "$DATA_DIR/swapfile" already_applied "swapfile exists"
  else
    plan_add memory nvme_swap "$DATA_DIR/swapfile" will_change "create 4 GiB swapfile priority 10"
  fi
}

apply_memory_one() {
  local action=$1 target=$2 detail=$3 bak rc old want path fstab marker line
  case "$action" in
    zram_pkg|earlyoom_pkg)
      rc=0
      apt_install "$target" || rc=$?
      if [[ "$rc" -eq 0 ]]; then
        manifest_add memory install_pkg "$target" "absent" "installed" "-"
        note "installed $target"
      elif [[ "$rc" -eq 2 ]]; then
        note "left $target uninstalled"
      fi
      ;;
    zram_conf)
      bak=""
      if bak=$(install_template "$target" "$CONFIG_DIR/zram-generator.conf"); then
        manifest_add memory write_file "$target" "previous" "installed" "$bak"
        note "wrote $target"
      fi
      ;;
    zram_on)
      systemctl daemon-reload </dev/null || note "daemon-reload failed"
      if systemctl start systemd-zram-setup@zram0.service </dev/null; then
        manifest_add memory zram_on /dev/zram0 "off" "on" "-"
        note "started zram0"
      else
        manifest_add memory zram_on /dev/zram0 "off" "start-failed" "-"
        note "could not start zram; reboot needed"
      fi
      ;;
    sysctl_conf)
      bak=""
      if bak=$(install_template "$target" "$CONFIG_DIR/sysctl-90-ventuno-optimized.conf"); then
        manifest_add memory write_file "$target" "previous" "installed" "$bak"
        note "wrote $target"
      fi
      ;;
    sysctl_set)
      want=$detail
      old=$(sysctl_value "$target")
      [[ -n "$old" ]] || old="unset"
      sysctl -w "${target}=${want}" >/dev/null
      manifest_add memory sysctl_set "$target" "$old" "$want" "-"
      note "set ${target}=${want}"
      ;;
    earlyoom_conf)
      bak=""
      if bak=$(install_template "$target" "$CONFIG_DIR/earlyoom.default"); then
        manifest_add memory write_file "$target" "previous" "installed" "$bak"
        note "wrote $target"
        # try-restart: reload if running. Do not start a stopped unit, and do not fail if it is missing.
        systemctl try-restart earlyoom.service </dev/null || note "could not restart earlyoom"
      fi
      ;;
    earlyoom_on)
      old=$(unit_combo "$target")
      systemctl enable --now "$target" </dev/null || die 1 "failed to enable $target"
      manifest_add memory enable_unit "$target" "$old" "$(unit_combo "$target")" "-"
      note "enabled $target"
      ;;
    nvme_swap)
      if ! data_on_nvme; then
        note "skipped nvme swap: data dir is not on NVMe"
        return 0
      fi
      local avail need
      avail=$(df_avail "$(p "$DATA_DIR")")
      need=$(((4 + 20) * 1024 * 1024 * 1024))
      if [[ -z "$avail" || "$avail" -lt "$need" ]]; then
        note "skipped nvme swap: free space below 4 GiB plus 20 GiB reserve"
        return 0
      fi
      path=$(p "$DATA_DIR/swapfile")
      mkdir -p -- "$(dirname -- "$path")"
      fallocate -l 4G -- "$path" || die 1 "fallocate failed for $path"
      chmod 600 -- "$path"
      mkswap "$path" >/dev/null || die 1 "mkswap failed"
      swapon -p 10 -- "$path" || die 1 "swapon failed"
      fstab=$(p /etc/fstab)
      marker="# ventuno-optimized-nvme-swap"
      line="${DATA_DIR}/swapfile none swap sw,pri=10 0 0 ${marker}"
      bak=$(backup_existing /etc/fstab)
      mkdir -p -- "$(dirname -- "$fstab")"
      if [[ ! -f "$fstab" ]] || ! grep -q 'ventuno-optimized-nvme-swap' "$fstab"; then
        printf '%s\n' "$line" >> "$fstab"
      fi
      manifest_add memory write_file /etc/fstab "previous" "swap-line" "$bak"
      manifest_add memory swapfile_on "$DATA_DIR/swapfile" "absent" "active" "-"
      note "created $DATA_DIR/swapfile"
      ;;
    *)
      note "skip unknown memory action $action"
      ;;
  esac
}
