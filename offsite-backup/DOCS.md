# Offsite Backup – Documentation

**English** | [Deutsch](DOCS.de.md)

## Overview

This add-on runs on Home Assistant and drives the weekly offsite backup of the NAS to the storage box. It connects to the NAS via SSH and runs `backup_nas.sh` there, which creates a ZFS snapshot and transfers it to the offsite target via rsync.

**What this add-on does:**
- Automatic backup on a schedule (cron) or manually via the dashboard
- ZFS snapshot on the NAS → rsync to the offsite target with retry logic
- Storage-box snapshot via API after a successful backup
- Web dashboard with status, log and snapshot overview
- Start/stop the BackupPC Recovery add-on directly from the dashboard
- MQTT sensors for HA integration (status, timestamps, progress)

---

## 1. Requirements

### Storage-host setup

The storage host (the one the add-on connects to via SSH) must have:

- A ZFS pool `ZPool` with the dataset `ZPool/BackupPC` (BackupPC data)
- Optional: `/ZPool/Docker/backuppc/` and `/ZPool/Docker/_DockerCreate/` (Docker config)
- An SSH server on port 22 (default)
- `rsync`, `openssh-client`, `jq`, `zfsutils-linux` installed (the script checks/installs them)

### Offsite storage box

- SSH access with an Ed25519 key enabled
- Port 23 (the default for storage boxes)
- Target directories: `/home/ZPool/BackupPC/` and `/home/ZPool/Docker/`

### Register the SSH key on the storage host

Add the **public key** of `ssh_key_storage` to `/root/.ssh/authorized_keys` on the storage host:

```
command="bash -s",no-pty,no-port-forwarding,no-X11-forwarding ssh-ed25519 AAAA... ha-offsite-storage
```

Derive the public key from the private key:
```bash
ssh-keygen -y -f id_ed25519_storage
```

---

## 2. Configuration

All fields are entered in the HA interface under **Add-on → Configuration**.

### Required fields

| Field | Description | Example |
|-------|-------------|---------|
| `zfs_storage_host` | Hostname or IP of the storage host | `nas.example.local` |
| `zfs_storage_user` | SSH user on the storage host | `root` |
| `offsite_user` | Offsite storage-box username | `u123456` |
| `offsite_host` | Offsite storage-box hostname | `u123456.your-storagebox.de` |
| `offsite_port` | SSH port of the storage box | `23` |
| `offsite_box_id` | Numeric storage-box ID | `123456` |
| `backup_schedule` | Cron expression (container time = UTC) | `0 18 * * 3` |
| `ssh_key_storage` | Private SSH key for the storage-host connection | (multi-line) |
| `ssh_key_offsite` | Private SSH key for the offsite storage box | (multi-line) |
| `offsite_token` | Offsite storage API token | `hGsX7...` |

> **Time-zone note:** the container runs in UTC. `0 18 * * 3` equals Wednesday 20:00 CEST (UTC+2). Adjust the cron time accordingly.

### Optional fields

| Field | Description | Default |
|-------|-------------|---------|
| `loki_url` | Loki push URL for remote logging | empty (disabled) |
| `backuppc_port` | Port of the BackupPC Recovery add-on | `8080` |
| `mqtt_host` | MQTT broker IP/hostname | empty |
| `mqtt_port` | MQTT broker port | `1883` |
| `mqtt_user` | MQTT user | empty |
| `mqtt_password` | MQTT password | empty |
| `backuppc_container_name` | BackupPC Docker container (stopped/started by a restore) | `backuppc` |
| `backuppc_lxc_vmid` | LXC that runs this Docker (0 = Docker directly on the storage host) | `0` |
| `pbs_lxc_vmid` | PBS container (a datastore restore stops/starts PBS inside it) | `901` |
| `pbs_datastore` | PBS datastore name (smoke test after a restore) | `NAS` |
| `pbs_lxc_os_storage` | Storage for the root disk of a recreated PBS container | `local-lvm` |
| `pbs_lxc_hetzner_dump_path` | vzdump location (path as on the storage box) | `ZPool/VMGuest/VMBackup/dump` |

### Entering SSH keys

SSH keys (`ssh_key_storage`, `ssh_key_offsite`) are entered as `password` fields (masked with `*` in the HA UI). Two formats are accepted:

**Multi-line** (paste directly with Enter):
```
-----BEGIN OPENSSH PRIVATE KEY-----
b3BlbnNzaC1rZXktdjEA...
-----END OPENSSH PRIVATE KEY-----
```

**Single-line** (with `\n` as the line separator):
```
-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEA...\n-----END OPENSSH PRIVATE KEY-----\n
```

---

## 3. Web dashboard

The dashboard is reachable via the HA sidebar entry "Offsite Backup" (ingress on port 8099).

### Status card
- **Last run:** timestamp of the last backup start
- **Result:** `success` (green), `failed` (red), `unknown`
- **NAS:** currently configured NAS host
- **Schedule:** cron expression
- **Next backup:** computed next run time
- **BackupPC:** whether the recovery environment is running

### Actions
- **Start backup now:** manual backup start (with a confirmation dialog)
- **Refresh log:** reload the log area immediately (toast confirmation + auto-scroll)

### BackupPC environment card
- **Data source:** dropdown for live data or a storage-box snapshot
- **Start BackupPC:** starts the recovery add-on with the selected data
- **Stop BackupPC:** stops the recovery add-on
- **Open BackupPC UI:** opens `http://<HA-IP>:8080` in a new tab (only when active)

### Snapshots card
- Lists all snapshots of the storage box (name, date, description)
- Snapshots can be selected directly in the dropdown of the BackupPC card

### Restore-from-offsite card

Brings backed-up data back from the storage box. Like the backup, the work runs
detached on the storage host (screen session `offsite-restore`, offsite key in RAM
only), with progress, a log and resume after interruption.

1. Choose the **state**: current state or a storage-box snapshot.
2. Choose the **sources** (from `backup_sources`).
3. Choose the **target** and check the **preview**:
   - **Side location** – new dataset `<pool>/OffsiteRestore/<id>`; nothing changes in
     place, no services affected. For checking, single files, or as a step before switching.
   - **Original location** – confirm with `ÜBERSCHREIBEN` (or `UEBERSCHREIBEN`). Flow: set
     the backup lock → stop and verify affected services → safety snapshot
     `@pre_restore_<id>` of every affected dataset → transfer as an exact mirror
     (`--delete`) → start and test services → release the lock.

Each restore is then listed with the applicable steps: **resume**, **switch**
(complete side location to the original location, `UMSCHALTEN`), **roll back** (state
before the restore from the safety snapshot, `ZURÜCKROLLEN`), **clean up** (delete side
location and safety snapshots, `LÖSCHEN`) and **release lock** (`FREIGEBEN`).

Safety rules: no backup during a restore, and the offsite backup stays locked until
a restore to the original location is complete (otherwise a run would mirror a half
state to the storage box); an existing safety snapshot is never replaced; no other
datasets may be mounted below a target and targets must not overlap; a service that
was not running stays off; if a service state cannot be determined, nothing starts.
Smoke tests: BackupPC answers `BackupPC_serverMesg status info`; PBS knows the
datastore, sees backups and the smallest backup passes a verify.

Ownership: the storage box does not keep foreign owners; everything comes back
with the box user's uid/gid. The restore hands these files to the source's owner:
`owner: "uid:gid"` per `backup_sources` entry (recommended, also after a total
loss), otherwise the target's current owner. Mixed owners within one source end
up as one owner.

Service mapping: sources with `recovery: topdir/import` belong to BackupPC
(`backuppc_container_name`, plus `backuppc_lxc_vmid` when Docker runs inside an LXC);
sources bind-mounted by the PBS container (`pbs_lxc_vmid`) belong to PBS (`pbs_datastore`).

### Restore-PBS-server card

Recreates the PBS container from a vzdump file stored on the storage host (location:
`pbs_lxc_hetzner_dump_path`, path as on the storage box). Only to a free VMID
(checked cluster-wide, no `--force`). If the original PBS (`pbs_lxc_vmid`) still
exists, the new container is created but not started (same IP, same datastore).

### PBS test environment card

A temporary PBS working on the **offsite copy** of the datastore – to check that the
copy is complete and readable, and to restore single guests from it without touching
the real PBS.

1. Under **Restore from offsite**, fetch the PBS datastore (e.g. `ZPool/PBS/NAS`) into a
   **side location** – current state or a storage box snapshot.
2. **Start test environment**: container 9901 is created from the newest vzdump of the
   PBS (`pbs_lxc_vmid`). Before the first start, all mounts and raw LXC entries from the
   backup are removed; only the side location is mounted (checked before the start).
   Network via DHCP, no autostart, datastore in *read-only* maintenance mode, no GC,
   prune, verify or sync jobs, no update notifications. The VMID is permanently
   excluded from all "all guests" backup jobs.
3. Proxmox shows the storage **PBS-OFFSITE** (user, namespace and credentials as for the
   real PBS storage). Browse backups there and restore them **to a free VMID**. The PBS
   web UI is reachable at the address shown.
4. **Verify all backups** starts a verification of the whole datastore in the test PBS
   (`--ignore-verified false`, reads every chunk; takes hours).
5. **Stop** removes the PBS-OFFSITE storage and deletes the container. The side location
   stays until it is cleaned up under "Restore from offsite".

While the test environment runs, its side location cannot be refilled, switched or
cleaned up. Only a container tagged `offsite-pruefung` is deleted, and only a storage the
test environment created is removed. If the start fails, everything created is removed
again.

### After a total loss (order)

1. Reinstall the storage host, set up the pool and `authorized_keys`, connect the add-on.
2. **Restore from offsite → original location**: the source holding the vzdump files
   (e.g. `ZPool/VMGuest`) and the PBS datastore (e.g. `ZPool/PBS/NAS`). Missing datasets are created.
3. **Restore PBS server** from the newest vzdump file (same VMID as before).
4. Restore the remaining guests (e.g. the Docker host running BackupPC) from PBS.
5. **Restore from offsite → original location** for BackupPC (pool, config, home, ssh_config).

### Log card
- Shows the last 100 lines of the backup log
- Refreshes automatically every 30 seconds
- Auto-scrolls to the bottom if you were already at the end

---

## 4. Backup flow in detail

### What `backup.sh` does (runs in the add-on container):

1. Start the SSH agent and load the offsite key
2. Send `backup_nas.sh` to the NAS via an SSH pipe (with agent forwarding)
3. On completion: send the Loki log, write status to `/data/logs/status.json`

### What `backup_nas.sh` does (runs on the NAS via SSH):

1. Check/install dependencies (rsync, jq, zfsutils-linux)
2. Validate the offsite API token
3. Delete old `pre_rsync_*` snapshots
4. For each source with `snapshot: true`, create a ZFS snapshot: `<dataset>@pre_rsync_YYYY-MM-DD_HH-MM-SS`
5. For **each** source in `backup_sources`, one rsync to `<offsite_path>/<dest>/` (with up to 5 retries; `parallel: true` transfers large pools in shards: one per depth-2 directory; a directory with 1024 or more subdirectories – such as `.chunks` in a PBS datastore with 65536 – is split into groups by first character instead, otherwise every tiny shard would cost its own connection. The BackupPC pool hardening `--chmod=Fo-x` only applies to a tree with `cpool/` and `pc/`)
   With `snapshot: true`, `path` limits the copy to a sub-folder of the dataset (absolute below the mountpoint or relative). If the copied area contains child datasets, the run aborts before the first snapshot (they would be empty in the snapshot).
6. Delete the ZFS snapshots again
7. Create a storage-box snapshot via API (`Snap_YYYY-MM-DD`)

The list of changed files of each run (rsync `--log-file`) is kept in `/var/log/offsite-backup/rsync_itemized_<time>.log` (one file per stage), compressed with gzip after the run and deleted after 35 days. Up to 1.21.1 it lived in `/tmp` – a tmpfs on Proxmox, i.e. RAM.

> Which sources are backed up is driven by the `backup_sources` option – see the `backup_sources` concept in the [README](../README.md). Earlier versions hard-wired the three rsync targets; since 1.3.0 the list is configurable.

### Retry logic

rsync automatically retries on network errors (rc 10, 11, 12, 30, 35, 255):
- Default: 5 retries with a 120-second pause
- IO timeout: 600 seconds without data transfer → error

---

## 5. MQTT integration

When MQTT is configured, the following entities are published via auto-discovery:

| Entity | Type | Description |
|--------|------|-------------|
| `sensor.backup_status` | Sensor | `success` / `failed` / `unknown` |
| `sensor.letzter_backup` | Timestamp sensor | Last backup timestamp |
| `sensor.nachster_backup` | Timestamp sensor | Next scheduled backup |
| `sensor.backup_fortschritt` | Sensor | Current step during backup |
| `binary_sensor.backup_lauft` | Binary sensor | Is a backup running? |
| `binary_sensor.recovery_aktiv` | Binary sensor | Is BackupPC Recovery active? |
| `button.backup_starten` | Button | Trigger a backup manually |
| `switch.recovery_umgebung` | Switch | Start/stop recovery |

---

## 6. Troubleshooting

### Dashboard shows "running" but no progress (stall)
Since 1.4.0 the add-on detects this itself: the run state is derived from a probe
(screen + process + run dir + `exit_code` + `run.log` age), no longer from the
mere existence of the `screen` session. A detected stall (`stalled`/`crashed`) is
cleaned up automatically (screen/processes killed, orphaned `pre_rsync` snapshots
destroyed, run dir removed) and **auto-resumed up to 3 times** after a 30 min
backoff. Progress then shows "Hängt – Wiederaufnahme in ~N min (Versuch x/3)". A
**manual** abort click writes the marker `/data/aborted-by-user` and suppresses
resume. Disable globally via the option `auto_resume_backup: false`.

### Never in parallel with BackupPC (BackupPC guard and stage mode)
If BackupPC runs on the ZFS host (also inside a container), the offsite run never
overlaps with BackupPC. A snapshot taken during `BackupPC_nightly` is only
crash-consistent, and the double load slows down both sides.
- **At start** `backup_nas.sh` checks for BackupPC processes
  (`BackupPC_dump|nightly|refCountUpdate|restore|archive`, `rsync_bpc`) and waits
  up to 1 h. If BackupPC stays busy, the run ends with rc=75 without a snapshot.
- **During the transfer** the add-on checks every minute. If BackupPC is busy on
  two checks in a row, the run is **paused** (cleanup as on abort, the snapshot
  is discarded). Progress shows "Pausiert (Etappe n) – wartet, bis BackupPC
  ruhig ist".
- **Continuation**: once BackupPC has been idle for 30 min without interruption,
  the next stage starts automatically. rsync only transfers the remainder; the
  storage box snapshot is only created after a complete run, until then the last
  `Snap_…` stays the clean fallback. No fixed times.
- After the transfer (Hetzner snapshot, retention) the run is no longer paused.
- **Resume on the same snapshot** (since 1.16.0): on a pause (and on a scheduled
  resume after a crash) the ZFS snapshot and a list of completed parts stay on
  the ZFS host (`/var/lib/offsite-backup`). The next stage continues on the same
  snapshot and only transfers the open parts; completed parts show up in the log
  as "Shard fertig: … (aus früherer Etappe)". All stages together form one
  consistent point in time. Live sources without a snapshot are re-synced in
  every stage. The state is discarded when older than 6 days (`RESUME_MAX_AGE`),
  when the sources changed, a snapshot is missing, on manual abort, or when crash
  recovery gives up. While it exists, the snapshot keeps the space of data
  deleted by BackupPC in the meantime.
- A **manual abort** ends stage mode, also while paused (button "Etappen-Modus beenden"). It also ends when crash recovery gives up after 3 attempts. State: `/data/catchup-pending`. Disabled
  together with `auto_resume_backup: false`.

### Backup fails: `error in libcrypto`
The SSH key is corrupted. Regenerate the key and enter it in the HA configuration.

### Backup fails: `Permission denied (publickey)`
The public key of `ssh_key_storage` is not in the `authorized_keys` of the storage host. Check the entry:
```bash
grep 'ha-offsite' /root/.ssh/authorized_keys
```

### Backup fails: `dataset does not exist`
`zfs_storage_host` points at the wrong host, or `ZPool/BackupPC` does not exist.
Check: `zfs list ZPool/BackupPC` on the configured storage host.

### Backup fails: `dataset is busy`
An old rsync process is holding the ZFS snapshot.
```bash
fuser /ZPool/BackupPC/.zfs/snapshot/
# Identify the process and stop it if needed:
kill -9 <PID>
zfs destroy ZPool/BackupPC@pre_rsync_...
```

### The cron backup does not run at the expected time
The container runs in UTC. Example: `0 18 * * 3` = Wednesday 18:00 UTC = 20:00 CEST.

### Dashboard empty / API not responding
Restart the add-on. Check the HA add-on log (not the backup log in the dashboard).

### SUPERVISOR_TOKEN not available
The add-on is not configured with `hassio_role: manager`. Recovery control will not work.
Make sure the add-on's `config.yaml` contains `hassio_role: manager` and `hassio_api: true`.
