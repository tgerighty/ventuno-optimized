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
  grep -q -- '-m 5,2' "$ROOT/etc/default/earlyoom"
  grep -q -- '-s 10,5' "$ROOT/etc/default/earlyoom"
  grep -q -- '-r 300' "$ROOT/etc/default/earlyoom"
  grep -Fq -- '^(sshd|systemd|NetworkManager|adsprpcd|cdsprpcd)$' "$ROOT/etc/default/earlyoom"
  grep -Fq -- '^(llama-server|tensorfold|python.*)$' "$ROOT/etc/default/earlyoom"
  ! grep -q "'" "$ROOT/etc/default/earlyoom"
  ! grep -q -- '-M' "$ROOT/etc/default/earlyoom"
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

proc_pid() {
  local pid=$1
  mkdir -p "$ROOT/proc/$pid"
  printf '%s\n' "$2" > "$ROOT/proc/$pid/status"
  printf '%s' "$3" > "$ROOT/proc/$pid/cmdline"
}

@test "16 top RSS skips kernel threads and tolerates a bad smaps read" {
  proc_pid 100 $'Name:\tapp\nPPid:\t1\nVmRSS:\t1234 kB\n' "app"
  printf 'Pss:\t1100 kB\n' > "$ROOT/proc/100/smaps_rollup"
  proc_pid 200 $'Name:\tkworker\nPPid:\t2\nVmRSS:\t99999 kB\n' ""
  printf 'Pss:\t88888 kB\n' > "$ROOT/proc/200/smaps_rollup"
  proc_pid 201 $'Name:\tksoftirqd\nPPid:\t2\nVmRSS:\t66666 kB\n' "ksoftirqd"
  printf 'Pss:\t66666 kB\n' > "$ROOT/proc/201/smaps_rollup"
  proc_pid 2 $'Name:\tkthreadd\nPPid:\t0\nVmRSS:\t55555 kB\n' ""
  printf 'Pss:\t55555 kB\n' > "$ROOT/proc/2/smaps_rollup"
  proc_pid 300 $'Name:\treader\nPPid:\t1\nVmRSS:\t50 kB\n' "reader"
  rm -f -- "$ROOT/proc/300/smaps_rollup"
  mkdir -p "$ROOT/proc/300/smaps_rollup"
  run_vo --check
  [ "$status" -eq 0 ]
  [[ "$output" == *"pid=100 comm=app rss=1234 pss=1100"* ]]
  [[ "$output" == *"pid=300 comm=reader rss=50 pss=n/a"* ]]
  [[ "$output" != *"kworker"* ]]
  [[ "$output" != *"ksoftirqd"* ]]
  [[ "$output" != *"kthreadd"* ]]
  [[ "$output" != *"99999"* ]]
  [[ "$output" != *"88888"* ]]
  [[ "$output" != *"66666"* ]]
  [[ "$output" != *"55555"* ]]
  [[ "$output" != *"awk:"* ]]
}

@test "17 temp files are removed when the script exits early" {
  local tmp
  tmp=$(mktemp -d)
  export TMPDIR=$tmp
  as_root
  run_vo --apply --memory
  [ "$status" -eq 2 ]
  [[ "$output" == *"refusing to apply"* ]]
  [ -z "$(find "$tmp" -type f -print)" ]
  rm -rf -- "$tmp"
}

@test "18 multipathd skip checks only direct keep-list deps" {
  init_unit multipathd.socket enabled active
  mkdir -p "$MOCK_STATE/revdeps" "$MOCK_STATE/props/NetworkManager.service"
  printf '%s\n' "NetworkManager.service" > "$MOCK_STATE/revdeps/multipathd.service"
  run_vo --check --services
  [ "$status" -eq 0 ]
  [[ "$output" == *"will change: services disable_unit multipathd.service - "* ]]
  [[ "$output" == *"will change: services disable_unit multipathd.socket - "* ]]
  [[ "$output" != *"skipped (a keep-list unit depends on it): services disable_unit multipathd.service"* ]]
  printf '%s\n' "multipathd.service" > "$MOCK_STATE/props/NetworkManager.service/BindsTo"
  run_vo --check --services
  [ "$status" -eq 0 ]
  [[ "$output" == *"skipped (a keep-list unit depends on it): services disable_unit multipathd.service"* ]]
  [[ "$output" != *"disable_unit multipathd.socket"* ]]
}

@test "19 static fwupd is masked, check reports it done, rollback unmasks" {
  as_root
  init_unit fwupd.service static active
  mkdir -p "$MOCK_STATE/props/fwupd.service"
  printf 'static\n' > "$MOCK_STATE/props/fwupd.service/UnitFileState"
  run_vo --check --services
  [ "$status" -eq 0 ]
  [[ "$output" == *"will change: services disable_unit fwupd.service - mask static unit"* ]]
  run_vo --apply --yes --services
  [ "$status" -eq 0 ]
  grep -F "systemctl mask --now fwupd.service" "$MOCK_LOG"
  if grep -F "systemctl disable --now fwupd.service" "$MOCK_LOG"; then
    printf 'disable was used on a static unit\n' >&2
    return 1
  fi
  [ "$(awk 'NR==1 { print; exit }' "$MOCK_STATE/units/fwupd.service")" = "masked" ]
  [ "$(awk 'NR==2 { print; exit }' "$MOCK_STATE/units/fwupd.service")" = "inactive" ]
  run_vo --check --services
  [ "$status" -eq 0 ]
  [[ "$output" == *"already applied: services disable_unit fwupd.service - already masked"* ]]
  [[ "$output" != *"will change: services disable_unit fwupd.service"* ]]
  : > "$MOCK_LOG"
  run_vo --apply --yes --services
  [ "$status" -eq 0 ]
  [[ "$output" == *"already applied"* ]]
  if grep -E 'systemctl (mask|disable) .*fwupd\.service' "$MOCK_LOG"; then
    printf 'second apply changed fwupd\n' >&2
    return 1
  fi
  run_vo --rollback
  [ "$status" -eq 0 ]
  grep -F "systemctl unmask fwupd.service" "$MOCK_LOG"
  if grep -F "systemctl enable fwupd.service" "$MOCK_LOG"; then
    printf 'enable was used on static fwupd\n' >&2
    return 1
  fi
  [ "$(awk 'NR==1 { print; exit }' "$MOCK_STATE/units/fwupd.service")" = "static" ]
  [ "$(awk 'NR==2 { print; exit }' "$MOCK_STATE/units/fwupd.service")" = "active" ]
}

@test "20 duplicate report counts each inode once" {
  local sz cz n
  mkdir -p "$ROOT/data/models" "$ROOT/data/other"
  truncate -s 101M "$ROOT/data/models/a.gguf"
  ln "$ROOT/data/models/a.gguf" "$ROOT/data/other/a-link.gguf"
  truncate -s 101M "$ROOT/data/other/b.gguf"
  truncate -s 102M "$ROOT/data/models/c.gguf"
  ln "$ROOT/data/models/c.gguf" "$ROOT/data/other/c-link.gguf"
  [ "$(stat -c '%i' "$ROOT/data/models/a.gguf")" = "$(stat -c '%i' "$ROOT/data/other/a-link.gguf")" ]
  [ "$(stat -c '%i' "$ROOT/data/models/a.gguf")" != "$(stat -c '%i' "$ROOT/data/other/b.gguf")" ]
  sz=$(stat -c '%s' "$ROOT/data/models/a.gguf")
  cz=$(stat -c '%s' "$ROOT/data/models/c.gguf")
  run_vo --check
  [ "$status" -eq 0 ]
  [[ "$output" == *"path=$ROOT/data/models/a.gguf"* ]]
  [[ "$output" == *"path=$ROOT/data/other/b.gguf"* ]]
  [[ "$output" == *"suggestion=keep"* ]]
  [[ "$output" != *"a-link.gguf"* ]]
  [[ "$output" != *"c-link.gguf"* ]]
  [[ "$output" != *"reclaimable_bytes=${cz}"* ]]
  [[ "$output" == *"reclaimable_bytes=${sz}"* ]]
  [[ "$output" != *"reclaimable_bytes=$((sz * 2))"* ]]
  n=$(grep -c 'suggestion=' <<<"$output")
  [ "$n" -eq 2 ]
  [ -f "$ROOT/data/models/a.gguf" ]
  [ -f "$ROOT/data/other/a-link.gguf" ]
  [ -f "$ROOT/data/other/b.gguf" ]
  [ -f "$ROOT/data/models/c.gguf" ]
  [ -f "$ROOT/data/other/c-link.gguf" ]
}

@test "21 top RSS reads a procfs cmdline whose stat size is 0" {
  proc_pid 400 $'Name:\tsize0app\nPPid:\t1\nVmRSS:\t4321 kB\n' "x"
  rm -f -- "$ROOT/proc/400/cmdline"
  ln -s /proc/self/cmdline "$ROOT/proc/400/cmdline"
  [ ! -s "$ROOT/proc/400/cmdline" ]
  [ -n "$(tr -d '\0' < "$ROOT/proc/400/cmdline")" ]
  proc_pid 401 $'Name:\tkempty\nPPid:\t1\nVmRSS:\t77777 kB\n' ""
  [ ! -s "$ROOT/proc/401/cmdline" ]
  [ -z "$(tr -d '\0' < "$ROOT/proc/401/cmdline")" ]
  proc_pid 402 $'Name:\tppidtwok\nPPid:\t2\nVmRSS:\t88888 kB\n' "x"
  rm -f -- "$ROOT/proc/402/cmdline"
  ln -s /proc/self/cmdline "$ROOT/proc/402/cmdline"
  local err status output
  err=$(mktemp)
  status=0
  output=$("$REPO_ROOT/ventuno-optimize.sh" --check \
    --backup-dir /var/backups/ventuno-optimized \
    --data-dir /data 2>"$err") || status=$?
  [ "$status" -eq 0 ]
  [ ! -s "$err" ]
  rm -f -- "$err"
  [[ "$output" == *"pid=400 comm=size0app rss=4321 pss=n/a"* ]]
  [[ "$output" != *"kempty"* ]]
  [[ "$output" != *"ppidtwok"* ]]
  [[ "$output" != *"77777"* ]]
  [[ "$output" != *"88888"* ]]
}

@test "22 multipathd.socket is stopped with the service and restored" {
  run_vo --check --services
  [ "$status" -eq 0 ]
  [[ "$output" == *"will change: services disable_unit multipathd.service - "* ]]
  [[ "$output" != *"multipathd.socket"* ]]

  as_root
  init_unit multipathd.socket enabled active
  run_vo --check --services
  [ "$status" -eq 0 ]
  [[ "$output" == *"will change: services disable_unit multipathd.socket - disable and stop"* ]]
  awk '
    /will change: services disable_unit multipathd.socket/ { s = NR }
    /will change: services disable_unit multipathd.service/ { v = NR }
    END { exit !(s && v && s < v) }
  ' <<<"$output"
  local base rows
  base=$(grep -cve '^[[:space:]]*$' -e '^[[:space:]]*#' "$REPO_ROOT/config/candidate-units.txt")
  rows=$(grep -o 'will change: services disable_unit ' <<<"$output" | wc -l)
  # The socket is its own plan row, not folded into multipathd.service.
  [ "$rows" -eq $((base + 1)) ]

  run_vo --apply --yes --services
  [ "$status" -eq 0 ]
  grep -F "systemctl disable --now multipathd.socket" "$MOCK_LOG"
  grep -F "systemctl disable --now multipathd.service" "$MOCK_LOG"
  awk '
    /systemctl disable --now multipathd.socket/ { s = NR }
    /systemctl disable --now multipathd.service/ { v = NR }
    END { exit !(s && v && s < v) }
  ' "$MOCK_LOG"
  [ "$(awk 'NR==1 { print; exit }' "$MOCK_STATE/units/multipathd.socket")" = "disabled" ]
  [ "$(awk 'NR==2 { print; exit }' "$MOCK_STATE/units/multipathd.socket")" = "inactive" ]
  local snap
  snap=$(find "$ROOT/var/backups/ventuno-optimized" -mindepth 1 -maxdepth 1 -type d)
  grep -F $'services\tdisable_unit\tmultipathd.socket\tenabled:active:' "$snap/manifest.tsv"

  run_vo --rollback
  [ "$status" -eq 0 ]
  grep -F "systemctl enable multipathd.socket" "$MOCK_LOG"
  grep -F "systemctl start multipathd.socket" "$MOCK_LOG"
  [ "$(awk 'NR==1 { print; exit }' "$MOCK_STATE/units/multipathd.socket")" = "enabled" ]
  [ "$(awk 'NR==2 { print; exit }' "$MOCK_STATE/units/multipathd.socket")" = "active" ]

  local cfg
  cfg=$(mktemp -d)
  cp -a "$REPO_ROOT/config/." "$cfg/"
  printf '%s\n' "multipathd.socket" >> "$cfg/keep-units.txt"
  export VENTUNO_CONFIG_DIR=$cfg
  : > "$MOCK_LOG"
  run_vo --check --services
  [ "$status" -eq 0 ]
  [[ "$output" == *"skipped (on the keep list): services disable_unit multipathd.socket"* ]]
  run_vo --apply --yes --services
  [ "$status" -eq 0 ]
  if grep -F "systemctl disable --now multipathd.socket" "$MOCK_LOG"; then
    printf 'disabled keep-list socket\n' >&2
    rm -rf -- "$cfg"
    return 1
  fi
  [ "$(awk 'NR==1 { print; exit }' "$MOCK_STATE/units/multipathd.socket")" = "enabled" ]
  [ "$(awk 'NR==2 { print; exit }' "$MOCK_STATE/units/multipathd.socket")" = "active" ]
  rm -rf -- "$cfg"
}

@test "23 service plan rows match listed units and unset memory is n/a" {
  mkdir -p "$MOCK_STATE/props/apport.service" "$MOCK_STATE/props/kerneloops.service" "$MOCK_STATE/props/rtkit-daemon.service"
  printf '18446744073709551615\n' > "$MOCK_STATE/props/apport.service/MemoryCurrent"
  printf ' \n' > "$MOCK_STATE/props/kerneloops.service/MemoryCurrent"
  : > "$MOCK_STATE/props/rtkit-daemon.service/MemoryCurrent"
  run_vo --check --services
  [ "$status" -eq 0 ]
  [[ "$output" == *"apport.service n/a"* ]]
  [[ "$output" == *"kerneloops.service n/a"* ]]
  [[ "$output" == *"rtkit-daemon.service n/a"* ]]
  [[ "$output" == *"udisks2.service n/a"* ]]
  [[ "$output" != *"18446744073709551615"* ]]
  local base rows u
  base=$(grep -cve '^[[:space:]]*$' -e '^[[:space:]]*#' "$REPO_ROOT/config/candidate-units.txt")
  rows=$(grep -o 'will change: services disable_unit ' <<<"$output" | wc -l)
  [ "$rows" -eq "$base" ]
  while IFS= read -r u; do
    [[ -n "$u" ]] || continue
    [[ "$output" == *"will change: services disable_unit $u - "* ]]
  done < "$REPO_ROOT/config/candidate-units.txt"

  run_vo --check --services --json
  [ "$status" -eq 0 ]
  [[ "$output" != *"18446744073709551615"* ]]
  [[ "$output" == *"apport.service n/a"* ]]
  rows=$(grep -o 'will change: services disable_unit ' <<<"$output" | wc -l)
  [ "$rows" -eq "$base" ]
  rows=$(grep -o '{"module":"services","action":"disable_unit","target":"[^"]*","state":"will_change"' <<<"$output" | wc -l)
  [ "$rows" -eq "$base" ]

  as_root
  run_vo --apply --yes --services
  [ "$status" -eq 0 ]
  [[ "$output" == *"disabled apport.service (n/a memory, n/a cpu ns)"* ]]
  [[ "$output" != *"18446744073709551615"* ]]
  local snap
  snap=$(find "$ROOT/var/backups/ventuno-optimized" -mindepth 1 -maxdepth 1 -type d)
  grep -F $'apport.service\tenabled\tactive\tn/a\t' "$snap/units-state.tsv"
  grep -F 'mem=n/a' "$snap/manifest.tsv"
  if grep -F '18446744073709551615' "$snap/manifest.tsv" "$snap/units-state.tsv"; then
    return 1
  fi
}

@test "24 earlyoom try-restart runs after the config write and on rollback" {
  as_root
  mkdir -p "$ROOT/etc/default"
  printf '%s\n' 'EARLYOOM_ARGS="-r 3600"' > "$ROOT/etc/default/earlyoom"
  run_vo --apply --yes --memory
  [ "$status" -eq 0 ]
  grep -F "systemctl try-restart earlyoom.service" "$MOCK_LOG"
  if grep -E '(^| )restart earlyoom\.service$' "$MOCK_LOG"; then
    printf 'used restart, which starts a stopped earlyoom\n' >&2
    return 1
  fi
  # Recorded at the try-restart call. Old -r 3600 would mean the restart ran before the write.
  grep -q -- '-m 5,2' "$MOCK_STATE/earlyoom-restart-1"
  grep -q -- '-s 10,5' "$MOCK_STATE/earlyoom-restart-1"
  grep -q -- '-r 300' "$MOCK_STATE/earlyoom-restart-1"
  if grep -q -- '-r 3600' "$MOCK_STATE/earlyoom-restart-1"; then
    printf 'try-restart saw the old earlyoom config\n' >&2
    return 1
  fi

  : > "$MOCK_LOG"
  run_vo --apply --yes --memory
  [ "$status" -eq 0 ]
  if grep -F "systemctl try-restart earlyoom.service" "$MOCK_LOG"; then
    printf 'try-restart ran when the config was already written\n' >&2
    return 1
  fi
  [ ! -e "$MOCK_STATE/earlyoom-restart-2" ]

  run_vo --rollback
  [ "$status" -eq 0 ]
  grep -F "systemctl try-restart earlyoom.service" "$MOCK_LOG"
  grep -q -- '-r 3600' "$MOCK_STATE/earlyoom-restart-2"
  if grep -q -- '-r 300' "$MOCK_STATE/earlyoom-restart-2"; then
    printf 'rollback try-restart ran before the old config was restored\n' >&2
    return 1
  fi
  grep -q -- '-r 3600' "$ROOT/etc/default/earlyoom"
}

@test "25 reset-failed is logged only for units apply stopped" {
  as_root
  run_vo --apply --yes --services
  [ "$status" -eq 0 ]
  grep -F "systemctl reset-failed adbd.service" "$MOCK_LOG"
  if grep -F "systemctl reset-failed ssh.service" "$MOCK_LOG"; then
    printf 'reset-failed on a keep-list unit\n' >&2
    return 1
  fi
  if grep -F "systemctl reset-failed docker.service" "$MOCK_LOG"; then
    printf 'reset-failed on docker, which this apply did not stop\n' >&2
    return 1
  fi
  if grep -F "systemctl reset-failed earlyoom.service" "$MOCK_LOG"; then
    printf 'reset-failed on earlyoom, which this apply did not stop\n' >&2
    return 1
  fi
  awk '
    /systemctl (disable --now|mask --now) / { pending[$NF] = 1; next }
    /systemctl reset-failed / {
      if (!pending[$NF]) exit 1
      delete pending[$NF]
      seen++
    }
    END { exit !(seen > 0 && length(pending) == 0) }
  ' "$MOCK_LOG"
}

@test "26 read-ahead udev rule matches whole nvme disks only" {
  local rule="$REPO_ROOT/config/udev-99-nvme-read-ahead.rules"
  grep -F 'ACTION=="add|change"' "$rule"
  grep -F 'SUBSYSTEM=="block"' "$rule"
  grep -F 'KERNEL=="nvme*"' "$rule"
  grep -F 'ENV{DEVTYPE}=="disk"' "$rule"
  grep -F 'ATTR{queue/read_ahead_kb}="8192"' "$rule"
  if grep -F 'KERNEL=="nvme*", ATTR{queue/read_ahead_kb}="8192"' "$rule"; then
    printf 'rule still matches every nvme name, including partitions\n' >&2
    return 1
  fi
  as_root
  run_vo --apply --yes --cpu
  [ "$status" -eq 0 ]
  grep -F 'ENV{DEVTYPE}=="disk"' "$ROOT/etc/udev/rules.d/99-nvme-read-ahead.rules"
  [ "$(tr -d '[:space:]' < "$ROOT/sys/block/nvme0n1/queue/read_ahead_kb")" = "8192" ]
  [ "$(tr -d '[:space:]' < "$ROOT/sys/block/mmcblk0/queue/read_ahead_kb")" = "128" ]
}
