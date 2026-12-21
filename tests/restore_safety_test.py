#!/usr/bin/env python3
"""Regressionstest Restore-Sicherheit (1.18.1, Befund 2026-12-21).

1) PBS-Container-Restore verweigert eine im Cluster vergebene VMID (vorbelegt war
   901 = laufender PBS, dazu pct restore --force ohne Rueckfrage), bricht ab, wenn
   die Pruefung nicht moeglich ist, und startet keinen Thread.
2) Kein `--force` mehr im pct restore.
3) Alter BackupPC-Restore ist gesperrt (falscher Container, Pool bei laufendem
   BackupPC per rsync --delete ueberschrieben).
4) Storage-Box-Snapshots: `.zfs/snapshot/<name>`, nirgends `.snapshots/`.
"""
import os
import sys
import types

os.environ.pop("SUPERVISOR_TOKEN", None)
HERE = os.path.dirname(__file__)
sys.path.insert(0, os.path.join(HERE, "..", "offsite-backup"))
import api  # noqa: E402

fails = []


def check(cond, msg):
    print(("[OK ] " if cond else "[FAIL] ") + msg)
    if not cond:
        fails.append(msg)


calls = []


def fake_ssh(stdout):
    def _f(cmd, timeout=0):
        calls.append(cmd)
        if stdout is None:
            return None
        return types.SimpleNamespace(stdout=stdout, stderr="", returncode=0)
    return _f


started = []
api.threading = types.SimpleNamespace(Thread=lambda **kw: types.SimpleNamespace(
    start=lambda: started.append(kw), is_alive=lambda: False))
api._pbs_lxc_status_write = lambda *a, **k: None
api._pbs_lxc_log = lambda *a, **k: None
api.PBS_LXC_LOG_FILE = "/nonexistent/pbs_lxc_restore.log"

args = ("vzdump-lxc-901.tar.zst", "nas")
rest = ("local-lvm", "ZPool/PBS-recovered", "ZPool/PBS")

# 1a) vergebene VMID -> abgelehnt, kein Thread
api._nas_ssh_long = fake_ssh("/etc/pve/nodes/nas/lxc/901.conf\nvmid_check_done\n")
ok, msg = api.start_pbs_lxc_restore(*args, "901", *rest)
check(ok is False and "bereits vergeben" in msg, f"VMID 901 vergeben -> abgelehnt ({msg[:60]})")
check(not started, "kein Restore-Thread gestartet")
check(any("/etc/pve/nodes/*/lxc/901.conf" in c and "qemu-server/901.conf" in c for c in calls),
      "Pruefung clusterweit fuer LXC und VM")

# 1b) VM mit der VMID (nicht nur LXC) -> abgelehnt
api._nas_ssh_long = fake_ssh("/etc/pve/nodes/gvmhp/qemu-server/9901.conf\nvmid_check_done\n")
ok, msg = api.start_pbs_lxc_restore(*args, "9901", *rest)
check(ok is False, "VMID als VM vergeben -> abgelehnt")

# 1c) Pruefung nicht moeglich -> abgebrochen
api._nas_ssh_long = fake_ssh(None)
ok, msg = api.start_pbs_lxc_restore(*args, "9901", *rest)
check(ok is False and "nicht möglich" in msg, "NAS nicht erreichbar -> nichts gestartet")
api._nas_ssh_long = fake_ssh("unvollstaendig")
ok, msg = api.start_pbs_lxc_restore(*args, "9901", *rest)
check(ok is False, "unvollstaendige Antwort -> nichts gestartet")

# 1d) ungueltige VMID
for bad in ("abc", "50", ""):
    api._nas_ssh_long = fake_ssh("vmid_check_done\n")
    ok, msg = api.start_pbs_lxc_restore(*args, bad, *rest)
    check(ok is False, f"VMID {bad!r} -> abgelehnt")
check(not started, "weiterhin kein Thread")

# 1e) freie VMID -> gestartet, Praefix-Falle 990 vs 9901
api._nas_ssh_long = fake_ssh("/etc/pve/nodes/nas/lxc/99010.conf\nvmid_check_done\n")
ok, msg = api.start_pbs_lxc_restore(*args, "9901", *rest)
check(ok is True and len(started) == 1, "freie VMID 9901 -> gestartet (99010 zaehlt nicht)")

src = open(os.path.join(HERE, "..", "offsite-backup", "api.py"), encoding="utf-8").read()
# 2) kein --force
check("--force 1" not in src, "kein pct restore --force mehr")

# 3) BackupPC-Restore gesperrt
ok, msg = api.start_bppc_restore("h", "backuppc", "/ZPool/BackupPC", "/c", "/h", "/s", "")
check(ok is False and "Gesperrt" in msg, "alter BackupPC-Restore gesperrt")

# 4) Snapshot-Pfad
rec = open(os.path.join(HERE, "..", "backuppc-recovery", "run.sh"), encoding="utf-8").read()
check(".snapshots/" not in src and ".snapshots/" not in rec, "kein .snapshots/ mehr (Offsite + Recovery)")
check(src.count('/.zfs/snapshot/{offsite_snapshot}') == 2, "beide Rueckholungen nutzen .zfs/snapshot")
check('REL_PREFIX=".zfs/snapshot/${SNAPSHOT_NAME}"' in rec, "Recovery nutzt .zfs/snapshot")

print()
if fails:
    print(f"{len(fails)} Fehler")
    sys.exit(1)
print("Alle Pruefungen bestanden")
