#!/usr/bin/env bats

load 'helper'

@test "1 no flags is check and changes nothing" {
  local before after
  before=$(tree_sig)
  run "$REPO_ROOT/ventuno-optimize.sh"
  after=$(tree_sig)
  [ "$status" -eq 0 ]
  [ "$before" = "$after" ]
  refute_writes
}

@test "2 check prints RAM, disk, CPU, planned changes, and duplicates" {
  run "$REPO_ROOT/ventuno-optimize.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"== RAM =="* ]]
  [[ "$output" == *"== Disk =="* ]]
  [[ "$output" == *"== CPU =="* ]]
  [[ "$output" == *"== Planned changes =="* ]]
  [[ "$output" == *"== Duplicate report =="* ]]
  [[ "$output" == *"Deletes need the owner's approval. This script deletes nothing."* ]]
}

@test "3 apply without root exits 2" {
  if [[ "$(id -u)" -eq 0 ]]; then
    run runuser -u nobody --preserve-environment -- "$REPO_ROOT/ventuno-optimize.sh" --apply
  else
    run "$REPO_ROOT/ventuno-optimize.sh" --apply
  fi
  [ "$status" -eq 2 ]
  [[ "$output" == *"root"* ]]
}

@test "4 apply memory writes zram, sysctl, and earlyoom and keeps a backup" {
  as_root
  run_vo --apply --yes --memory
  [ "$status" -eq 0 ]
  grep -q 'zram-size = ram / 2' "$ROOT/etc/systemd/zram-generator.conf"
  grep -q 'compression-algorithm = zstd' "$ROOT/etc/systemd/zram-generator.conf"
  grep -q 'swap-priority = 100' "$ROOT/etc/systemd/zram-generator.conf"
  grep -q 'vm.swappiness = 150' "$ROOT/etc/sysctl.d/90-ventuno-optimized.conf"
  grep -q 'vm.page-cluster = 0' "$ROOT/etc/sysctl.d/90-ventuno-optimized.conf"
  grep -q 'vm.watermark_boost_factor = 0' "$ROOT/etc/sysctl.d/90-ventuno-optimized.conf"
  grep -q -- '-m 1' "$ROOT/etc/default/earlyoom"
  grep -q -- '-M 1048576' "$ROOT/etc/default/earlyoom"
  grep -q -- '-r 300' "$ROOT/etc/default/earlyoom"
  local snap
  snap=$(find "$ROOT/var/backups/ventuno-optimized" -mindepth 1 -maxdepth 1 -type d)
  [ -f "$snap/manifest.tsv" ]
  [ "$(stat -c '%a' "$snap")" = "700" ]
}

@test "5 second apply says already applied and does not make a new snapshot" {
  as_root
  run_vo --apply --yes
  [ "$status" -eq 0 ]
  [ "$(snap_count)" -eq 1 ]
  [ "$(awk 'NR==1 { print; exit }' "$MOCK_STATE/units/apt-daily.timer")" = "enabled" ]
  [ "$(tr -d '[:space:]' < "$ROOT/sys/block/mmcblk0/queue/read_ahead_kb")" = "128" ]
  run_vo --apply --yes
  [ "$status" -eq 0 ]
  [[ "$output" == *"already applied"* ]]
  [ "$(snap_count)" -eq 1 ]
}

@test "6 services apply never disables a keep-list unit" {
  as_root
  run_vo --apply --yes --services
  [ "$status" -eq 0 ]
  local u
  while IFS= read -r u; do
    [[ -n "$u" ]] || continue
    if grep -F "systemctl disable --now $u" "$MOCK_LOG"; then
      printf 'disabled keep-list unit %s\n' "$u" >&2
      return 1
    fi
  done < "$REPO_ROOT/config/keep-units.txt"
  grep -F "systemctl disable --now apport.service" "$MOCK_LOG"
}

@test "7 keep and candidate overlap exits 1" {
  local cfg
  cfg=$(mktemp -d)
  cp -a "$REPO_ROOT/config/." "$cfg/"
  printf '\n%s\n' "ssh.service" >> "$cfg/candidate-units.txt"
  export VENTUNO_CONFIG_DIR=$cfg
  run "$REPO_ROOT/ventuno-optimize.sh" --check
  [ "$status" -eq 1 ]
  [[ "$output" == *"overlap"* ]]
  rm -rf -- "$cfg"
}

@test "8 disk apply writes journald config, vacuums, and does not delete models" {
  as_root
  mkdir -p "$ROOT/data/models"
  printf 'model-bytes\n' > "$ROOT/data/models/helper.gguf"
  run_vo --apply --yes --disk
  [ "$status" -eq 0 ]
  grep -q 'SystemMaxUse=200M' "$ROOT/etc/systemd/journald.conf.d/90-ventuno-optimized.conf"
  grep -q 'SystemKeepFree=1G' "$ROOT/etc/systemd/journald.conf.d/90-ventuno-optimized.conf"
  grep -q 'ForwardToSyslog=no' "$ROOT/etc/systemd/journald.conf.d/90-ventuno-optimized.conf"
  grep -q 'Storage=persistent' "$ROOT/etc/systemd/journald.conf.d/90-ventuno-optimized.conf"
  grep -F 'journalctl --vacuum-size=200M' "$MOCK_LOG"
  [ "$(cat "$ROOT/data/models/helper.gguf")" = "model-bytes" ]
}

@test "9 duplicate report finds same-hash files and deletes none" {
  mkdir -p "$ROOT/data/models" "$ROOT/data/other"
  truncate -s 101M "$ROOT/data/models/a.gguf"
  truncate -s 101M "$ROOT/data/other/b.gguf"
  run_vo --check
  [ "$status" -eq 0 ]
  [[ "$output" == *"$ROOT/data/models/a.gguf"* ]]
  [[ "$output" == *"$ROOT/data/other/b.gguf"* ]]
  [[ "$output" == *"suggestion=keep"* ]]
  [[ "$output" == *"Deletes need the owner's approval. This script deletes nothing."* ]]
  [ -f "$ROOT/data/models/a.gguf" ]
  [ -f "$ROOT/data/other/b.gguf" ]
}

@test "10 docker is not disabled without --with-docker-removal" {
  as_root
  run_vo --apply --yes
  [ "$status" -eq 0 ]
  if grep -E 'systemctl disable --now (docker\.service|docker\.socket|containerd\.service)' "$MOCK_LOG"; then
    return 1
  fi
  [ "$(awk 'NR==1 { print; exit }' "$MOCK_STATE/units/docker.service")" = "enabled" ]
}

@test "11 desktop snaps are not removed without --remove-desktop-snaps" {
  as_root
  run_vo --apply --yes --disk
  [ "$status" -eq 0 ]
  if grep -E 'snap remove firefox( |$)' "$MOCK_LOG"; then
    return 1
  fi
  grep -q '^firefox ' "$MOCK_STATE/snaps.txt"
}

@test "12 nvme swap is off by default and skipped when free space is low" {
  as_root
  run_vo --apply --yes --memory
  [ "$status" -eq 0 ]
  [ ! -e "$ROOT/data/swapfile" ]
  if grep -E '(^|[[:space:]])swapon([[:space:]]|$)' "$MOCK_LOG"; then
    return 1
  fi
  : > "$MOCK_LOG"
  export VENTUNO_MOCK_DF_AVAIL=$((1024 * 1024 * 1024))
  run_vo --apply --yes --memory --with-nvme-swap
  [ "$status" -eq 0 ]
  [[ "$output" == *"free space below 4 GiB plus 20 GiB reserve"* ]]
  [ ! -e "$ROOT/data/swapfile" ]
  if grep -E '(^|[[:space:]])fallocate([[:space:]]|$)' "$MOCK_LOG"; then
    return 1
  fi
}

@test "13 rollback restores files and unit state" {
  as_root
  run_vo --apply --yes --memory --services
  [ "$status" -eq 0 ]
  [ -f "$ROOT/etc/systemd/zram-generator.conf" ]
  [ "$(awk 'NR==1 { print; exit }' "$MOCK_STATE/units/adbd.service")" = "disabled" ]
  run_vo --rollback
  [ "$status" -eq 0 ]
  [ ! -f "$ROOT/etc/systemd/zram-generator.conf" ]
  [ ! -f "$ROOT/etc/sysctl.d/90-ventuno-optimized.conf" ]
  [ ! -f "$ROOT/etc/default/earlyoom" ]
  [ "$(awk 'NR==1 { print; exit }' "$MOCK_STATE/units/adbd.service")" = "enabled" ]
  [ "$(awk 'NR==2 { print; exit }' "$MOCK_STATE/units/adbd.service")" = "active" ]
}

@test "14 rollback reports items it cannot restore" {
  as_root
  run_vo --apply --yes --disk
  [ "$status" -eq 0 ]
  run_vo --rollback
  [ "$status" -eq 0 ]
  [[ "$output" == *"could not restore"* ]]
  [[ "$output" == *"journal"* ]]
}

@test "15 privacy check scans the repo" {
  run "$REPO_ROOT/scripts/privacy-check.sh"
  [ "$status" -eq 0 ]
}

@test "privacy script rejects a bad fixture generated at runtime" {
  local d octet
  d=$(mktemp -d)
  octet=10
  printf 'board at %s.%s.%s.%s\n' "$octet" 1 2 3 > "$d/bad.txt"
  run "$REPO_ROOT/scripts/privacy-check.sh" "$d"
  [ "$status" -ne 0 ]
  rm -rf -- "$d"
}
