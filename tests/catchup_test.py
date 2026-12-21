#!/usr/bin/env python3
"""Regressionstest Etappen-Modus (Offsite Backup 1.15.0).

Hintergrund (2026-12-09/10): Ein Offsite-Lauf parallel zu BackupPC macht den
Pool-Stand nur crash-konsistent und bremst beide Seiten massiv aus. Statt fester
Zeitfenster pausiert der Lauf jetzt dynamisch, sobald BackupPC aktiv wird, und
setzt automatisch fort, sobald BackupPC lange genug ruhig ist.

Geprueft (mit nachgebildeten NAS-Antworten, ohne Netz):
  1. Pause erst nach PAUSE_CONFIRM_CHECKS Treffern in Folge, nie nach Transferende
  2. keine Pause bei unbekanntem Zustand, Abbruch-Marker oder abgeschaltetem Modus
  3. Fortsetzung erst nach CATCHUP_IDLE_SECS ununterbrochener Ruhe; Aktivitaet
     dazwischen startet die Ruhezeit neu
  4. Abbruch beendet den Etappen-Modus
  5. Abschluss: rc=75 setzt den Modus, rc=0 und echte Fehler beenden ihn
  6. Shell-Abfrage (_BUSY_SNIPPET) liefert ein auswertbares Ergebnis
  7. Muster in api.py und backup_nas.sh identisch; transfer_done-Marker steht
     nach der Quellen-Schleife und vor dem Storage-Box-Snapshot
"""
import os
import re
import subprocess
import sys
import tempfile

os.environ.pop("SUPERVISOR_TOKEN", None)
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "offsite-backup"))
import api  # noqa: E402

NAS = os.path.join(HERE, "..", "offsite-backup", "scripts", "backup_nas.sh")
fails = []


def check(cond, msg):
    print(("[OK ] " if cond else "[FAIL] ") + msg)
    if not cond:
        fails.append(msg)


tmp = tempfile.mkdtemp()
import atexit as _atexit  # noqa: E402
import shutil as _shutil  # noqa: E402
_atexit.register(_shutil.rmtree, tmp, ignore_errors=True)  # keine Reste in /tmp
api.CATCHUP_MARKER = os.path.join(tmp, "catchup-pending")
api.ABORT_MARKER = os.path.join(tmp, "aborted-by-user")
api.PERMANENT_FAIL_MARKER = os.path.join(tmp, "permanent-fail")
api.BACKUP_LOCK = os.path.join(tmp, "backup-running")

opts = {"auto_resume_backup": True}
probe = {"val": (0, False)}
calls = {"stop": 0, "trigger": 0, "status": [], "keep": []}

orig_probe = api._backuppc_probe
api.read_options = lambda: dict(opts)
api._backuppc_probe = lambda: probe["val"]
def _fake_stop(keep_resume=False):
    calls["stop"] += 1
    calls["keep"].append(keep_resume)


api._stop_nas_run = _fake_stop
api._archive_run_log = lambda *a, **k: None
api._nas_ssh = lambda *a, **k: None


def _fake_trigger(_auto=False):
    calls["trigger"] += 1
    return True, "ok"


api.trigger_backup = _fake_trigger
api._write_final_status = lambda status, reason="", smoke=None: calls["status"].append((status, reason))


def reset():
    for p in (api.CATCHUP_MARKER, api.ABORT_MARKER, api.PERMANENT_FAIL_MARKER):
        if os.path.exists(p):
            os.remove(p)
    api._catchup.update(idle_since=0.0, busy_hits=0, last_check=0.0)
    api._resume.update(attempts=0, next_at=0.0)
    calls.update(stop=0, trigger=0, status=[], keep=[])
    opts["auto_resume_backup"] = True
    probe["val"] = (0, False)


S = api.BUSY_CHECK_SECS

# --- 1) Pause ------------------------------------------------------------------
reset()
probe["val"] = (5, False)
p1 = api._maybe_pause_for_backuppc(now=1000)
p2 = api._maybe_pause_for_backuppc(now=1000 + S // 2)        # zu frueh, keine Pruefung
p3 = api._maybe_pause_for_backuppc(now=1000 + S)
check(not p1 and not p2 and p3, "Pause erst beim 2. Treffer in Folge (im Pruefabstand)")
check(calls["stop"] == 1, "Pause beendet den NAS-Lauf genau einmal")
check(calls["keep"] == [True], "Pause behaelt Snapshot und Fortsetzungsstand (keep_resume=True)")
check(os.path.exists(api.CATCHUP_MARKER), "Pause setzt den Etappen-Marker")
check(calls["status"] and calls["status"][-1][0] == "paused" and "Pausiert" in calls["status"][-1][1],
      "Pause meldet Status paused mit Grund 'Pausiert …'")

reset()
probe["val"] = (5, False)
api._maybe_pause_for_backuppc(now=1000)
probe["val"] = (0, False)
api._maybe_pause_for_backuppc(now=1000 + S)
probe["val"] = (5, False)
p = api._maybe_pause_for_backuppc(now=1000 + 2 * S)
check(not p and calls["stop"] == 0, "Treffer muessen in Folge kommen (Ruhe dazwischen setzt zurueck)")

reset()
probe["val"] = (5, True)
res = [api._maybe_pause_for_backuppc(now=1000 + i * S) for i in range(4)]
check(not any(res) and calls["stop"] == 0, "nach Transferende wird nie pausiert")

# --- 2) keine Pause in Sonderfaellen ------------------------------------------
reset()
probe["val"] = None
res = [api._maybe_pause_for_backuppc(now=1000 + i * S) for i in range(3)]
check(not any(res), "unbekannter Zustand (NAS nicht erreichbar) -> keine Pause")

reset()
open(api.ABORT_MARKER, "w").close()
probe["val"] = (5, False)
res = [api._maybe_pause_for_backuppc(now=1000 + i * S) for i in range(3)]
check(not any(res), "Abbruch-Marker -> keine Pause")

reset()
opts["auto_resume_backup"] = False
probe["val"] = (5, False)
res = [api._maybe_pause_for_backuppc(now=1000 + i * S) for i in range(3)]
check(not any(res), "auto_resume_backup=false -> Etappen-Modus aus, keine Pause")

# --- 3) Fortsetzung -------------------------------------------------------------
I = api.CATCHUP_IDLE_SECS
reset()
api._set_catchup("test")
probe["val"] = (0, False)
t0 = 10000
r = [api._maybe_resume_catchup(now=t0)]
r.append(api._maybe_resume_catchup(now=t0 + I - S))
r.append(api._maybe_resume_catchup(now=t0 + I))
check(r == [False, False, True] and calls["trigger"] == 1,
      f"Fortsetzung erst nach {I // 60} min ununterbrochener Ruhe")

reset()
api._set_catchup("test")
probe["val"] = (0, False)
api._maybe_resume_catchup(now=t0)
probe["val"] = (3, False)
api._maybe_resume_catchup(now=t0 + 10 * S)                      # BackupPC wieder aktiv
probe["val"] = (0, False)
api._maybe_resume_catchup(now=t0 + 11 * S)                      # Ruhe beginnt neu
early = api._maybe_resume_catchup(now=t0 + 11 * S + I - S)
late = api._maybe_resume_catchup(now=t0 + 11 * S + I)
check(not early and late and calls["trigger"] == 1, "Aktivitaet zwischendurch startet die Ruhezeit neu")

reset()
probe["val"] = (0, False)
res = [api._maybe_resume_catchup(now=t0 + i * I) for i in range(3)]
check(not any(res), "ohne Etappen-Marker keine Fortsetzung")

reset()
api._set_catchup("test")
open(api.PERMANENT_FAIL_MARKER, "w").close()
res = [api._maybe_resume_catchup(now=t0 + i * I) for i in range(3)]
check(not any(res), "Permanent-Fehler-Marker -> keine Fortsetzung")

# --- 4) Abbruch beendet den Modus ----------------------------------------------
reset()
api._set_catchup("test")
api.is_backup_running = lambda: True
ok, _ = api.abort_backup()
check(ok and not os.path.exists(api.CATCHUP_MARKER) and os.path.exists(api.ABORT_MARKER),
      "manueller Abbruch beendet den Etappen-Modus und setzt den Abbruch-Marker")
check(calls["keep"] == [False], "manueller Abbruch verwirft Snapshot und Fortsetzungsstand")

# --- 4b) Abbruch in der Pause (Codex-Befund PR #17) ---------------------------
reset()
api._set_catchup("test")
api.is_backup_running = lambda: False
paused_cleanups = []
_orig_c = api._cleanup_nas_run
api._cleanup_nas_run = lambda keep_resume=False: paused_cleanups.append(keep_resume)
ok, msg = api.abort_backup()
api._cleanup_nas_run = _orig_c
check(ok and not os.path.exists(api.CATCHUP_MARKER) and os.path.exists(api.ABORT_MARKER),
      "Abbruch in der Pause (kein Lauf aktiv) beendet den Etappen-Modus")
check(paused_cleanups == [False],
      "Abbruch in der Pause gibt behaltenen Snapshot + Fortsetzungsstand frei (Codex-Befund PR #18)")
probe["val"] = (0, False)
res = [api._maybe_resume_catchup(now=20000 + i * api.CATCHUP_IDLE_SECS) for i in range(3)]
check(not any(res), "nach Abbruch in der Pause keine automatische Fortsetzung")
reset()
api.is_backup_running = lambda: False
ok, _ = api.abort_backup()
check(not ok, "Abbruch ohne Lauf und ohne Etappen-Modus meldet 'Kein Backup läuft'")
src_api = open(os.path.join(HERE, "..", "offsite-backup", "api.py"), encoding="utf-8").read()
check('s["catchup_pending"]' in src_api and "s.catchup_pending ? 'inline-block'" in src_api,
      "Status-API liefert catchup_pending, Dashboard zeigt dann den Abbruch-Knopf")

# --- 4c) Absturz-Limit gilt auch im Etappen-Modus (Codex-Befund PR #17) --------
reset()
api._set_catchup("test")
api._resume["next_at"] = -1.0
probe["val"] = (0, False)
res = [api._maybe_resume_catchup(now=30000 + i * api.CATCHUP_IDLE_SECS) for i in range(3)]
check(not any(res), "aufgegebene Absturz-Wiederaufnahme (-1) -> keine Etappen-Fortsetzung")
reset()
api._set_catchup("test")
api._resume["next_at"] = 99999.0
res = [api._maybe_resume_catchup(now=30000 + i * api.CATCHUP_IDLE_SECS) for i in range(3)]
check(not any(res), "geplante Absturz-Wiederaufnahme hat Vorrang vor dem Etappen-Modus")
reset()
api._set_catchup("test")
api._resume["attempts"] = api.MAX_RESUME_ATTEMPTS
cleanups = []
orig_cleanup = api._cleanup_nas_run
api._cleanup_nas_run = lambda keep_resume=False: cleanups.append(keep_resume)
api._write_status = lambda st: None
api._nas_run_shows_permanent_failure = lambda: False
api._handle_stuck("crashed")
check(api._resume["next_at"] == -1.0 and not os.path.exists(api.CATCHUP_MARKER),
      "Absturz-Limit erreicht -> Etappen-Modus wird beendet")
check(cleanups == [False], "Absturz-Limit erreicht -> Snapshot und Fortsetzungsstand verwerfen")
reset()
cleanups.clear()
api._handle_stuck("crashed")
check(cleanups == [True] and api._resume["next_at"] > 0,
      "geplante Absturz-Wiederaufnahme behaelt Snapshot und Fortsetzungsstand")

# Aufraeum-Befehl selbst: behalten vs. verwerfen
sent = []
api._nas_ssh = lambda cmd, timeout=12: sent.append(cmd)
orig_cleanup(keep_resume=True)
orig_cleanup(keep_resume=False)
check("zfs destroy" not in sent[0] and api.REMOTE_RESUME_DIR not in sent[0] and "pkill" in sent[0],
      "keep_resume=True: Prozesse beenden, Snapshot und Stand bleiben")
check("zfs destroy" in sent[1] and f"rm -f {api.REMOTE_RESUME_DIR}/state" in sent[1],
      "keep_resume=False: Snapshots loeschen und Stand verwerfen")
api._nas_ssh = lambda *a, **k: None

# --- 5) Abschluss ---------------------------------------------------------------
class R:
    def __init__(self, out):
        self.stdout = out
        self.returncode = 0


def fake_ssh_for(ec):
    seq = [R(f"DIR;{ec}"), R("run.log Inhalt\n"), R("")]
    return lambda *a, **k: seq.pop(0) if seq else R("")


api._smoke_enabled = lambda: False

reset()
api._nas_ssh = fake_ssh_for("75")
api._finalize_from_nas()
check(os.path.exists(api.CATCHUP_MARKER) and "Pausiert" in calls["status"][-1][1],
      "rc=75 (BackupPC beim Start aktiv) setzt den Etappen-Modus")

reset()
api._set_catchup("test")
api._nas_ssh = fake_ssh_for("0")
api._finalize_from_nas()
check(not os.path.exists(api.CATCHUP_MARKER) and calls["status"][-1][0] == "success",
      "rc=0 (vollstaendiger Lauf) beendet den Etappen-Modus")

reset()
api._set_catchup("test")
api._nas_ssh = fake_ssh_for("1")
api._finalize_from_nas()
check(not os.path.exists(api.CATCHUP_MARKER) and "rc=1" in calls["status"][-1][1],
      "echter Fehler (rc=1) beendet den Etappen-Modus und wird normal gemeldet")

# --- 6) echte Shell-Abfrage mit nachgebildetem pgrep ----------------------------
stub = os.path.join(tmp, "bin")
os.makedirs(stub, exist_ok=True)
with open(os.path.join(stub, "pgrep"), "w") as f:
    f.write("#!/usr/bin/env bash\necho 3\n")
os.chmod(os.path.join(stub, "pgrep"), 0o755)
env = dict(os.environ, PATH=stub + ":" + os.environ["PATH"])
api._nas_ssh = lambda cmd, timeout=12: subprocess.run(["bash", "-s"], input=cmd, capture_output=True,
                                                      text=True, env=env)
api._backuppc_probe = orig_probe
check(api._backuppc_probe() == (3, False), "Shell-Abfrage liefert (3 Prozesse, Transfer offen)")

# --- 6b) geplanter Start setzt alte Marker zurueck (Codex-Befund 3 PR #17) -----
SH = os.path.join(HERE, "..", "offsite-backup", "scripts", "backup.sh")
sh_src = open(SH, encoding="utf-8").read()
blk = sh_src[sh_src.find("# >>> marker-reset"):sh_src.find("# <<< marker-reset")]
check(bool(blk) and sh_src.find("*__STARTED__*)") < sh_src.find("# >>> marker-reset"),
      "Marker-Reset steht im __STARTED__-Zweig von backup.sh")
m_ab = re.search(r'ABORT_MARKER_FILE="\$\{ABORT_MARKER_FILE:-([^}]*)\}"', sh_src)
m_pf = re.search(r'PERMANENT_FAIL_MARKER_FILE="\$\{PERMANENT_FAIL_MARKER_FILE:-([^}]*)\}"', sh_src)
import importlib  # noqa: E402
api_fresh = importlib.reload(api)
check(m_ab and m_pf and m_ab.group(1) == api_fresh.ABORT_MARKER and m_pf.group(1) == api_fresh.PERMANENT_FAIL_MARKER,
      "Marker-Pfade in backup.sh und api.py identisch")
api = api_fresh


def run_reset(via_api):
    d = tempfile.mkdtemp(dir=tmp)
    ab, pf = os.path.join(d, "ab"), os.path.join(d, "pf")
    open(ab, "w").close()
    open(pf, "w").close()
    env = dict(os.environ, ABORT_MARKER_FILE=ab, PERMANENT_FAIL_MARKER_FILE=pf)
    if via_api:
        env["OFFSITE_START_VIA_API"] = "1"
    else:
        env.pop("OFFSITE_START_VIA_API", None)
    script = 'ABORT_MARKER_FILE="${ABORT_MARKER_FILE}"; PERMANENT_FAIL_MARKER_FILE="${PERMANENT_FAIL_MARKER_FILE}"\n' + blk
    subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True)
    return os.path.exists(ab), os.path.exists(pf)


check(run_reset(via_api=False) == (False, False), "geplanter Start (cron) entfernt Abbruch- und Permanent-Marker")
check(run_reset(via_api=True) == (True, True), "Start ueber die API (Auto/Etappe) laesst die Marker stehen")
check('"OFFSITE_START_VIA_API": "1"' in open(os.path.join(HERE, "..", "offsite-backup", "api.py"), encoding="utf-8").read(),
      "api.py kennzeichnet seine Starts mit OFFSITE_START_VIA_API=1")

# --- 7) Quellcode-Guards ----------------------------------------------------------
src = open(NAS, encoding="utf-8").read()
m = re.search(r"^BACKUPPC_BUSY_RE='([^']*)'$", src, re.M)
check(m is not None and m.group(1) == api.BACKUPPC_BUSY_RE,
      "BACKUPPC_BUSY_RE in api.py und backup_nas.sh identisch")
loop_end = src.find("\ndone\n", src.find("for ((i=0; i<NUM_SRC; i++)); do"))
marker = src.find('/transfer_done"')
snap_call = src.find("\nif ! create_storagebox_snapshot; then")
check(0 < loop_end < marker < snap_call,
      "transfer_done-Marker nach der Quellen-Schleife und vor dem Storage-Box-Snapshot")

if fails:
    print(f"{len(fails)} Fehler")
    sys.exit(1)
print("Alle Faelle gruen")
