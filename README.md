# ventuno-optimized

Safe, idempotent RAM, disk, and CPU tuning for Arduino Ventuno boards.
The goal is the most free RAM, disk, and CPU for inference.

The default mode is `--check`. It changes nothing. `--apply` writes a backup
snapshot and can be undone with `--rollback`. A second `--apply` that finds
nothing left to do prints `already applied` and does not take a new snapshot.

The script deletes no model files. It never reboots.

## Quick start

```sh
sudo ./ventuno-optimize.sh --check
sudo ./ventuno-optimize.sh --apply
sudo ./ventuno-optimize.sh --rollback
```

`--check` prints board facts, a before report (RAM, disk, CPU), the planned
changes, and a duplicate-file report. `--apply` asks for confirmation unless
you pass `--yes`. `--rollback` with no timestamp restores the latest snapshot.
`--apply` and `--rollback` need root.

## Modules and flags

No module flag means all four modules.

| Flag | Meaning |
|---|---|
| `--check` | Dry run. Default. Changes nothing. |
| `--apply` | Apply planned changes. Needs root. Asks unless `--yes`. |
| `--rollback [TS]` | Restore the latest snapshot, or the one named `TS`. Needs root. |
| `--memory` | zram, sysctl, earlyoom, optional NVMe swap. |
| `--disk` | Journal cap, rsyslog, old snap revisions. |
| `--services` | Disable candidate units that are not on the keep list. |
| `--cpu` | Report the CPU governor. Disable noisy timers. NVMe read-ahead. |
| `--with-nvme-swap` | Optional. 4 GiB swap file on the data dir, only if that dir is NVMe and free space covers 4 GiB plus a 20 GiB reserve. Off by default. |
| `--with-docker-removal` | Optional. Disable docker and containerd when no container is running. Off by default. Does not delete images. |
| `--remove-desktop-snaps` | Optional. Remove the desktop snaps listed in `config/desktop-snaps.txt`. Off by default. |
| `--backup-dir DIR` | Snapshot directory. Default `/var/backups/ventuno-optimized`. |
| `--data-dir DIR` | Directory scanned for duplicate models. Default `/data`. |
| `--json` | Machine-readable report. |
| `--yes` | Skip the apply confirmation. |
| `--force` | Continue when the OS is not Ubuntu 24.04 arm64 (otherwise exit 3). |
| `-h`, `--help` | Usage. |
| `--version` | Print the version. |

Exit codes: `0` ok, `1` error (including a keep-list overlap), `2` bad usage or not root, `3` unsupported board or OS.

## Changes

| Change | Risk | Rollback |
|---|---|---|
| zram (zstd, half of RAM, priority 100), swappiness 150, page-cluster 0, watermark_boost_factor 0 | Small CPU cost to compress. Does not write swap to the eMMC. | Restore the sysctl file and remove the zram config. `swapoff` the zram device. |
| earlyoom `-m 5,2 -s 10,5 -r 300` with avoid and prefer lists. SIGTERM at or below 5% memory and 10% swap; SIGKILL at or below 2% and 5%. Acts only when both are that low. | Can stop a preferred inference process so ssh and the DSP daemons stay up. | Restore `/etc/default/earlyoom` and the unit state. The package is left installed. |
| NVMe swap file (`--with-nvme-swap` only) | Uses 4 GiB on the data disk. Refused on eMMC and when free space is low. | `swapoff`, remove the file, drop the fstab line. |
| Journal cap 200M and vacuum | Old journal lines are gone. | Restore the journald drop-in. Vacuumed logs do not come back. |
| Disable rsyslog when `/etc/rsyslog.d` has only the stock snippets | Programs that read syslog see no new lines. Not purged. | Enable and start rsyslog. |
| Remove disabled snap revisions | Active revisions stay. Old revisions do not come back. | Reported as not restorable. |
| Desktop snaps (`--remove-desktop-snaps` only) | The board loses those desktop apps. | `snap install` of the saved names. |
| Docker (`--with-docker-removal` only, and only if `docker ps` is empty) | Services that need Docker stop. Images stay. | Re-enable docker, docker.socket, and containerd. |
| Disable candidate units and timers | Lose cloud connector, ADB, firmware updates, crash reports, and the listed timers. apt-daily stays. | Re-enable and start units that were active. |
| CPU governor | Not changed. `tf-cpu-governor-performance` owns it. The script only reports it. | n/a |
| NVMe read-ahead 8192 (udev rule on whole NVMe disks only, plus a live `blockdev --setra`) | Page cache can grow faster. eMMC `mmcblk*` and NVMe partitions are never changed. | Restore the previous read-ahead and remove the udev rule. |
| Duplicate model report | None. Report only. | n/a |

Vendor settings that the script does not change: `vm.compaction_proactiveness`, transparent hugepages, CMA, and `vm.max_map_count`.

## Keep list

These units are never disabled. If a candidate list names one of them, the script exits 1 before it changes anything.

```
adsprpcd.service
cdsprpcd.service
gdsprpcd.service
pd-mapper.service
qrtr-ns.service
ssh.service
sshd.service
NetworkManager.service
wpa_supplicant.service
systemd-resolved.service
systemd-timesyncd.service
cron.service
tensorfold.service
tf-cpu-governor-performance.service
arduino-router.service
arduino-router-serial.service
unattended-upgrades.service
systemd-oomd.service
```

`apt-daily.timer` and `apt-daily-upgrade.timer` are never disabled. A candidate unit that a keep-list unit depends on is skipped.

## Model files

The duplicate report scans the data directory for files larger than 100 MiB, groups copies by hash and by name, and suggests which path to keep. It deletes nothing.

Deletes need the owner's approval. This script deletes nothing.

## Reboot

zram and the NVMe read-ahead udev rule may need a reboot before they apply on the next boot. The script prints that. It never reboots.

## Tested on

Ubuntu 24.04 arm64 on Arduino Ventuno boards. On any other OS the script exits 3 unless you pass `--force`.

Design notes, measurements, and the change ranking: [docs/design.md](docs/design.md).

## License

MIT. Copyright (c) 2026 Terry Gerighty. See [LICENSE](LICENSE).
