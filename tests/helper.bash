#!/usr/bin/env bash

init_unit() {
  mkdir -p "$MOCK_STATE/units"
  printf '%s\n%s\n' "$2" "$3" > "$MOCK_STATE/units/$1"
}

setup() {
  REPO_ROOT=$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)
  cd "$REPO_ROOT"
  ROOT=$(mktemp -d)
  MOCK_STATE=$(mktemp -d)
  MOCK_LOG=$MOCK_STATE/calls.log
  : > "$MOCK_LOG"
  export REPO_ROOT ROOT MOCK_STATE MOCK_LOG
  export VENTUNO_ROOT=$ROOT
  export VENTUNO_MOCK_LOG=$MOCK_LOG
  export VENTUNO_MOCK_STATE=$MOCK_STATE
  export VENTUNO_CPU_SAMPLE_SECONDS=0
  unset VENTUNO_ASSUME_ROOT
  unset VENTUNO_CONFIG_DIR
  export PATH="$REPO_ROOT/tests/mocks:${PATH}"

  mkdir -p \
    "$ROOT/etc/rsyslog.d" \
    "$ROOT/proc/pressure" \
    "$ROOT/sys/block/nvme0n1/queue" \
    "$ROOT/sys/block/mmcblk0/queue" \
    "$ROOT/sys/devices/system/cpu/cpufreq/policy0" \
    "$ROOT/var/log" \
    "$ROOT/var/lib/snapd/snaps" \
    "$ROOT/data/models"

  cp "$REPO_ROOT/tests/fixtures/os-release" "$ROOT/etc/os-release"
  cp "$REPO_ROOT/tests/fixtures/meminfo" "$ROOT/proc/meminfo"
  cp "$REPO_ROOT/tests/fixtures/swaps" "$ROOT/proc/swaps"
  cp "$REPO_ROOT/tests/fixtures/mounts" "$ROOT/proc/mounts"
  cp "$REPO_ROOT/tests/fixtures/pressure-memory" "$ROOT/proc/pressure/memory"
  cp "$REPO_ROOT/tests/fixtures/loadavg" "$ROOT/proc/loadavg"
  cp "$REPO_ROOT/tests/fixtures/stat" "$ROOT/proc/stat"
  cp "$REPO_ROOT/tests/fixtures/snaps.txt" "$MOCK_STATE/snaps.txt"
  printf 'performance\n' > "$ROOT/sys/devices/system/cpu/cpufreq/policy0/scaling_governor"
  printf '128\n' > "$ROOT/sys/block/nvme0n1/queue/read_ahead_kb"
  printf '128\n' > "$ROOT/sys/block/mmcblk0/queue/read_ahead_kb"
  printf '# default\n' > "$ROOT/etc/rsyslog.d/50-default.conf"
  printf 'log line\n' > "$ROOT/var/log/syslog"

  local u
  while IFS= read -r u; do
    [[ -n "$u" ]] || continue
    init_unit "$u" enabled active
  done < <(
    cat \
      "$REPO_ROOT/config/keep-units.txt" \
      "$REPO_ROOT/config/candidate-units.txt" \
      "$REPO_ROOT/config/candidate-timers.txt"
  )
  init_unit rsyslog.service enabled active
  init_unit docker.service enabled active
  init_unit docker.socket enabled active
  init_unit containerd.service enabled active
  init_unit apt-daily.timer enabled active
  init_unit apt-daily-upgrade.timer enabled active
}

teardown() {
  case "${ROOT:-}" in
    /tmp/*|/var/tmp/*) rm -rf -- "$ROOT" ;;
  esac
  case "${MOCK_STATE:-}" in
    /tmp/*|/var/tmp/*) rm -rf -- "$MOCK_STATE" ;;
  esac
}

as_root() {
  export VENTUNO_ASSUME_ROOT=1
}

run_vo() {
  run "$REPO_ROOT/ventuno-optimize.sh" "$@" \
    --backup-dir /var/backups/ventuno-optimized \
    --data-dir /data
}

tree_sig() {
  (
    cd "$ROOT" || exit 1
    find . -print | LC_ALL=C sort | while IFS= read -r f; do
      if [[ -f "$f" ]]; then
        stat -c '%n %a' "$f"
        /usr/bin/sha256sum "$f"
      else
        printf 'dir %s\n' "$f"
      fi
    done
  )
}

refute_writes() {
  if grep -E '(^|[[:space:]])(disable|stop|restart|start|vacuum|swapon|swapoff|mkswap|fallocate)([[:space:]]|$)|sysctl -w|blockdev --setra|apt-get install|daemon-reload|snap remove|systemctl enable' "$MOCK_LOG"; then
    printf 'unexpected write calls in mock log\n' >&2
    return 1
  fi
  return 0
}

snap_count() {
  if [[ ! -d "$ROOT/var/backups/ventuno-optimized" ]]; then
    printf '0\n'
    return 0
  fi
  find "$ROOT/var/backups/ventuno-optimized" -mindepth 1 -maxdepth 1 -type d | wc -l
}
