#!/usr/bin/env python3
"""Tests fuer offsite-backup/restore.py (Add-on-Seite von "Offsite zurueckholen"):
Planung (build_plan), Bestaetigungen, Start-Verweigerungen, Start-Skript
(ausgefuehrt gegen Attrappen), Abschluss eines abgestuerzten Laufs."""
import base64
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import types

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "offsite-backup"))
import restore as R  # noqa: E402

fails = []


def check(cond, msg):
    print(("[OK ] " if cond else "[FAIL] ") + msg)
    if not cond:
        fails.append(msg)


tmp = tempfile.mkdtemp()
import atexit  # noqa: E402
atexit.register(shutil.rmtree, tmp, ignore_errors=True)

# --- Pfade und Bestaetigungen ----------------------------------------------------
check(R.norm_abs("/ZPool/PBS/NAS/") == "/ZPool/PBS/NAS", "norm_abs: Schraegstrich am Ende")
for bad in ("/", "/ZPool", "ZPool/x", "/ZPool/../etc", "/ZPool//x", "/ZPool/./x", "/a/b\nc", ""):
    check(R.norm_abs(bad) is None, f"norm_abs lehnt {bad!r} ab")
check(R.norm_rel("/ZPool/BackupPC/") == "ZPool/BackupPC", "norm_rel: Schraegstriche aussen")
for bad in ("../x", "a/../b", "a/./b", "", "a//b", ".."):
    check(R.norm_rel(bad) is None, f"norm_rel lehnt {bad!r} ab")
check(R.confirm_ok("box-orig", "überschreiben") and R.confirm_ok("box-orig", "UEBERSCHREIBEN"),
      "Bestaetigung: Umlaut oder ue, Gross/klein egal")
check(not R.confirm_ok("box-orig", "") and not R.confirm_ok("box-orig", "ja"), "Bestaetigung fehlt -> nein")
check(R.confirm_ok("box-side", ""), "Nebenablage braucht kein Bestaetigungswort")
check(R.confirm_ok("cleanup", "loeschen") and not R.confirm_ok("cleanup", "UMSCHALTEN"), "Wort passt zur Aktion")

# --- Planung ---------------------------------------------------------------------
GB = 1024 ** 3
probe = {
    "datasets": {
        "ZPool": {"mnt": "/ZPool", "mounted": True, "avail": 13000 * GB, "lref": 0, "used": 0},
        "ZPool/BackupPC": {"mnt": "/ZPool/BackupPC", "mounted": True, "avail": 0, "lref": 5800 * GB, "used": 0},
        "ZPool/Docker": {"mnt": "/ZPool/Docker", "mounted": True, "avail": 0, "lref": 1 * GB, "used": 0},
        "ZPool/VMGuest": {"mnt": "/ZPool/VMGuest", "mounted": True, "avail": 0, "lref": 2 * GB, "used": 0},
        "ZPool/VMGuest/child": {"mnt": "/ZPool/VMGuest/child", "mounted": True, "avail": 0, "lref": 0, "used": 0},
    },
    "paths": {
        "/ZPool/Docker/backuppc/config": {"exists": True, "fs_source": "ZPool/Docker", "fs_type": "zfs", "fs_target": "/ZPool/Docker"},
        "/ZPool/Docker/backuppc/ssh_config": {"exists": False, "fs_source": "ZPool/Docker", "fs_type": "zfs", "fs_target": "/ZPool/Docker"},
        "/ZPool/PBS/NAS": {"exists": True, "fs_source": "ZPool", "fs_type": "zfs", "fs_target": "/ZPool"},
        "/mnt/usb/x": {"exists": True, "fs_source": "/dev/sdx1", "fs_type": "ext4", "fs_target": "/mnt/usb"},
    },
    "pbs_binds": ["/ZPool/PBS"],
}
SRC = {
    "pool": {"dest": "ZPool/BackupPC", "dataset": "ZPool/BackupPC", "path": "", "parallel": True, "recovery": "topdir"},
    "cfg": {"dest": "ZPool/Docker/backuppc/config", "dataset": "", "path": "/ZPool/Docker/backuppc/config", "parallel": False, "recovery": "import"},
    "ssh": {"dest": "ZPool/Docker/backuppc/ssh_config", "dataset": "", "path": "/ZPool/Docker/backuppc/ssh_config", "parallel": False, "recovery": "import"},
    "pbs": {"dest": "ZPool/PBS/NAS", "dataset": "ZPool", "path": "/ZPool/PBS/NAS", "parallel": False, "recovery": "none"},
    "vmg": {"dest": "ZPool/VMGuest", "dataset": "ZPool/VMGuest", "path": "", "parallel": False, "recovery": "none"},
    "img": {"dest": "ZPool/Image", "dataset": "ZPool/Image", "path": "", "parallel": True, "recovery": "none"},
    "usb": {"dest": "usb/x", "dataset": "", "path": "/mnt/usb/x", "parallel": False, "recovery": "none"},
}
CFG = {"pbs_vmid": 901, "bpc_container": "backuppc-backuppc", "bpc_vmid": 900}
RID = "20261221-160000"

res = R.build_plan([SRC["pool"], SRC["cfg"], SRC["ssh"], SRC["pbs"]], probe, RID, "", CFG, "orig")
it = {i["dest"]: i for i in res["plan"]["items"]}
check(not res["problems"], f"Plan BackupPC+PBS ohne Probleme ({res['problems']})")
p = it.get("ZPool/BackupPC", {})
check(p.get("target") == "/ZPool/BackupPC" and p.get("snap_dataset") == "ZPool/BackupPC" and p.get("snap_rel") == ""
      and p.get("service") == "backuppc" and p.get("parallel") is True, "Pool: ganzes Dataset, Dienst BackupPC")
check(p.get("side") == f"/ZPool/OffsiteRestore/{RID}/ZPool/BackupPC" and p.get("side_dataset") == f"ZPool/OffsiteRestore/{RID}",
      "Nebenablage unter <pool>/OffsiteRestore/<id>")
c = it.get("ZPool/Docker/backuppc/config", {})
check(c.get("snap_dataset") == "ZPool/Docker" and c.get("snap_rel") == "backuppc/config" and c.get("service") == "backuppc",
      "Verzeichnis-Quelle: Snapshot des umgebenden Datasets, relativer Pfad")
b = it.get("ZPool/PBS/NAS", {})
check(b.get("service") == "pbs" and b.get("snap_dataset") == "ZPool" and b.get("snap_rel") == "PBS/NAS",
      "PBS-Datastore: Dienst ueber die Einbindung des PBS-Containers erkannt")
check(any("ssh_config" in n and "gibt es derzeit nicht" in n for n in res["notes"]), "fehlender Ort wird als Hinweis gemeldet")

res = R.build_plan([SRC["img"]], probe, RID, "", CFG, "orig")
i0 = res["plan"]["items"][0] if res["plan"]["items"] else {}
check(i0.get("create_dataset") == "ZPool/Image" and i0.get("snap_dataset") == "" and i0.get("target") == "/ZPool/Image",
      "fehlendes Dataset (Totalverlust) -> wird angelegt, kein Sicherungs-Snapshot")

res = R.build_plan([SRC["vmg"]], probe, RID, "", CFG, "orig")
check(any("weitere Datasets" in x for x in res["problems"]), "weiteres Dataset unter dem Ziel -> kein Start am Originalort")
res = R.build_plan([SRC["vmg"]], probe, RID, "", CFG, "side")
check(not res["problems"], "... in die Nebenablage aber erlaubt")

res = R.build_plan([SRC["usb"]], probe, RID, "", CFG, "side")
check(any("nicht auf einem ZFS-Dataset" in x for x in res["problems"]), "Ziel ausserhalb von ZFS -> abgelehnt")

res = R.build_plan([SRC["pool"]], probe, RID, "", {"pbs_vmid": 901, "bpc_container": ""}, "orig")
check(any("BackupPC-Container nicht konfiguriert" in x for x in res["problems"]),
      "BackupPC-Quelle am Originalort ohne Container-Konfiguration -> kein Start")

ov = dict(SRC["cfg"], dest="ZPool/Docker/backuppc", path="/ZPool/Docker/backuppc")
probe["paths"]["/ZPool/Docker/backuppc"] = {"exists": True, "fs_source": "ZPool/Docker", "fs_type": "zfs", "fs_target": "/ZPool/Docker"}
res = R.build_plan([ov, SRC["cfg"]], probe, RID, "", CFG, "orig")
check(any("überlappen" in x for x in res["problems"]), "ueberlappende Ziele -> abgelehnt")

small = json.loads(json.dumps(probe))
small["datasets"]["ZPool"]["avail"] = 100 * GB
res = R.build_plan([SRC["pool"]], small, RID, "", CFG, "side")
check(any("Zu wenig Platz" in x for x in res["problems"]), "Nebenablage: zu wenig Platz -> abgelehnt")

own = json.loads(json.dumps(probe))
own["datasets"]["ZPool/OffsiteRestore"] = {"mnt": "/srv/restore", "mounted": True, "avail": 0, "lref": 0, "used": 0}
res = R.build_plan([SRC["cfg"]], own, RID, "", CFG, "side")
check(res["plan"]["items"][0]["side"] == f"/srv/restore/{RID}/ZPool/Docker/backuppc/config",
      "eigener Einhaengepunkt von OffsiteRestore wird beachtet")

# Codex-Befund #22: Pfad relativ zum Dataset (vom Backup unterstuetzt)
relsrc = dict(SRC["pbs"], path="PBS/NAS")
res = R.build_plan([relsrc], probe, RID, "", CFG, "orig")
i0 = res["plan"]["items"][0] if res["plan"]["items"] else {}
check(not res["problems"] and i0.get("target") == "/ZPool/PBS/NAS" and i0.get("snap_rel") == "PBS/NAS"
      and i0.get("service") == "pbs", f"relativer Pfad wird gegen das Dataset aufgeloest ({res['problems']})")
check(R._rel_paths([relsrc]) == [["ZPool", "PBS/NAS"]] and R._candidate_paths([relsrc]) == [],
      "Sonde bekommt den relativen Pfad zur Aufloesung")
res = R.build_plan([dict(relsrc, path="../etc")], probe, RID, "", CFG, "orig")
check(res["problems"], "relativer Pfad mit .. -> abgelehnt")

# Codex-Befund #22: Dataset vorhanden, aber nicht eingehaengt
unm = json.loads(json.dumps(probe))
unm["datasets"]["ZPool/BackupPC"]["mounted"] = False
res = R.build_plan([SRC["pool"]], unm, RID, "", CFG, "orig")
check(any("nicht eingehängt" in x for x in res["problems"]), "nicht eingehaengtes Dataset -> kein Start am Originalort")

# Codex-Befund #22: BackupPC-Quelle in einer PBS-Einbindung -> beide Dienste
both = dict(SRC["cfg"], dest="ZPool/PBS/bpc", path="/ZPool/PBS/bpc", recovery="import")
probe["paths"]["/ZPool/PBS/bpc"] = {"exists": True, "real": "/ZPool/PBS/bpc", "fs_source": "ZPool", "fs_type": "zfs", "fs_target": "/ZPool"}
res = R.build_plan([both], probe, RID, "", CFG, "orig")
check(res["plan"]["items"][0]["service"] == "backuppc,pbs" and "BackupPC" in res["rows"][0]["service"]
      and "Proxmox" in res["rows"][0]["service"], "Ziel gehoert zu BackupPC und PBS -> beide")

# Codex-Befund #22: fehlendes Dataset unter einem Pool mit eigenem Einhaengepunkt
cust = {"datasets": {"tank": {"mnt": "/mnt/storage", "mounted": True, "avail": 10 * GB, "lref": 0, "used": 0}},
        "paths": {}, "pbs_binds": []}
res = R.build_plan([{"dest": "tank/BackupPC", "dataset": "tank/BackupPC", "path": "", "parallel": False}], cust, RID, "", CFG, "orig")
i0 = res["plan"]["items"][0] if res["plan"]["items"] else {}
check(i0.get("target") == "/mnt/storage/BackupPC" and i0.get("create_dataset") == "tank/BackupPC",
      f"fehlendes Dataset erbt den Einhaengepunkt des Vorfahren ({i0.get('target')})")
cust["datasets"]["tank"]["mnt"] = "legacy"
res = R.build_plan([{"dest": "tank/BackupPC", "dataset": "tank/BackupPC", "path": ""}], cust, RID, "", CFG, "orig")
check(res["problems"], "Vorfahr mit legacy-Einhaengepunkt -> abgelehnt")

# Codex-Befund #22: symbolische Verknuepfung im Zielpfad
probe["paths"]["/ZPool/Docker/backuppc/config"]["real"] = "/ZPool/Docker/echt/config"
res = R.build_plan([SRC["cfg"]], probe, RID, "", CFG, "orig")
check(any("symbolische Verknüpfung" in x for x in res["problems"]), "Zielpfad mit Verknuepfung -> abgelehnt")
probe["paths"]["/ZPool/Docker/backuppc/config"]["real"] = "/ZPool/Docker/backuppc/config"

# Eigentuemer: Vorgabe der Quelle > heutiger Eigentuemer des Ziels > unbekannt (Hinweis)
own = json.loads(json.dumps(probe))
own["datasets"]["ZPool/BackupPC"]["owner"] = "1000:1000"
own["paths"]["/ZPool/Docker/backuppc/config"]["owner"] = "1000:1001"
res = R.build_plan([SRC["pool"], SRC["cfg"], dict(SRC["vmg"], dest="ZPool/VMGuest", owner="0:100")], own, RID, "", CFG, "side")
o = {i["dest"]: i["owner"] for i in res["plan"]["items"]}
check(o.get("ZPool/BackupPC") == "1000:1000" and o.get("ZPool/Docker/backuppc/config") == "1000:1001"
      and o.get("ZPool/VMGuest") == "0:100", f"Eigentuemer aus Vorgabe bzw. Ziel ({o})")
res = R.build_plan([SRC["img"]], own, RID, "", CFG, "orig")
check(any("Eigentümer unbekannt" in n for n in res["notes"]), "fehlendes Ziel ohne Vorgabe -> Hinweis")
res = R.build_plan([dict(SRC["cfg"], owner="root")], own, RID, "", CFG, "orig")
check(any("Eigentümer" in x for x in res["problems"]), "ungueltige Eigentuemer-Vorgabe -> abgelehnt")

# --- Start-Verweigerungen ------------------------------------------------------------
sent = []
opts = {"offsite_user": "u", "offsite_host": "box", "offsite_port": 23, "offsite_path": "/home",
        "pbs_lxc_vmid": 901, "pbs_datastore": "NAS", "backuppc_lxc_vmid": 900,
        "backuppc_container_name": "backuppc-backuppc", "rsync_parallel_jobs": 3,
        "backup_sources": list(SRC.values())}
R.configure(nas_ssh=lambda cmd, timeout=0: (sent.append(cmd), None)[1], read_options=lambda: opts,
            box_snapshot_names=lambda: {"2026-12-21T20-00-00"}, offsite_key=os.path.join(tmp, "key"),
            backup_active=lambda: False, log=None)
ok, msg = R.start("box-orig", dests=["ZPool/BackupPC"], confirm="")
check(not ok and "ÜBERSCHREIBEN" in msg and not sent, "Originalort ohne Bestaetigung -> nichts gesendet")
ok, msg = R.start("rm-rf", dests=["ZPool/BackupPC"])
check(not ok and not sent, "unbekannte Aktion -> nichts gesendet")
ok, msg = R.start("undo", rid="../../etc", confirm="ZURÜCKROLLEN")
check(not ok and not sent, "ungueltige ID -> nichts gesendet")
R.configure(backup_active=lambda: True)
ok, msg = R.start("box-side", dests=["ZPool/BackupPC"])
check(not ok and "Backup läuft" in msg and not sent, "laufendes Backup -> keine Rueckholung")
R.configure(backup_active=lambda: False)
r = R.preview(["ZPool/BackupPC"], "Snap_gibtsnicht", "side")
check(not r["ok"] and "gibt es auf der Storage Box nicht" in r["message"], "unbekannter Box-Snapshot -> abgelehnt")
r = R.preview(["ZPool/Unbekannt"], "", "side")
check(not r["ok"] and "Unbekannte Quellen" in r["message"], "unbekannte Quelle -> abgelehnt")
r = R.preview(["ZPool/BackupPC"], "", "side")
check(not r["ok"] and "nicht erreichbar" in r["message"], "ZFS-Host nicht erreichbar -> abgelehnt")

# --- Start-Skript gegen Attrappen ausfuehren -----------------------------------------
scripts = os.path.join(tmp, "scripts")
os.makedirs(scripts)
for n in ("restore_nas.sh", "nas_bootstrap.sh"):
    shutil.copy(os.path.join(HERE, "..", "offsite-backup", "scripts", n), scripts)
R.SCRIPTS_DIR = scripts
with open(os.path.join(tmp, "key"), "w") as f:
    f.write("-----BEGIN OPENSSH PRIVATE KEY-----\ngeheim\n-----END OPENSSH PRIVATE KEY-----\n")
fake = os.path.join(tmp, "bin")
os.makedirs(fake)
with open(os.path.join(fake, "screen"), "w") as f:
    f.write('#!/usr/bin/env bash\nif [ "$1" = -ls ]; then [ -f "$FAKE_STATE/started" ] && echo "	123.offsite-restore	(Detached)"; '
            '[ -f "$FAKE_STATE/backup" ] && echo "	9.offsite-backup	(Detached)"; exit 0; fi\n'
            'if [ "$1" = -dmS ]; then env > "$FAKE_STATE/env"; echo "$@" > "$FAKE_STATE/args"; : > "$FAKE_STATE/started"; '
            # wie der echte screen-Server: ein langlebiger Prozess erbt die offenen Dateien
            '( sleep 4 >/dev/null 2>&1 & ) ; fi\n')
with open(os.path.join(fake, "pgrep"), "w") as f:
    f.write("#!/usr/bin/env bash\nexit 1\n")
for n in ("screen", "pgrep"):
    os.chmod(os.path.join(fake, n), 0o755)
rundir = os.path.join(tmp, "shm", "offsite-restore")
R.RUNDIR = rundir
R.JOB_LOCK = os.path.join(tmp, "job.lock")
R.LOCK_WAIT = 1
plan = {"id": RID, "snapshot": "", "items": [{"dest": "ZPool/BackupPC"}]}
env = R._env({"opts": dict(opts, offsite_user="u'; touch /tmp/pwned; '"), "bpc_vmid": 900, "bpc_container": "backuppc-backuppc",
              "pbs_vmid": 901, "pbs_store": "NAS"}, "box-orig", RID)
script = R._launcher("box-orig", RID, plan, env, with_key=True)
check("geheim" not in script, "Key steht nicht im Klartext im Start-Skript")
st = os.path.join(tmp, "st")
os.makedirs(st)
run = lambda s: subprocess.run(["bash", "-s"], input=s, capture_output=True, text=True,  # noqa: E731
                               env=dict(os.environ, PATH=fake + ":" + os.environ["PATH"], FAKE_STATE=st))
p = run(script)
check("__STARTED__" in p.stdout, f"Start-Skript meldet __STARTED__ ({p.stdout.strip()[-60:]} {p.stderr.strip()[-120:]})")
check(not os.path.exists("/tmp/pwned"), "Werte sind gequotet (keine Einschleusung)")
eng_ok = open(os.path.join(rundir, "restore_nas.sh"), "rb").read() == open(os.path.join(scripts, "restore_nas.sh"), "rb").read()
check(eng_ok, "Rueckhol-Skript unveraendert uebertragen")
check(json.load(open(os.path.join(rundir, "plan.json"))) == plan, "Plan uebertragen")
kst = os.stat(os.path.join(rundir, "offsite_key"))
check(stat.S_IMODE(kst.st_mode) == 0o600 and "geheim" in open(os.path.join(rundir, "offsite_key")).read(),
      "Key-Datei 600 im RAM-Verzeichnis")
envtxt = open(os.path.join(st, "env")).read()
check("RESTORE_ACTION=box-orig" in envtxt and "NAS_SCRIPT=restore_nas.sh" in envtxt and "BPC_CONTAINER=backuppc-backuppc" in envtxt
      and f"RUNDIR={rundir}" in envtxt, "Umgebung fuer die Rueckholung gesetzt")
check("OFFSITE_USER=u'; touch /tmp/pwned; '" in envtxt, "Sonderzeichen kommen unveraendert an")
check(json.load(open(os.path.join(rundir, "meta.json")))["action"] == "box-orig", "meta.json geschrieben")
free = subprocess.run(["flock", "-n", R.JOB_LOCK, "true"]).returncode == 0
check(free, "Session erbt die Start-Sperre nicht (Lauf bekommt sie)")
# zweiter Start, waehrend die Session laeuft -> abgewiesen, nichts ueberschrieben
p = run(R._launcher("box-side", RID, None, env, with_key=False))
check("__ALREADY_RUNNING__" in p.stdout and os.path.exists(os.path.join(rundir, "offsite_key")),
      "laufende Rueckholung -> zweiter Start abgewiesen, nichts geraeumt")
os.unlink(os.path.join(st, "started"))
open(os.path.join(st, "backup"), "w").close()
p = run(R._launcher("box-side", RID, None, env, with_key=False))
check("__BACKUP_RUNNING__" in p.stdout, "laufendes Backup -> Start abgewiesen")
os.unlink(os.path.join(st, "backup"))
p = run(R._launcher("undo", RID, None, env, with_key=False))
check("__STARTED__" in p.stdout and not os.path.exists(os.path.join(rundir, "offsite_key")),
      "lokale Aktion ohne Key gestartet")
os.unlink(os.path.join(st, "started"))
# Codex-Befund #22: gemeinsame Sperre belegt (Backup startet gerade) -> kein Start
holder = subprocess.Popen(["bash", "-c", f"exec 7>{R.JOB_LOCK}; flock 7; sleep 3"])
import time  # noqa: E402
time.sleep(0.5)
p = run(R._launcher("box-side", RID, None, env, with_key=False))
holder.wait()
check("__LOCK_BUSY__" in p.stdout and not os.path.exists(os.path.join(st, "started")),
      "gemeinsame Sperre belegt -> Start abgewiesen")
# backup.sh-Start und backup_nas.sh nehmen dieselbe Sperre
bsh = open(os.path.join(HERE, "..", "offsite-backup", "scripts", "backup.sh"), encoding="utf-8").read()
bnas = open(os.path.join(HERE, "..", "offsite-backup", "scripts", "backup_nas.sh"), encoding="utf-8").read()
check("exec 8>/run/lock/offsite-job.lock" in bsh and bsh.index("flock -w 30 8") < bsh.index('screen -dmS'),
      "Backup-Start prueft und startet unter der gemeinsamen Sperre")
check('OFFSITE_JOB_LOCK="${OFFSITE_JOB_LOCK:-/run/lock/offsite-job.lock}"' in bnas
      and bnas.index("flock -w") < bnas.index("\nensure_packages\n") and R.JOB_LOCK != "" ,
      "Backup-Lauf haelt die gemeinsame Sperre fuer seine Laufzeit")

# --- Zustand und Abschluss -------------------------------------------------------------
check(R._classify({"screen": True, "run": {"rundir": True, "age": 30}}) == "running", "laufend")
check(R._classify({"screen": True, "run": {"rundir": True, "age": 4000}}) == "stalled", "haengend")
check(R._classify({"run": {"rundir": True, "exit_code": "0"}}) == "finished", "beendet")
check(R._classify({"run": {"rundir": True, "exit_code": None}}) == "crashed", "abgestuerzt")
check(R._classify({"run": {"rundir": False}}) == "idle", "frei")
sent.clear()
fresh = {"ok": True, "run": {"rundir": True, "exit_code": None, "age": 5, "dir_age": 5, "meta": {}}}
check(R.finalize(fresh) is False and not sent, "gerade gestarteter Lauf (ohne exit_code) wird nicht geraeumt")
R.LOG_DIR = os.path.join(tmp, "logs")
old = {"ok": True, "restores": [], "run": {"rundir": True, "exit_code": "3", "age": 50, "dir_age": 50, "log": "x\n",
                                          "meta": {"id": RID, "action": "box-orig"}}}
old["run"]["meta"]["run_id"] = "abc123"
check(R.finalize(old) is True and any("rm -rf" in c for c in sent), "beendeter Lauf: archiviert und geraeumt")
cmd = next(c for c in sent if "rm -rf" in c)
check("abc123" in cmd and '[ "$cur" = abc123 ] && rm -rf' in cmd,
      "geraeumt wird nur das RUNDIR genau dieses Laufs (run_id)")
# Codex-Befund #22: waehrend eines Starts (Sperre gehalten) wird nicht abgeschlossen
sent.clear()
R._lock.acquire()
try:
    check(R.finalize(old) is False and not sent, "Abschluss waehrend eines Starts -> nichts geraeumt")
finally:
    R._lock.release()
# Raeum-Befehl gegen ein echtes Verzeichnis: fremde run_id bleibt stehen
rd2 = os.path.join(tmp, "shm2")
os.makedirs(rd2)
with open(os.path.join(rd2, "meta.json"), "w") as f:
    json.dump({"run_id": "neu999"}, f)
c2 = cmd.replace(R.RUNDIR, rd2)
subprocess.run(["bash", "-c", c2], env=dict(os.environ, PATH=fake + ":" + os.environ["PATH"]))
check(os.path.isdir(rd2), "neuer Lauf (andere run_id) bleibt erhalten")
with open(os.path.join(rd2, "meta.json"), "w") as f:
    json.dump({"run_id": "abc123"}, f)
subprocess.run(["bash", "-c", c2], env=dict(os.environ, PATH=fake + ":" + os.environ["PATH"]))
check(not os.path.exists(rd2), "eigener Lauf (gleiche run_id) wird geraeumt")
names = os.listdir(R.LOG_DIR)
check(len(names) == 1 and names[0].startswith(f"{RID}-box-orig-") and names[0].endswith("-rc3.log"), f"Protokollname {names}")
check(R.log_text("../../etc/passwd") is None, "Protokoll-Abruf nur mit gueltigem Namen")

# --- PBS-Pruefumgebung: ihre Nebenablage nicht neu befuellen, umschalten, loeschen ---
def probe_with(env):
    pr = {"ok": True, "screen": False, "proc": False, "backup_screen": False, "backup_proc": False,
          "run": {"rundir": False}, "restores": [{"id": RID, "items": []}], "pbs_env": env}
    return lambda cmd, timeout=0: (sent.append(cmd), types.SimpleNamespace(returncode=0, stdout=json.dumps(pr), stderr=""))[1]


for env, act, blocked in (({"id": RID, "phase": "laeuft"}, "cleanup", True),
                          ({"id": RID, "phase": "laeuft"}, "side-orig", True),
                          ({"id": RID, "phase": "laeuft"}, "box-side", True),
                          ({"id": "?", "phase": "unlesbar"}, "cleanup", True),
                          ({"id": RID, "phase": "laeuft"}, "undo", False),
                          ({"id": "20261201-000000", "phase": "laeuft"}, "cleanup", False)):
    sent.clear()
    R.configure(nas_ssh=probe_with(env))
    ok, msg = R.start(act, rid=RID, confirm=R.CONFIRM.get(act, ""))
    launched = any("B_ENGINE" in c or "B_BOOT" in c for c in sent)
    if blocked:
        check(not ok and "Prüfumgebung" in msg and not launched, f"Pruefumgebung auf {env['id']}: {act} verweigert ({msg})")
    else:
        check("Prüfumgebung" not in msg, f"Pruefumgebung auf {env['id']}: {act} nicht deswegen verweigert ({msg})")
R.configure(nas_ssh=lambda cmd, timeout=0: (sent.append(cmd), None)[1])
check("ENV_STATE=" in open(os.path.join(HERE, "..", "offsite-backup", "scripts", "restore_nas.sh")).read(),
      "Rueckhol-Skript prueft die Pruefumgebung selbst (zweite Linie)")

print()
if fails:
    print(f"{len(fails)} Fehler")
    sys.exit(1)
print("Alle Pruefungen bestanden")
