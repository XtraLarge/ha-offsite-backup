#!/usr/bin/env python3
"""Regressionstest Restore-Sicherheit (1.18.1, Befund 2026-12-21; ab 1.19.0
PBS-Container nur noch aus einer vzdump-Datei auf dem ZFS-Host).

1) PBS-Container-Restore verweigert eine im Cluster vergebene VMID (vorbelegt war
   901 = laufender PBS, dazu pct restore --force ohne Rueckfrage), bricht ab, wenn
   die Pruefung nicht moeglich ist, und startet keinen Thread. Laeuft der
   urspruengliche PBS noch, wird der neue Container nicht gestartet.
2) Kein `--force` mehr im pct restore.
3) Der alte BackupPC-Restore (falscher Container, Pool bei laufendem BackupPC per
   rsync --delete ueberschrieben) ist entfernt; Ersatz: Offsite zurueckholen.
4) Storage-Box-Snapshots: `.zfs/snapshot/<name>`, nirgends `.snapshots/`.
"""
import json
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
DUMP = "vzdump-lxc-901-2026_12_21-00_00_02.tar.zst"
DUMP_DIR = "/ZPool/VMGuest/VMBackup/dump"


def resp(ids, rc=0):
    return json.dumps([{"vmid": i, "type": "lxc"} for i in ids]) + "\n" + f"vmid_check_rc={rc}\n"


def fake_ssh(stdout):
    def _f(cmd, timeout=0):
        calls.append(cmd)
        if stdout is None:
            return None
        return types.SimpleNamespace(stdout=stdout, stderr="", returncode=0)
    return _f


listing = types.SimpleNamespace(
    stdout=f"DIR={DUMP_DIR}\n1304266026|1797800000|{DUMP_DIR}/{DUMP}\n"
           f"21|1797800000|{DUMP_DIR}/{DUMP}.notes\n",
    stderr="", returncode=0)
api._nas_ssh = lambda cmd, timeout=12: (calls.append(cmd), listing)[1]
api.read_options = lambda: {
    "pbs_lxc_vmid": 901, "pbs_lxc_hetzner_dump_path": "ZPool/VMGuest/VMBackup/dump",
    "backup_sources": [{"dest": "ZPool/VMGuest", "dataset": "ZPool/VMGuest", "path": ""}]}

started = []
api.threading = types.SimpleNamespace(Thread=lambda **kw: types.SimpleNamespace(
    start=lambda: started.append(kw), is_alive=lambda: False))
api._pbs_lxc_status_write = lambda *a, **k: None
api._pbs_lxc_log = lambda *a, **k: None
api.PBS_LXC_LOG_FILE = "/nonexistent/pbs_lxc_restore.log"

# 1a) vergebene VMID -> abgelehnt, kein Thread
api._nas_ssh_long = fake_ssh(resp([100, 901]))
ok, msg = api.start_pbs_lxc_restore(DUMP, "901", "local-lvm")
check(ok is False and "bereits vergeben" in msg, f"VMID 901 vergeben -> abgelehnt ({msg[:60]})")
check(not started, "kein Restore-Thread gestartet")
check(any("pvesh get /cluster/resources --type vm" in c for c in calls),
      "Pruefung clusterweit ueber die Cluster-API (LXC und VM)")

# 1b) VM mit der VMID (nicht nur LXC) -> abgelehnt
api._nas_ssh_long = fake_ssh('[{"vmid": 9901, "type": "qemu"}]\nvmid_check_rc=0\n')
ok, msg = api.start_pbs_lxc_restore(DUMP, "9901", "local-lvm")
check(ok is False, "VMID als VM vergeben -> abgelehnt")

# 1c) Pruefung nicht moeglich -> abgebrochen
api._nas_ssh_long = fake_ssh(None)
ok, msg = api.start_pbs_lxc_restore(DUMP, "9901", "local-lvm")
check(ok is False and "nicht möglich" in msg, "NAS nicht erreichbar -> nichts gestartet")
api._nas_ssh_long = fake_ssh("unvollstaendig")
ok, msg = api.start_pbs_lxc_restore(DUMP, "9901", "local-lvm")
check(ok is False, "unvollstaendige Antwort -> nichts gestartet")
# Codex-Befund #21: Cluster-Dateisystem nicht verfuegbar -> pvesh rc!=0 -> nicht pruefbar
api._nas_ssh_long = fake_ssh("\nvmid_check_rc=255\n")
ok, msg = api.start_pbs_lxc_restore(DUMP, "9901", "local-lvm")
check(ok is False and "nicht möglich" in msg, "pmxcfs/pvesh nicht verfuegbar -> nichts gestartet")
api._nas_ssh_long = fake_ssh("kein json\nvmid_check_rc=0\n")
ok, msg = api.start_pbs_lxc_restore(DUMP, "9901", "local-lvm")
check(ok is False, "unlesbare Antwort -> nichts gestartet")
api._nas_ssh_long = fake_ssh('{"vmid": 1}\nvmid_check_rc=0\n')
ok, msg = api.start_pbs_lxc_restore(DUMP, "9901", "local-lvm")
check(ok is False, "keine Liste -> nichts gestartet")
api._nas_ssh_long = fake_ssh("vmid_check_done\n")
ok, msg = api.start_pbs_lxc_restore(DUMP, "9901", "local-lvm")
check(ok is False, "alte Marker-Antwort ohne Pruefergebnis -> nichts gestartet")

# 1d) ungueltige Eingaben
for bad in ("abc", "50", ""):
    api._nas_ssh_long = fake_ssh(resp([]))
    ok, msg = api.start_pbs_lxc_restore(DUMP, bad, "local-lvm")
    check(ok is False, f"VMID {bad!r} -> abgelehnt")
for bad in ("../../etc/passwd", "vzdump-lxc-901.tar.zst; rm -rf /", DUMP + ".notes"):
    ok, msg = api.start_pbs_lxc_restore(bad, "9901", "local-lvm")
    check(ok is False, f"Datei {bad!r} -> abgelehnt")
ok, msg = api.start_pbs_lxc_restore(DUMP, "9901", "local-lvm; reboot")
check(ok is False, "Storage-Name mit Sonderzeichen -> abgelehnt")
api._nas_ssh_long = fake_ssh(resp([100]))
ok, msg = api.start_pbs_lxc_restore("vzdump-lxc-901-2026_12_14-00_00_09.tar.zst", "9901", "local-lvm")
check(ok is False and "nicht in der vzdump-Ablage" in msg, "Datei nicht in der Ablage -> abgelehnt")
check(not started, "weiterhin kein Thread")

# 1e) freie VMID, Original-PBS laeuft noch -> angelegt, aber NICHT gestartet
api._nas_ssh_long = fake_ssh(resp([990, 99010, 901]))
ok, msg = api.start_pbs_lxc_restore(DUMP, "9901", "local-lvm")
check(ok is True and len(started) == 1, "freie VMID 9901 -> gestartet (990/99010 zaehlen nicht)")
a = started[-1]["args"] if started else ()
check(a and a[0] == f"{DUMP_DIR}/{DUMP}" and a[1] == 9901 and a[3] is False,
      "Original-PBS vorhanden -> neuer Container wird nicht gestartet")
# Original-PBS fehlt (Totalverlust, leerer Cluster) -> danach starten
api._nas_ssh_long = fake_ssh(resp([]))
ok, msg = api.start_pbs_lxc_restore(DUMP, "901", "local-lvm")
check(ok is True and len(started) == 2 and started[-1]["args"][3] is True,
      "leerer Cluster -> VMID 901 frei, Container wird gestartet")

# 1f) Codex-Befund #21: zwei gleichzeitige Starts -> nur einer kommt durch.
import threading as _th  # noqa: E402
gate = _th.Event()
release = _th.Event()
results = []


def slow_ssh(cmd, timeout=0):
    gate.set()
    release.wait(5)
    return types.SimpleNamespace(stdout=resp([]), stderr="", returncode=0)


api._nas_ssh_long = slow_ssh
started.clear()
t1 = _th.Thread(target=lambda: results.append(api.start_pbs_lxc_restore(DUMP, "9901", "local-lvm")))
t1.start()
gate.wait(5)
results.append(api.start_pbs_lxc_restore(DUMP, "9902", "local-lvm"))
release.set()
t1.join(5)
oks = [r for r in results if r[0] is True]
check(len(results) == 2 and len(oks) == 1 and len(started) == 1,
      f"gleichzeitige Starts -> genau einer gestartet ({[r[1][:30] for r in results]})")
check(any(r[0] is False and "bereits" in r[1] for r in results), "zweiter Start abgewiesen")

# 1g) vzdump-Ablage: absoluter, Dataset- und Dataset-relativer Quellpfad (Codex-Befund #22)
for srcdef, want in (
        ({"dest": "ZPool/VMGuest", "dataset": "ZPool/VMGuest", "path": ""}, ("", "ZPool/VMGuest", "VMBackup/dump")),
        ({"dest": "ZPool/VMGuest", "dataset": "", "path": "/ZPool/VMGuest"}, ("/ZPool/VMGuest/VMBackup/dump", "", "")),
        ({"dest": "ZPool/VMGuest", "dataset": "ZPool", "path": "VMGuest"}, ("", "ZPool", "VMGuest/VMBackup/dump"))):
    api.read_options = lambda s=srcdef: {"pbs_lxc_hetzner_dump_path": "ZPool/VMGuest/VMBackup/dump", "backup_sources": [s]}
    got = api._dump_dir_spec()
    check(got == want, f"vzdump-Ablage {srcdef['dataset'] or '-'}+{srcdef['path'] or '-'} -> {got}")

src = open(os.path.join(HERE, "..", "offsite-backup", "api.py"), encoding="utf-8").read()
# 2) kein --force, kein Schluessel auf der Platte des ZFS-Hosts
check("--force 1" not in src, "kein pct restore --force mehr")
check("nas_hetzner_key" not in src.replace("früher: nas_hetzner_key", ""),
      "kein dauerhafter Hetzner-Schluessel auf dem ZFS-Host mehr")

# 3) alter BackupPC-Restore entfernt
check(not hasattr(api, "start_bppc_restore") and "/api/backuppc_restore" not in src,
      "alter BackupPC-Restore entfernt")

# 3b) Dateien des alten BackupPC-Restores werden beim Start entfernt (keine Reste)
import tempfile  # noqa: E402
_d = tempfile.mkdtemp()
_files = [os.path.join(_d, n) for n in ("s.json", "r.log", "r.log.bak")]
for _f in _files[:2]:
    open(_f, "w").close()
api.OBSOLETE_FILES = tuple(_files)
api._remove_obsolete_files()
check(not any(os.path.exists(_f) for _f in _files), "veraltete Dateien entfernt (fehlende stoeren nicht)")
os.rmdir(_d)

# 4) Snapshot-Pfad
rec = open(os.path.join(HERE, "..", "backuppc-recovery", "run.sh"), encoding="utf-8").read()
eng = open(os.path.join(HERE, "..", "offsite-backup", "scripts", "restore_nas.sh"), encoding="utf-8").read()
check(".snapshots/" not in src and ".snapshots/" not in rec and ".snapshots/" not in eng,
      "kein .snapshots/ mehr (Offsite, Recovery, Rueckholung)")
check('BOXBASE="$OFFSITE_PATH/.zfs/snapshot/$SNAP"' in eng, "Rueckholung nutzt .zfs/snapshot")
check('REL_PREFIX=".zfs/snapshot/${SNAPSHOT_NAME}"' in rec, "Recovery nutzt .zfs/snapshot")

print()
if fails:
    print(f"{len(fails)} Fehler")
    sys.exit(1)
print("Alle Pruefungen bestanden")
