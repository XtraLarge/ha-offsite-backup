#!/usr/bin/env python3
"""Tests fuer offsite-backup/pbs_env.py (Add-on-Seite der PBS-Pruefumgebung)."""
import atexit
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import types

HERE = os.path.dirname(os.path.abspath(__file__))
WORK = tempfile.mkdtemp()
atexit.register(shutil.rmtree, WORK, True)
os.environ["OFFSITE_SCRIPTS_DIR"] = os.path.join(WORK, "scripts")
os.environ["PBS_ENV_STATUS_FILE"] = os.path.join(WORK, "status.json")
os.environ["PBS_ENV_LOG_FILE"] = os.path.join(WORK, "logs", "pbs_env.log")
os.makedirs(os.environ["OFFSITE_SCRIPTS_DIR"])
sys.path.insert(0, os.path.join(HERE, "..", "offsite-backup"))
import pbs_env  # noqa: E402

FAILS = 0


def check(msg, cond):
    global FAILS
    print(("[OK ] " if cond else "[FAIL] ") + msg)
    if not cond:
        FAILS += 1


# --- candidates / newest_dump / parse_result ------------------------------------
RST = {"reachable": True, "running": False, "restores": [
    {"id": "20261222-090000", "snapshot": "Snap1", "side_complete": True, "side_exists": True, "side_used": 5,
     "items": [{"dest": "ZPool/PBS/NAS", "service": "pbs", "side": "/ZPool/OffsiteRestore/20261222-090000/ZPool/PBS/NAS"},
               {"dest": "ZPool/Docker/x", "service": "backuppc", "side": "/ZPool/OffsiteRestore/20261222-090000/ZPool/Docker/x"}]},
    {"id": "20261222-080000", "side_complete": False, "side_exists": True,
     "items": [{"dest": "ZPool/PBS/NAS", "service": "pbs", "side": "/ZPool/OffsiteRestore/20261222-080000/ZPool/PBS/NAS"}]},
    {"id": "20261222-070000", "side_complete": True, "side_exists": True,
     "items": [{"dest": "ZPool/PBS/NAS", "service": "backuppc,pbs", "side": "/ZPool/OffsiteRestore/20261222-070000/ZPool/PBS/NAS"},
               {"dest": "ZPool/Y", "service": "pbs", "side": ""}]},
]}
c = pbs_env.candidates(RST)
check("Kandidaten: nur vollstaendige Nebenablagen mit PBS-Eintrag",
      [(x["id"], x["dest"]) for x in c] == [("20261222-090000", "ZPool/PBS/NAS"), ("20261222-070000", "ZPool/PBS/NAS")])
check("Kandidaten: leerer Zustand", pbs_env.candidates({}) == [] and pbs_env.candidates(None) == [])
D = [{"filename": "vzdump-lxc-901-2026_12_14-00_00_01.tar.zst", "vmid": 901, "path": "/d/a"},
     {"filename": "vzdump-lxc-901-2026_12_21-00_00_01.tar.zst", "vmid": 901, "path": "/d/b"},
     {"filename": "vzdump-lxc-902-2026_12_22-00_00_01.tar.zst", "vmid": 902, "path": "/d/c"}]
check("neueste vzdump des PBS", pbs_env.newest_dump(D, 901)["path"] == "/d/b")
check("keine vzdump -> None", pbs_env.newest_dump(D, 903) is None and pbs_env.newest_dump(None, 901) is None)
check("Ergebnis: letzte Zeile zaehlt",
      pbs_env.parse_result('x\nPBS_ENV_RESULT {"ok":false}\nPBS_ENV_RESULT {"ok":true,"msg":"m"}\n') == {"ok": True, "msg": "m"})
check("Ergebnis: kaputt/fehlend -> None",
      pbs_env.parse_result("PBS_ENV_RESULT {kaputt") is None and pbs_env.parse_result("nichts") is None
      and pbs_env.parse_result('PBS_ENV_RESULT [1]') is None)

# --- remote_cmd: echte Ausfuehrung mit einem Ersatz-Skript ------------------------
with open(os.path.join(os.environ["OFFSITE_SCRIPTS_DIR"], "pbs_env_nas.sh"), "w") as f:
    f.write('#!/usr/bin/env bash\n'
            'in="$(cat)"\n'
            'printf "dir=%s\\n" "$(dirname "$0")"\n'
            'printf "side=[%s] action=%s stdin=[%s]\\n" "$PBS_ENV_SIDE" "$PBS_ENV_ACTION" "$in"\n'
            'echo \'PBS_ENV_RESULT {"ok":true,"msg":"fertig"}\'\n')
cmd = pbs_env.remote_cmd("status", {"PBS_ENV_SIDE": "/a b/'x'$(id)"})
# Wie per ssh: die Befehle kommen ueber stdin, dahinter weitere Eingabe
p = subprocess.run(["bash"], input=cmd + "echo NACH_DEM_SKRIPT\n", capture_output=True, text=True, timeout=30)
out = p.stdout
check("Werte unveraendert und ohne Ausfuehrung uebergeben", "side=[/a b/'x'$(id)] action=status" in out)
check("Skript liest nicht die ssh-Eingabe (stdin=/dev/null)", "stdin=[]" in out)
check("Ergebnis-Zeile kommt an", (pbs_env.parse_result(out) or {}).get("msg") == "fertig")
d = next((ln[4:] for ln in out.splitlines() if ln.startswith("dir=")), "")
check("Arbeitsverzeichnis danach entfernt", d.startswith("/dev/shm/offsite-pbs-env.") and not os.path.exists(d))
check("rc des Skripts wird weitergegeben", p.returncode == 0)

# --- start/verify/stop mit Attrappen ----------------------------------------------
calls = []
STATE = {"env": {"ok": True, "msg": "ok", "state": None, "ct": "absent"}}


def nas_ssh_long(c, timeout=0):
    action = c.split("PBS_ENV_ACTION=", 1)[1].split(" ", 1)[0]
    calls.append((action, c))
    if action == "status":
        res = STATE["env"]
    elif action == "start":
        time.sleep(0.2)
        res = {"ok": True, "msg": "bereit", "state": {"phase": "laeuft"}}
    elif action == "verify":
        res = {"ok": True, "msg": "Pruefung gestartet", "state": {"phase": "laeuft"}}
    else:
        res = {"ok": True, "msg": "beendet", "state": None}
    return types.SimpleNamespace(returncode=0, stdout="log\nPBS_ENV_RESULT " + json.dumps(res) + "\n", stderr="")


OPTS = {"pbs_lxc_vmid": 901, "pbs_datastore": "NAS", "pbs_lxc_os_storage": "local-lvm"}
RS = {"val": dict(RST)}
pbs_env.configure(nas_ssh_long=nas_ssh_long, read_options=lambda: dict(OPTS),
                  restore_state=lambda force: RS["val"], list_vzdump=lambda: (list(D), None), log=None)
SIDE = "/ZPool/OffsiteRestore/20261222-090000/ZPool/PBS/NAS"
ok, msg = pbs_env.start("../x", SIDE)
check("start: ungueltige ID", not ok)
ok, msg = pbs_env.start("20261222-080000", "/ZPool/OffsiteRestore/20261222-080000/ZPool/PBS/NAS")
check("start: unvollstaendige Nebenablage verweigert", not ok and "Keine vollständige" in msg)
ok, msg = pbs_env.start("20261222-090000", "/ZPool/OffsiteRestore/20261222-090000/ZPool/Docker/x")
check("start: Nebenablage ohne PBS verweigert", not ok)
RS["val"] = dict(RST, running=True)
ok, msg = pbs_env.start("20261222-090000", SIDE)
check("start: waehrend einer Rueckholung verweigert", not ok and "Rückholung" in msg)
RS["val"] = dict(RST)
STATE["env"] = {"ok": True, "state": {"phase": "laeuft"}}
pbs_env._cache["ts"] = 0
ok, msg = pbs_env.start("20261222-090000", SIDE)
check("start: laufende Umgebung -> verweigert", not ok and "läuft bereits" in msg)
STATE["env"] = {"ok": True, "state": None}
OPTS["pbs_lxc_vmid"] = 905
ok, msg = pbs_env.start("20261222-090000", SIDE)
check("start: keine vzdump des PBS -> verweigert", not ok and "vzdump" in msg)
OPTS["pbs_lxc_vmid"] = 9901
ok, msg = pbs_env.start("20261222-090000", SIDE)
check("start: pbs_lxc_vmid = VMID der Pruefumgebung -> verweigert", not ok)
OPTS["pbs_lxc_vmid"] = 901
calls.clear()
ok, msg = pbs_env.start("20261222-090000", SIDE)
check("start: angenommen, neueste vzdump", ok and "2026_12_21" in msg)
check("start: laeuft im Hintergrund", pbs_env.op_status()["status"] == "running")
ok2, msg2 = pbs_env.stop()
check("stop waehrend des Starts verweigert", not ok2)
pbs_env._thread.join(5)
st = pbs_env.op_status()
check("start: danach erledigt", st["status"] == "done" and st["msg"] == "bereit")
sc = next(c for a, c in calls if a == "start")
check("start: Eingaben an das Skript", all(s in sc for s in ("PBS_ENV_DUMP=/d/b", "PBS_ENV_ID=20261222-090000",
      "PBS_ENV_SIDE=" + SIDE, "PBS_VMID=901", "PBS_STORE=NAS", "PBS_ENV_VMID=9901", "PBS_ENV_STORAGE=PBS-OFFSITE",
      "PBS_ENV_OS_STORAGE=local-lvm")))
check("Protokoll geschrieben", "log" in pbs_env.log_tail())
ok, msg = pbs_env.verify()
check("verify", ok and "gestartet" in msg)
ok, msg = pbs_env.stop()
pbs_env._thread.join(5)
check("stop", ok and pbs_env.op_status()["msg"] == "beendet")

# Unterbrochen: Status "running" ohne lebenden Thread (Add-on-Neustart)
pbs_env._status_write("running", "Start", "läuft …")
check("unterbrochener Lauf wird als Fehler gemeldet", pbs_env.op_status()["status"] == "error")

# ZFS-Host nicht erreichbar
pbs_env.configure(nas_ssh_long=lambda c, timeout=0: None)
res = pbs_env.status(force=True)
check("Host nicht erreichbar -> ok=false", res.get("ok") is False and "nicht erreichbar" in res.get("msg", ""))

print()
if FAILS:
    print(f"{FAILS} Fehler")
    sys.exit(1)
print("Alle Pruefungen bestanden")
