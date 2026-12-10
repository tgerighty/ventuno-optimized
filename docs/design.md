# Ventuno optimized: design

Status: design only. Nothing changed on board 1 or board 2.
Date: 9 Dec 2026.

## 1. Goal

The owner's words: "Key is max ram and max disks and cpu etc".

- Give the most free RAM to inference.
- Give the most free disk to models.
- Give the most CPU to inference.
- Copy the approach from a DGX Spark reference setup: memory tuning, disk cleanup, and removal of unneeded services.
- The script is safe to run again. It can roll back.
- The script deletes no model files.

## 2. Current state of board 1

| Item | Value |
|---|---|
| RAM | 15,284 MiB |
| RAM available in the test | 2,121 MiB. The test used llama-server, a quantized 35B model, `-c 8192`, and the on-board NPUs. |
| dma-buf | 11.57 GiB |
| Memory pressure (PSI full, avg60) | 14.6% |
| Swap / zram | None |
| sysctl | Default: swappiness 60, overcommit 0, min_free_kbytes 45056, vfs_cache_pressure 100 |
| `vm.compaction_proactiveness` | 0, set by the vendor. Do not change it. |
| THP | madvise |
| CMA | 164 MiB |
| `vm.max_map_count` | 1048576 |
| OOM guard | systemd-oomd for `user@<uid>` only. No earlyoom. |
| Unit memory limits | No MemoryMax |
| tensorfold.service | Enabled, inactive |
| llama-server `oom_score_adj` | 0 |
| Read-ahead | 128 on nvme0n1 and mmcblk0 |
| Mounts | `/` relatime,discard (eMMC 55G). `/data` noatime (NVMe 469G). |
| `/data` use | 95%, 27G free |
| Journal | 4.0G on the eMMC. No SystemMaxUse. ForwardToSyslog=yes. |
| rsyslog | ~780M, a second copy of the logs |

Duplicate model files on `/data`:
- 12 copies of `helper.gguf`, 17 GiB in total.
- The 35B model is in `models/` and in a second directory, about 22 GiB.

## 3. Lessons from a DGX Spark reference setup

1. **Do not disable swap.** A DGX Spark reference setup keeps a 16 GiB swap file. The Ventuno has no swap. Add swap.
2. **earlyoom settings:** `-m 5,2 -s 10,5 -r 300`. SIGTERM when available memory is at or below 5% of total and free swap is at or below 10%. SIGKILL when available memory is at or below 2% and free swap is at or below 5%. earlyoom acts only when both memory and swap are at or below their limits. `-m 1 -M 1048576` is not a 1 GiB limit: earlyoom uses the lower of the two, about 153 MiB on 15 GiB.
   - Adapt the lists.
   - `--prefer`: `llama-server`, `tensorfold`, `python`.
   - `--avoid`: `sshd`, `systemd`, `NetworkManager`, `adsprpcd`, `cdsprpcd`.
3. **Page cache competes with model memory.** On a DGX Spark reference setup, a 143 GB copy during serving took decode from about 51 t/s to about 6 t/s. After the copy, decode came back only to 13–15 t/s.
   - On the Ventuno, dma-buf uses 11.57 GiB of the 15 GiB RAM. So the same rule applies.
   - Do not run bulk I/O or model downloads while a model serves.
   - Use `MemAvailable` for memory checks.
4. **`vm.watermark_boost_factor=0`.** A DGX Spark reference setup uses this value. No record gives the reason. Apply it only as a low-risk copy. Record it in the repo.
5. **Read-ahead 8192** through a udev rule that matches whole NVMe disks only (`ENV{DEVTYPE}=="disk"`), not partitions. The owner approved this for a DGX Spark reference setup on 9 Dec 2026. The Ventuno uses 128 now.
6. **A DGX Spark reference setup disabled these services:** nvsm*, gdm3 (masked); dgx-dashboard, dgx-oobe*, snapd (disabled); gnome-*, unattended-upgrades (purged).
   - On the Ventuno, keep unattended-upgrades. It is on the keep list.

## 4. Swap choice: zram, plus a small NVMe swap file as a later option

Decision: use **zram with zstd, size = 50% of RAM (about 7.5 GiB), swap priority 100**.

Reasons:
- **No flash wear from zram.** zram keeps compressed pages in RAM. It writes nothing to the eMMC or the NVMe.
- **Disk stays free for models.** `/data` is 95% full. A swap file on `/data` takes model space.
- **Fast.** zram is much faster than flash swap. It helps the board survive short memory peaks.
- **Cost.** The zram store uses RAM. With zstd, cold pages often compress about 2–3 times. The real gain depends on the data. Measure it after apply.

Settings with zram:
- `vm.swappiness=150`. This makes the kernel move cold anonymous pages to zram early.
- `vm.page-cluster=0`. zram reads single pages.
- Do not put zram swap on the eMMC.

Later option: a swap file on NVMe `/data`, size 4 GiB, priority 10.
- Use it only if zram is not enough and `/data` has space after duplicate cleanup.
- The script has this as `--with-nvme-swap`, off by default.
- Do not make a swap file on the eMMC root.

## 5. Change table, ranked by resource freed

Estimates are marked "est.". The `--check` mode measures the real values per board.

### 5.1 Disk

| Rank | Change | Disk freed | DGX Spark reference | Risk | Rollback |
|---|---|---|---|---|---|
| D1 | Report duplicate models only. The owner approves each delete by hand. | Up to ~15.6 GiB (11 extra `helper.gguf`) + ~11 GiB (one 35B copy), est. | The reference setup lists duplicates by default. | None. The script deletes nothing. | n/a |
| D2 | Cap journald: `SystemMaxUse=200M`, `SystemKeepFree=1G`. Then vacuum to 200M. | ~3.8 GB on the eMMC | Journald there is left at the default (1.1–1.8G). | Lose old logs. | Restore the config. Vacuumed logs do not come back. |
| D3 | Stop the duplicate log copy: `ForwardToSyslog=no`. Disable rsyslog if no other program needs it. | ~0.78 GB on the eMMC | None | Programs that read `/var/log/syslog` see no new lines. | Enable rsyslog. Restore the config. |
| D4 | Remove old disabled snap revisions (9 revisions). | ~1.7 GiB | snapd disabled on a DGX Spark reference setup | Low. Active revisions stay. | None. Old revisions do not come back. |
| D5 | Remove desktop snaps (optional flag `--remove-desktop-snaps`, off by default): firefox, snap-store, gnome-46-2404, gnome-core26, mesa-2404, mesa-2604, snapd-desktop-integration. | Part of 3.6G. Measure in `--check`. | gnome-* purged and gdm3 masked on a DGX Spark reference setup | No desktop apps. The board becomes headless. A browser app lab on the board stops. | `snap install` again. |
| D6 | Docker and containerd removal. **Off by default.** Only with `--with-docker-removal`. | Up to 7 GB images, only if removed | None | A local app lab may use Docker. | Reinstall docker. Images do not come back. |

### 5.2 RAM

| Rank | Change | RAM freed | DGX Spark reference | Risk | Rollback |
|---|---|---|---|---|---|
| R1 | Add zram (zstd, 50% RAM). | Adds about 7.5 GiB of compressed swap. Net RAM gain depends on compression. Measure. | 16 GiB swap file, no zram. Lesson: do not disable swap. | Small CPU cost to compress. | Disable the zram-generator config. |
| R2 | Disable desktop snap services and the desktop session, if a desktop runs. | est. 200–800 MiB if a desktop runs. Measure. | gdm3 masked on a DGX Spark reference setup | No local desktop. | Enable again. |
| R3 | Disable unneeded services: arduino-cloud-connector, adbd, ModemManager, multipathd, udisks2, fwupd, upower, rtkit-daemon, kerneloops, apport. | est. 50–300 MiB in total. Measure. | Vendor dashboard units disabled on a DGX Spark reference setup | Lose the cloud link, ADB, firmware updates, crash reports. | Enable again. |
| R4 | Disable rsyslog. | est. 5–15 MiB | None | See D3. | Enable again. |
| R5 | earlyoom `-m 5,2 -s 10,5 -r 300` with the adapted lists. SIGTERM at or below 5% memory and 10% swap; SIGKILL at or below 2% memory and 5% swap. It acts only when both are that low, so models keep the RAM until then. | Frees 0 directly. It kills a preferred process before the kernel stalls. PSI full avg60 is 14.6% now. | A DGX Spark reference setup used `-m 1 -M 1048576`. earlyoom takes the lower value, about 1% (about 153 MiB on 15 GiB), not 1 GiB. | It can kill llama-server if it is in `--prefer`. That is the intent: keep ssh and the DSP daemons alive. | Remove the package or config. |
| R6 | `vm.watermark_boost_factor=0`. | Small. Reduces fragmentation boost reclaim. | Same on a DGX Spark reference setup. Reason not recorded. | Low. | Remove the sysctl file. |

### 5.3 CPU

| Rank | Change | CPU freed | DGX Spark reference | Risk | Rollback |
|---|---|---|---|---|---|
| C1 | Check the governor. Keep `tf-cpu-governor-performance`. Report only if it is not `performance`. | Keeps full CPU speed for inference. | None | None | n/a |
| C2 | Disable background timers: fwupd-refresh, man-db, motd-news, update-notifier-download, update-notifier-motd. Keep apt-daily and apt-daily-upgrade (unattended-upgrades is on the keep list). Report the snap refresh schedule. Do not hold it. | Removes background spikes. Measure with idle CPU in `--check`. | Nightly timers on one reference machine are disabled. | Those timers do not run. Manual update is needed. | Enable the timers again. |
| C3 | Disable idle services from R3. | Small idle CPU. Measure. | Same as R3 | Same as R3 | Enable again. |
| C4 | NVMe read-ahead 128 → 8192 with a udev rule on whole NVMe disks, not partitions. | Faster sequential model loads. It frees no CPU directly. | Same read-ahead on a DGX Spark reference setup. | Larger read-ahead can fill the page cache faster. Page cache competes with model memory. Test load time and `MemAvailable`. | Remove the udev rule. |

## 6. Journald and logging

File: `/etc/systemd/journald.conf.d/90-ventuno-optimized.conf`
```
[Journal]
Storage=persistent
SystemMaxUse=200M
SystemKeepFree=1G
ForwardToSyslog=no
```
- Restart `systemd-journald` after the change.
- Run `journalctl --vacuum-size=200M` only in `--apply` with the `--disk` module.
- Disable `rsyslog` only if `--check` finds no other program that uses it. Report the result.

## 7. Keep list (never disable)

adsprpcd, cdsprpcd, gdsprpcd, pd-mapper, qrtr-ns, ssh, NetworkManager, wpa_supplicant, systemd-resolved, systemd-timesyncd, cron, tensorfold, tf-cpu-governor-performance, arduino-router, arduino-router-serial, unattended-upgrades.

Also keep: systemd-oomd, the kernel, and vendor settings (`vm.compaction_proactiveness=0`).

## 8. What this design does NOT do

- It deletes no model files. It prints a duplicate report only. The owner approves each delete.
- It does not touch NPU or remoteproc services: adsprpcd, cdsprpcd, gdsprpcd, pd-mapper, qrtr-ns.
- It does not remove Docker or containerd by default.
- It does not change model serving on a DGX Spark reference setup.
- It does not change `vm.compaction_proactiveness`, THP, CMA, or `vm.max_map_count`.
- It does not reboot the board. Some changes need a reboot to take full effect. The script reports this. The owner decides on the reboot.
- It makes no swap file on the eMMC.
- It hardcodes no hostnames or IP addresses.

## 9. Both boards

- Board 2 was unreachable on 9 Dec 2026 (no ping, "no route to host").
- The script runs on the local board. It has no board-specific values.
- It detects RAM size, disks, snaps, and services at run time.
- Run `--check` on board 2 first when board 2 is back.

## 10. Apply order

1. Run `--check`. Save the report.
2. Apply `--disk` (journald cap, rsyslog). This frees eMMC space first.
3. Apply `--memory` (zram, earlyoom, watermark).
4. Apply `--services` and `--cpu`.
5. Run `--check` again. Compare RAM, disk, and CPU.
6. Run one fixed inference test. Compare tokens per second and `MemAvailable`.
7. The owner reviews the duplicate report and decides on deletes.

## 11. Expected gains (estimates)

| Resource | Expected gain | Note |
|---|---|---|
| eMMC disk | ~4.6 GB (journal ~3.8 GB + rsyslog ~0.78 GB) | Script applies this. |
| Snap disk | ~1.7 GiB old revisions. Desktop snaps are extra. | Old revisions: script applies. Desktop snaps: optional flag. |
| `/data` disk | Up to ~26 GiB from duplicates | Report only. The owner approves. |
| RAM | zram adds ~7.5 GiB compressed swap. Services est. 50–800 MiB. | Measure after apply. |
| CPU | Fewer background timer spikes | Measure idle CPU. |
