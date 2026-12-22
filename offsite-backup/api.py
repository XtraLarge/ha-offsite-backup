#!/usr/bin/env python3
"""HTTP-API und Web-Dashboard für das HA Offsite Backup Add-on."""
import json
import re
from collections import deque
import logging
import os
import shlex
import subprocess
import threading
import time
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, HTTPServer
from socketserver import ThreadingMixIn
import ssl
import urllib.parse
import urllib.request

import restore as offsite_restore
import pbs_env

PORT = 8099
INGRESS_PATH = os.environ.get("INGRESS_PATH", "")
OPTIONS_FILE = "/data/options.json"
LOG_FILE = "/data/logs/backup.log"
RUNS_DIR = "/data/logs/runs"
RUNS_KEEP = 20
STATUS_FILE = "/data/logs/status.json"
BACKUP_LOCK = "/tmp/backup-running"
SECRETS_DIR = "/data/secrets"
NAS_KEY     = SECRETS_DIR + "/id_ed25519_storage"
OFFSITE_KEY = SECRETS_DIR + "/id_ed25519_offsite"
SCREEN_NAME = "offsite-backup"
REMOTE_RUNDIR = "/dev/shm/offsite-backup"
# Fortsetzungsstand auf der NAS (persistent, muss zu RESUME_DIR in backup_nas.sh passen).
REMOTE_RESUME_DIR = "/var/lib/offsite-backup"
ABORT_MARKER = "/data/aborted-by-user"   # manueller Abbruch → kein Auto-Resume
# Etappen-Modus: Offsite-Lauf nur, solange BackupPC ruhig ist (dynamisch, keine
# festen Uhrzeiten). Persistenter Marker = "Lauf noch nicht vollständig, wird
# fortgesetzt, sobald BackupPC ruhig ist" – überlebt Container-Neustarts.
CATCHUP_MARKER = "/data/catchup-pending"
# Muss identisch zu BACKUPPC_BUSY_RE in scripts/backup_nas.sh sein (Test prüft das).
BACKUPPC_BUSY_RE = r'BackupPC_(dump|nightly|refCountUpdate|restore|archive)([[:space:]]|$)|rsync_bpc([[:space:]]|$)'
CATCHUP_IDLE_SECS = 1800    # BackupPC so lange ununterbrochen ruhig, bevor eine Etappe startet
BUSY_CHECK_SECS = 60        # Prüfabstand (während des Laufs und beim Warten)
PAUSE_CONFIRM_CHECKS = 2    # BackupPC muss bei so vielen Prüfungen in Folge aktiv sein
PERMANENT_FAIL_MARKER = "/data/permanent-fail"  # persistenter Stopp fuer Auto-Resume bei permanentem Fehlerbild (z.B. Offsite-Quota voll) – ueberlebt Container-Neustart/OOM
PERMANENT_FAIL_MARKERS_TXT = ("disk quota exceeded", "quota exceeded", "no space left on device")
RESTORE_BUSY_RC = "76"   # backup_nas.sh: Rueckholung aktiv/unvollstaendig, Lauf nicht gestartet
BACKUPPC_BUSY_RC = "75"  # backup_nas.sh: BackupPC aktiv, Lauf nicht gestartet (BackupPC-Sperre)
BACKUP_STARTED_MARKER = "/data/backup-started-at"  # ISO-Startzeit des AKTUELLEN Laufs (persistent, ueberlebt Neustart); Quelle fuer MQTT/status backup_started_at (#1627/#840)
# Watchdog / Auto-Resume
STALL_SECS = 1800           # run.log seit >30 min ohne Aktivität → hängend
RESUME_BACKOFF_SECS = 1800  # Wartezeit vor automatischer Wiederaufnahme (30 min)
MAX_RESUME_ATTEMPTS = 3     # danach aufgeben (kein Endlos-Resume)
# Recovery-Smoke-Test (Wissen #751): nach jedem erfolgreichen Transfer prueft die
# Recovery-Umgebung die Offsite-Kopie (Hosts + Zeiten + Mini-Restore). Nur bei
# 3/3 gruen gilt die Sicherung als success.
SMOKE_POLL_TIMEOUT = 900    # max. Wartezeit auf ein Smoke-Ergebnis (s)
SMOKE_POLL_INTERVAL = 5     # Poll-Intervall gegen den Recovery-HTTP-Status (s)

logging.basicConfig(level=logging.INFO, format="%(levelname)s %(name)s: %(message)s")
log = logging.getLogger("offsite-backup")


def _find_recovery_slug():
    token = os.environ.get("SUPERVISOR_TOKEN", "").strip()
    if not token:
        return "local_backuppc_recovery"
    try:
        req = urllib.request.Request(
            "http://supervisor/addons",
            headers={"Authorization": f"Bearer {token}"},
        )
        with urllib.request.urlopen(req, timeout=10) as resp:
            data = json.loads(resp.read())
        for addon in data.get("data", {}).get("addons", []):
            slug = addon.get("slug", "")
            if "backuppc_recovery" in slug:
                log.info("Recovery-Slug gefunden: %s", slug)
                return slug
    except Exception as e:
        log.warning("Recovery-Slug-Erkennung fehlgeschlagen: %s", e)
    return "local_backuppc_recovery"


RECOVERY_ADDON_SLUG = "3e98a749_backuppc_recovery"


def _update_recovery_slug():
    global RECOVERY_ADDON_SLUG
    slug = _find_recovery_slug()
    if slug != RECOVERY_ADDON_SLUG:
        log.info("Recovery-Slug aktualisiert: %s → %s", RECOVERY_ADDON_SLUG, slug)
        RECOVERY_ADDON_SLUG = slug


threading.Thread(target=_update_recovery_slug, daemon=True).start()

_mqtt_client = None


def read_options():
    try:
        with open(OPTIONS_FILE) as f:
            return json.load(f)
    except Exception:
        return {}


def read_log(lines=100):
    try:
        with open(LOG_FILE) as f:
            # bounded tail: haelt nur die letzten `lines` Zeilen im RAM,
            # egal wie gross die Datei ist (verhinderte Host-OOM bei Riesen-Log)
            return list(deque(f, maxlen=lines))
    except Exception:
        return []


def _latest_run_file():
    """Neuestes archiviertes Run-Log in RUNS_DIR (oder None)."""
    try:
        files = sorted(
            n for n in os.listdir(RUNS_DIR)
            if n.startswith("backup-") and n.endswith(".log")
        )
        return os.path.join(RUNS_DIR, files[-1]) if files else None
    except Exception:
        return None


def read_finished_log(lines=100):
    """Idle-Ansicht: das vollständige, archivierte run.log des letzten Laufs
    bevorzugen (auch wenn der Live-Spiegel backup.log durch einen Container-
    Neustart abgeschnitten wurde). Fällt auf backup.log zurück."""
    path = _latest_run_file()
    if path:
        try:
            with open(path) as f:
                return list(deque(f, maxlen=lines))
        except Exception:
            pass
    return read_log(lines)


_log_cache = {"ts": 0.0, "lines": None}


def get_log_lines(lines=100):
    """Während eines Laufs das run.log direkt von der NAS holen (damit das
    Dashboard auch dann aktuell ist, wenn die Tail-Pipe des Launchers durch ein
    Netzwerk-/Container-Problem abgerissen ist). Sonst die lokale Logdatei."""
    if not is_backup_running():
        return read_finished_log(lines)
    now = time.time()
    if now - _log_cache["ts"] < 8 and _log_cache["lines"] is not None:
        return _log_cache["lines"]
    r = _nas_ssh(f"tail -n {int(lines)} '{REMOTE_RUNDIR}/run.log' 2>/dev/null", timeout=12)
    if r is not None and r.returncode == 0 and r.stdout:
        result = [ln + "\n" for ln in r.stdout.splitlines()]
    else:
        result = read_log(lines)
    _log_cache.update(ts=now, lines=result)
    return result


def read_status():
    try:
        with open(STATUS_FILE) as f:
            return json.load(f)
    except Exception:
        return {"status": "unbekannt", "last_run": None}


def _nas_ssh(remote_cmd, timeout=12):
    """Führt einen Befehl auf der NAS aus. Der Storage-Key ist in
    authorized_keys auf `command="bash -s"` festgenagelt (forced command) –
    Argument-Befehle würden ignoriert. Daher wird der Befehl über STDIN an das
    erzwungene `bash -s` gepipt. Gibt CompletedProcess oder None zurück."""
    opts = read_options()
    host = opts.get("zfs_storage_host", "")
    user = opts.get("zfs_storage_user", "root") or "root"
    if not host or not os.path.exists(NAS_KEY):
        return None
    cmd = [
        "ssh", "-o", "StrictHostKeyChecking=no", "-o", "BatchMode=yes",
        "-o", f"ConnectTimeout={timeout}",
        "-i", NAS_KEY, f"{user}@{host}",
    ]
    try:
        return subprocess.run(cmd, input=remote_cmd, capture_output=True,
                              text=True, timeout=timeout + 8)
    except Exception:
        return None


# Robuste Lauf-Erkennung: NICHT „screen existiert" (ein toter/idle screen ohne
# RunDir las sich früher für immer als „läuft"), sondern eine NAS-Zustandssonde
# aus screen + Prozess + RunDir + exit_code + run.log-Alter.
_STATE_SNIPPET = f"""s=0; p=0; d=0
screen -ls 2>/dev/null | grep -q {SCREEN_NAME} && s=1
pgrep -f '{REMOTE_RUNDIR}/backup_nas.sh' >/dev/null 2>&1 && p=1
[ -d "{REMOTE_RUNDIR}" ] && d=1
ec=$(cat "{REMOTE_RUNDIR}/exit_code" 2>/dev/null)
age=-1
[ -f "{REMOTE_RUNDIR}/run.log" ] && age=$(( $(date +%s) - $(stat -c %Y "{REMOTE_RUNDIR}/run.log") ))
printf 'screen=%s proc=%s rundir=%s exit=%s age=%s\\n' "$s" "$p" "$d" "$ec" "$age"
"""

_state_cache = {"ts": 0.0, "val": None}


def _classify_state(st):
    if st["exit"] is not None:
        return "finished"               # exit_code geschrieben → finalisieren
    if st["screen"] or st["proc"]:
        if st["rundir"] and 0 <= st["age"] <= STALL_SECS:
            return "running"            # echte, frische Aktivität
        if st["rundir"]:
            return "stalled"            # RunDir da, run.log stale → echter Hänger
        # RunDir bereits weg (Lauf finalisiert), aber screen/proc noch nicht
        # gereapt = Post-Finalize-Zombie. KEIN Hänger → idle, damit kein
        # unnötiger Auto-Resume eines bereits erfolgreichen Laufs ausgelöst wird.
        return "idle"
    if st["rundir"]:
        return "crashed"                # Prozess tot, RunDir ohne exit_code zurück
    return "idle"


# --- backup_started_at (Startzeitpunkt des laufenden NAS-Laufs) --------------
# Der geplante Lauf wird NAS-seitig gestartet (kein Addon-Scheduler ruft
# _run_backup), daher darf backup_started_at NICHT am _run_backup-Lebenszyklus
# haengen. Ein persistenter Marker wird gesetzt, sobald der NAS-Lauf als laufend
# erkannt wird, und geloescht, sobald er idle/crashed ist. So ist
# backup_started_at fuer die GESAMTE Laufdauer und ueber ALLE Startpfade
# (geplant/manuell/Auto-Resume) hinweg verfuegbar -> Basis fuer die korrekte
# Icinga-Stall-Age-Berechnung (#1627/#840).
_RUNNING_CLASSES = ("running", "stalled", "finished")


def _set_backup_started_marker():
    if os.path.exists(BACKUP_STARTED_MARKER):
        return
    try:
        with open(BACKUP_STARTED_MARKER, "w") as f:
            f.write(datetime.now(timezone.utc).isoformat())
    except OSError:
        pass


def _clear_backup_started_marker():
    try:
        os.unlink(BACKUP_STARTED_MARKER)
    except OSError:
        pass


def _sync_backup_started_marker(cls):
    if cls in _RUNNING_CLASSES:
        _set_backup_started_marker()
    elif cls in ("idle", "crashed"):
        _clear_backup_started_marker()
    # "unknown" (NAS-SSH-Aussetzer): Marker unveraendert lassen, damit ein
    # transienter Sondenfehler den echten Startzeitpunkt nicht verwirft.


def get_backup_started_at():
    """ISO-Startzeit des aktuell laufenden Laufs oder None (idle)."""
    try:
        with open(BACKUP_STARTED_MARKER) as f:
            return f.read().strip() or None
    except OSError:
        return None


def _nas_backup_state(force=False):
    """Eine kurz gecachte SSH-Sonde des NAS-Laufs, klassifiziert als
    idle | running | stalled | crashed | finished | unknown."""
    now = time.time()
    if not force and _state_cache["val"] is not None and now - _state_cache["ts"] < 8:
        return _state_cache["val"]
    r = _nas_ssh(_STATE_SNIPPET)
    if r is None or r.returncode != 0 or not (r.stdout or "").strip():
        # NAS nicht erreichbar → Lock-Datei als grobe (konservative) Rückfallebene.
        cls = "running" if os.path.exists(BACKUP_LOCK) else "unknown"
        st = {"class": cls, "screen": False, "proc": False, "rundir": False,
              "exit": None, "age": -1, "reachable": False}
        _sync_backup_started_marker(cls)
        _state_cache.update(ts=now, val=st)
        return st
    kv = dict(tok.split("=", 1) for tok in r.stdout.strip().splitlines()[-1].split())
    st = {
        "screen": kv.get("screen") == "1",
        "proc": kv.get("proc") == "1",
        "rundir": kv.get("rundir") == "1",
        "exit": (kv.get("exit") or "").strip() or None,
        "age": int(kv.get("age", "-1") or -1),
        "reachable": True,
    }
    st["class"] = _classify_state(st)
    _sync_backup_started_marker(st["class"])
    _state_cache.update(ts=now, val=st)
    return st


def is_backup_running():
    """True, solange der Slot belegt ist (läuft/hängt/wird-abgeschlossen) — damit
    kein zweiter Lauf darüberstartet. crashed/idle/unknown gelten als frei."""
    return _nas_backup_state()["class"] in ("running", "stalled", "finished")


def _supervisor_request(method, path, body=None):
    token = os.environ.get("SUPERVISOR_TOKEN", "").strip()
    if not token:
        raise RuntimeError("SUPERVISOR_TOKEN nicht verfügbar")
    data = json.dumps(body).encode() if body else None
    req = urllib.request.Request(
        f"http://supervisor{path}",
        data=data,
        method=method,
        headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=15) as resp:
        return json.loads(resp.read())


def is_recovery_running():
    try:
        data = _supervisor_request("GET", f"/addons/{RECOVERY_ADDON_SLUG}/info")
        return data.get("data", {}).get("state") == "started"
    except Exception:
        return False


def get_recovery_datastand():
    url = f"http://{RECOVERY_ADDON_SLUG.replace('_', '-')}.local.hass.io:9080/"
    try:
        with urllib.request.urlopen(url, timeout=3) as r:
            return json.loads(r.read()).get("datastand", "")
    except Exception:
        return ""


def get_next_run():
    opts = read_options()
    schedule = opts.get("backup_schedule", "")
    if not schedule:
        return None
    try:
        from croniter import croniter
        now = datetime.now().astimezone()
        it = croniter(schedule, now)
        nxt = it.get_next(datetime).astimezone()
        return nxt.isoformat()
    except Exception:
        return None


# Berechnet den Fortschritt serverseitig auf der NAS aus dem laufenden run.log
# und gibt eine kompakte, pipe-getrennte Zeile zurück:
#   src|pool_total|pool_done|pool_complete|snap_pct|finished
# Die Pool-Zählung erfolgt ab der letzten "Shards zu …"-Kopfzeile, damit ein
# 100-Zeilen-Tail-Fenster (das bei vielen Shards überläuft) nicht nötig ist.
_PROGRESS_SNIPPET = f"""f="{REMOTE_RUNDIR}/run.log"
[ -f "$f" ] || {{ echo "|||||"; exit 0; }}
src=$(grep -oE 'Quelle [0-9]+/[0-9]+: [^ ]+' "$f" | tail -1 | sed 's/^Quelle //')
fin=$(grep -c ': Fertig\\.' "$f")
snap=$(grep -oE 'Snapshot-Status: [a-z]+ \\([0-9]+%\\)' "$f" | tail -1 | grep -oE '[0-9]+' | tail -1)
hdr=$(grep -n 'Shards zu ' "$f" | tail -1 | cut -d: -f1)
ptotal=""; pdone=""; pcomplete=0
if [ -n "$hdr" ]; then
  ptotal=$(sed -n "${{hdr}}p" "$f" | grep -oE '[0-9]+ Shards zu ' | grep -oE '[0-9]+' | head -1)
  pdone=$(tail -n +"$hdr" "$f" | grep -c 'Shard fertig:')
  tail -n +"$hdr" "$f" | grep -q 'Shards erfolgreich' && pcomplete=1
fi
printf '%s|%s|%s|%s|%s|%s\\n' "$src" "$ptotal" "$pdone" "$pcomplete" "$snap" "$fin"
"""

_progress_cache = {"ts": 0.0, "val": "Bereit"}


def get_progress():
    cls = _nas_backup_state()["class"]
    if cls in ("idle", "unknown"):
        if _catchup_pending() and _catchup_enabled():
            d = _read_catchup()
            if _catchup["idle_since"]:
                mins = max(0, int((_catchup["idle_since"] + CATCHUP_IDLE_SECS - time.time()) / 60))
                return f"Pausiert (Etappe {d.get('stages', 1)}) – BackupPC ruhig, Fortsetzung in ~{mins} min"
            return f"Pausiert (Etappe {d.get('stages', 1)}) – wartet, bis BackupPC ruhig ist"
        return "Bereit"
    if cls == "finished":
        return "Wird abgeschlossen"
    if cls in ("stalled", "crashed"):
        if os.path.exists(ABORT_MARKER):
            return "Abgebrochen"
        if _resume["next_at"] < 0:
            return f"Hängt – nach {MAX_RESUME_ATTEMPTS} Versuchen aufgegeben (bitte prüfen)"
        if _resume["next_at"] > 0:
            mins = max(0, int((_resume["next_at"] - time.time()) / 60))
            return (f"Hängt – Wiederaufnahme in ~{mins} min "
                    f"(Versuch {_resume['attempts'] + 1}/{MAX_RESUME_ATTEMPTS})")
        return "Hänger erkannt – wird aufgeräumt"
    # cls == "running"
    now = time.time()
    if now - _progress_cache["ts"] < 8:
        return _progress_cache["val"]
    val = _compute_progress()
    _progress_cache.update(ts=now, val=val)
    return val


def _compute_progress():
    r = _nas_ssh(_PROGRESS_SNIPPET, timeout=12)
    if r is None or r.returncode != 0 or not r.stdout.strip():
        return "Läuft"
    parts = r.stdout.strip().splitlines()[-1].split("|")
    if len(parts) != 6:
        return "Läuft"
    src, ptotal, pdone, pcomplete, snap, fin = parts
    if fin and fin != "0":
        return "Fertig"
    if snap:
        return f"Offsite-Snapshot {snap}%"
    if not src:
        return "Vorbereitung"
    num, _, dest = src.partition(": ")
    label = f"Quelle {num} · {dest}" if dest else f"Quelle {num}"
    if ptotal and pcomplete != "1":
        try:
            t, d = int(ptotal), int(pdone or 0)
            pct = round(d / t * 100) if t else 0
            label += f" · Pool {d}/{t} ({pct}%)"
        except ValueError:
            pass
    return label


_backup_proc = None
# Auto-Resume-Zustand: attempts = bisherige Wiederaufnahmen,
# next_at = Unix-Zeit der nächsten Wiederaufnahme (0 = keine geplant, <0 = aufgegeben).
_resume = {"attempts": 0, "next_at": 0.0}


def _clear_abort_marker():
    try:
        os.unlink(ABORT_MARKER)
    except OSError:
        pass


def _cleanup_nas_run(keep_resume=False):
    """Beendet screen + verwaiste Offsite-Prozesse, gibt den Snapshot-Mount frei
    und räumt das RunDir. Gemeinsam genutzt von Abbruch, Pause und Crash-Recovery.
    keep_resume=True (Pause, geplante Wiederaufnahme): pre_rsync-Snapshot und
    Fortsetzungsstand bleiben, die nächste Etappe arbeitet darauf weiter.
    keep_resume=False (Abbruch, Aufgeben): Snapshots löschen (entkoppelt – zfs
    destroy kann blockieren) und Fortsetzungsstand verwerfen."""
    cmd = (
        f"screen -S {SCREEN_NAME} -X quit 2>/dev/null; "
        f"pkill -f '{REMOTE_RUNDIR}/backup_nas.sh' 2>/dev/null; "
        f"pkill -f '{REMOTE_RUNDIR}/nas_bootstrap.sh' 2>/dev/null; "
        r"pkill -f 'ctl-rsync-offline|\.zfs/snapshot/pre_rsync' 2>/dev/null; "
        # ssh-agent des Laufs (Key im RAM) gezielt beenden, falls der Bootstrap
        # ihn nicht mehr selbst beenden konnte (Befund 2026-12-21: Waise nach Abbruch).
        f"a=$(cat {REMOTE_RUNDIR}/agent.pid 2>/dev/null); "
        "case \"$a\" in ''|*[!0-9]*) ;; *) [ \"$(ps -o comm= -p \"$a\" 2>/dev/null)\" = ssh-agent ] "
        "&& kill \"$a\" 2>/dev/null ;; esac; "
    )
    if not keep_resume:
        cmd += (
            "for s in $(zfs list -t snapshot -H -o name 2>/dev/null | grep '@pre_rsync_'); do "
            "nohup zfs destroy \"$s\" >/dev/null 2>&1 & done; "
            f"rm -f {REMOTE_RESUME_DIR}/state {REMOTE_RESUME_DIR}/done; "
        )
    cmd += f"rm -rf {REMOTE_RUNDIR}; true"
    _nas_ssh(cmd, timeout=30)
    _state_cache["ts"] = 0.0


def trigger_backup(_auto=False):
    if _nas_backup_state(force=True)["class"] in ("running", "stalled", "finished"):
        return False, "Backup läuft bereits"
    why = offsite_restore.blocks_backup()
    if why:
        log.warning("Offsite-Backup nicht gestartet: %s", why)
        return False, f"Backup nicht gestartet: {why}"
    if not _auto:
        # Manueller/geplanter Start = frische Absicht: Abbruch-Marker löschen,
        # Resume-Zähler zurücksetzen.
        _clear_abort_marker()
        _clear_permanent_failure()
        _resume["attempts"] = 0
        _resume["next_at"] = 0.0
    threading.Thread(target=_run_backup, daemon=True).start()
    return True, ("Backup wiederaufgenommen" if _auto else "Backup gestartet")


def abort_backup():
    if not is_backup_running():
        if _catchup_pending():
            # Pause im Etappen-Modus: kein Lauf aktiv, aber eine automatische
            # Fortsetzung steht aus → diese beenden (wie ein Abbruch).
            try:
                with open(ABORT_MARKER, "w") as f:
                    f.write(datetime.now(timezone.utc).isoformat())
            except OSError:
                pass
            _clear_catchup()
            # Behaltenen Snapshot + Fortsetzungsstand freigeben (sonst hielte der
            # Snapshot gelöschte BackupPC-Daten fest, und ein späterer manueller
            # Start würde den abgebrochenen Stand fortsetzen).
            _cleanup_nas_run(keep_resume=False)
            _write_final_status("failed", reason="Etappen-Modus manuell beendet – Offsite-Lauf unvollständig")
            log.info("Etappen-Modus manuell beendet (keine automatische Fortsetzung)")
            return True, "Etappen-Modus beendet – keine automatische Fortsetzung"
        return False, "Kein Backup läuft"
    # Marker setzen: ein MANUELLER Abbruch darf nicht automatisch wiederaufgenommen
    # werden (im Gegensatz zu einem Crash/Hänger).
    try:
        with open(ABORT_MARKER, "w") as f:
            f.write(datetime.now(timezone.utc).isoformat())
    except OSError:
        pass
    _resume["attempts"] = 0
    _resume["next_at"] = 0.0
    _clear_catchup()   # manueller Abbruch beendet auch den Etappen-Modus
    # NAS-Lauf + lokalen Launcher/Tail beenden (das Backup lief auf der NAS).
    _stop_nas_run()
    log.info("Backup manuell abgebrochen (kein Auto-Resume, kein Etappen-Modus)")
    return True, "Backup abgebrochen"


def _run_backup():
    global _backup_proc
    open(BACKUP_LOCK, "w").close()
    # Sofort-Feedback bei manuellem Start; der NAS-State-Sync haelt den Marker
    # danach ueber die gesamte (laenger als backup.sh laufende) NAS-Laufdauer.
    _set_backup_started_marker()
    try:
        # Kennzeichnet Starts ueber die API (manuell, Auto-Resume, Etappen-
        # Fortsetzung): backup.sh setzt die Marker dann NICHT zurueck – das
        # macht nur ein geplanter Start per cron.
        _backup_proc = subprocess.Popen(["/scripts/backup.sh"],
                                        env={**os.environ, "OFFSITE_START_VIA_API": "1"})
        _backup_proc.wait()
    finally:
        _backup_proc = None
        try:
            os.unlink(BACKUP_LOCK)
        except OSError:
            pass
    if _mqtt_client:
        _mqtt_client.publish_state()


def _archive_run_log(status, ec, log_text):
    """Schreibt das vollständige NAS-run.log nach Abschluss persistent nach
    RUNS_DIR und rotiert auf die letzten RUNS_KEEP Läufe. So bleibt jeder Lauf
    auf hassio nachvollziehbar – auch wenn der Live-Spiegel backup.log durch
    einen Container-Neustart abgeschnitten wurde."""
    try:
        os.makedirs(RUNS_DIR, exist_ok=True)
        ts = datetime.now().astimezone()
        header = (
            f"# Offsite Backup – abgeschlossener Lauf\n"
            f"# status: {status} (rc={ec or '?'})\n"
            f"# finalisiert: {ts.isoformat()}\n"
            f"{'#' * 60}\n"
        )
        with open(os.path.join(RUNS_DIR, ts.strftime("backup-%Y%m%d_%H%M%S.log")), "w") as f:
            f.write(header)
            f.write(log_text if log_text else "(kein Log von der NAS erhalten)\n")
        files = sorted(
            os.path.join(RUNS_DIR, n) for n in os.listdir(RUNS_DIR)
            if n.startswith("backup-") and n.endswith(".log")
        )
        for old in files[:-RUNS_KEEP]:
            try:
                os.unlink(old)
            except OSError:
                pass
    except Exception as e:
        log.warning("Run-Log-Archiv fehlgeschlagen: %s", e)


def _finalize_from_nas():
    """Alleiniger Abschluss-Besitzer eines NAS-Laufs (läuft im langlebigen
    api.py-Prozess, überlebt also einen Container-Neustart, der den Launcher
    backup.sh killt). Holt das vollständige run.log VOR dem Aufräumen vom
    tmpfs-RunDir, archiviert es persistent, schreibt status.json und löscht
    dann erst das RunDir.
    Rückgabe: True wenn finalisiert oder nichts zu tun; False wenn die NAS
    nicht erreichbar war → der Watcher versucht es erneut (Log nicht verlieren)."""
    r = _nas_ssh(
        f"if [ -d {REMOTE_RUNDIR} ]; then printf 'DIR;'; "
        f"cat {REMOTE_RUNDIR}/exit_code 2>/dev/null; fi"
    )
    if r is None:
        return False  # NAS nicht erreichbar → später erneut versuchen
    if "DIR;" not in (r.stdout or ""):
        return True  # RunDir weg → bereits finalisiert
    ec = "".join(c for c in (r.stdout or "").split("DIR;", 1)[1] if c.isdigit())
    # Vollständiges Log holen, BEVOR das tmpfs-RunDir gelöscht wird.
    log_r = _nas_ssh(f"cat '{REMOTE_RUNDIR}/run.log' 2>/dev/null", timeout=30)
    if log_r is None:
        return False  # Log nicht erreicht → RunDir NICHT löschen, erneut versuchen
    log_text = log_r.stdout
    # RunDir entfernen UND die jetzt beendete screen-Session abräumen, damit eine
    # als „Dead" zurückbleibende Session weder als Post-Finalize-Stall
    # fehlklassifiziert wird noch den nächsten Lauf-Launcher („ALREADY_RUNNING")
    # blockiert. Der Lauf auf der NAS ist beendet – unabhängig vom Smoke.
    _nas_ssh(f"rm -rf {REMOTE_RUNDIR}; "
             f"screen -S {SCREEN_NAME} -X quit 2>/dev/null; "
             f"screen -wipe 2>/dev/null; true")

    # Transfer fehlgeschlagen → sofort failed, kein Smoke nötig.
    if ec != "0":
        _archive_run_log("failed", ec, log_text)
        if _log_is_permanent_failure(log_text):
            _clear_catchup()
            _mark_permanent_failure(f"Permanenter Offsite-Fehler (rc={ec}, z.B. Storagebox-Quota voll)")
            _write_final_status("failed", reason=f"Permanenter Fehler (Offsite-Quota o.ä., rc={ec}) – Auto-Resume gestoppt, manueller Eingriff nötig")
            log.error("Backup permanent fehlgeschlagen (rc=%s, Quota o.ä.) – Auto-Resume dauerhaft gestoppt (Marker gesetzt)", ec or "?")
        elif ec == RESTORE_BUSY_RC:
            if _catchup_enabled():
                _set_catchup("Rückholung aktiv oder unvollständig")
                _write_final_status("paused", reason=_catchup_reason())
            else:
                _write_final_status("failed", reason="Nicht gestartet: eine Rückholung läuft oder ist unvollständig")
            log.warning("Offsite-Lauf nicht gestartet: Rückholung aktiv/unvollständig (rc=%s)", ec)
        elif ec == BACKUPPC_BUSY_RC:
            if _catchup_enabled():
                _set_catchup("BackupPC beim Start aktiv")
                _write_final_status("paused", reason=_catchup_reason())
            else:
                _write_final_status("failed", reason="Nicht gestartet: BackupPC aktiv (Sicherung/Nightly) – kein Offsite-Lauf parallel zu BackupPC")
            log.warning("Offsite-Lauf nicht gestartet: BackupPC aktiv (rc=%s) – status.json=failed", ec)
        else:
            _clear_catchup()   # echter Fehler: Etappen-Modus beenden, normal melden
            _write_final_status("failed", reason=f"Offsite-Transfer fehlgeschlagen (rc={ec})")
            log.info("Backup auf NAS fehlgeschlagen (rc=%s) – status.json=failed", ec or "?")
        return True

    # Lauf vollständig → Etappen-Modus erledigt.
    _clear_catchup()

    # Transfer ok. Der Erfolgsstatus wird NICHT mehr allein aus rc=0 abgeleitet,
    # sondern durch den Recovery-Smoke-Test bestimmt (Wissen #751): success NUR,
    # wenn die Recovery-Umgebung die Offsite-Kopie verifiziert (Hosts + Zeiten +
    # Mini-Restore). Der Smoke läuft in einem eigenen Thread, damit der Watcher
    # antwortbereit bleibt; bis dahin steht der Status auf „verifying".
    if not _smoke_enabled():
        _archive_run_log("success", ec, log_text)
        _write_final_status("success")
        log.info("Backup auf NAS abgeschlossen (rc=0) – Smoke deaktiviert, status.json=success")
        return True

    _write_final_status("verifying", reason="Recovery-Smoke-Test läuft")
    log.info("Offsite-Transfer ok (rc=0) – starte Recovery-Smoke-Test zur Verifikation")
    threading.Thread(target=_smoke_and_finalize, args=(ec, log_text),
                     daemon=True).start()
    return True


def _write_status(status):
    try:
        with open(STATUS_FILE, "w") as f:
            json.dump({"status": status,
                       "last_run": datetime.now().astimezone().isoformat()}, f)
    except OSError:
        pass
    if _mqtt_client:
        try:
            _mqtt_client.publish_state()
        except Exception:
            pass


def _log_is_permanent_failure(text):
    """True, wenn ein Lauf-Log ein PERMANENTES Fehlerbild zeigt (z.B. Offsite-
    Storagebox-Quota voll). Solche Fehler wiederholen sich identisch – ein
    Auto-Resume wuerde nur getaktete Volllast-Laeufe (bis zum Host-OOM) erzeugen."""
    low = (text or "").lower()
    return any(m in low for m in PERMANENT_FAIL_MARKERS_TXT)


def _mark_permanent_failure(reason):
    """Persistenter Stopp-Marker (ueberlebt Container-Neustart/OOM, im Gegensatz
    zum In-Memory-_resume-Zaehler, der bei jedem OOM-Neustart auf 0 zuruecksetzt
    und so den 3-Versuche-Deckel unwirksam machte)."""
    try:
        with open(PERMANENT_FAIL_MARKER, "w") as f:
            f.write(f"{datetime.now().astimezone().isoformat()} {reason}")
    except OSError:
        pass


def _clear_permanent_failure():
    try:
        os.remove(PERMANENT_FAIL_MARKER)
    except OSError:
        pass


def _nas_run_shows_permanent_failure():
    """Prueft das aktuelle NAS-run.log (Tail) auf ein permanentes Fehlerbild."""
    try:
        r = _nas_ssh(f"tail -c 65536 '{REMOTE_RUNDIR}/run.log' 2>/dev/null", timeout=15)
        txt = r.stdout if (r is not None and r.returncode == 0) else ""
        return _log_is_permanent_failure(txt)
    except Exception:
        return False


def _auto_resume_enabled():
    return bool(read_options().get("auto_resume_backup", True))


def _handle_stuck(cls):
    """Hänger/Crash: aufräumen und – sofern kein manueller Abbruch und Auto-Resume
    aktiv – nach Backoff automatisch wiederaufnehmen (begrenzt auf MAX-Versuche)."""
    if os.path.exists(ABORT_MARKER):
        return  # manueller Abbruch → niemals automatisch wiederaufnehmen
    now = time.time()
    if os.path.exists(PERMANENT_FAIL_MARKER):
        # permanentes Fehlerbild bereits erkannt (persistenter Marker, ueberlebt
        # OOM-Neustart) → NIE Auto-Resume, nur einmal sauber als failed melden.
        if _resume["next_at"] != -1.0:
            log.error("Offsite-Backup hängt (%s) – permanenter Fehler-Marker aktiv, kein Auto-Resume", cls)
            _cleanup_nas_run()
            _write_final_status("failed", reason="Permanenter Fehler (Offsite-Quota o.ä.) – Auto-Resume gestoppt, manueller Eingriff nötig")
            _resume["next_at"] = -1.0
        return
    if not _auto_resume_enabled():
        if _resume["next_at"] == 0.0:
            log.warning("Offsite-Backup hängt (%s) – Auto-Resume deaktiviert, nur aufräumen", cls)
            _cleanup_nas_run()
            _write_status("failed")
            _resume["next_at"] = -1.0
        return
    if _resume["next_at"] == 0.0:
        # Permanentes Fehlerbild (z.B. Offsite-Quota voll) VOR dem Cleanup am
        # NAS-run.log erkennen – ein Auto-Resume waere sinnlos und OOM-treibend.
        if _nas_run_shows_permanent_failure():
            log.error("Offsite-Backup hängt (%s) – PERMANENTES Fehlerbild (Quota o.ä.) erkannt; Auto-Resume gestoppt (Marker gesetzt)", cls)
            _mark_permanent_failure("Permanenter Offsite-Fehler (Quota o.ä.) bei Hänger erkannt")
            _clear_catchup()
            _cleanup_nas_run()
            _write_final_status("failed", reason="Permanenter Fehler (Offsite-Quota o.ä.) – Auto-Resume gestoppt, manueller Eingriff nötig")
            _resume["next_at"] = -1.0
            return
        # Erstes Erkennen dieses Hängers: aufräumen + Wiederaufnahme planen.
        log.warning("Offsite-Backup hängt (%s) – aufräumen + Wiederaufnahme planen", cls)
        give_up = _resume["attempts"] >= MAX_RESUME_ATTEMPTS
        # Geplante Wiederaufnahme: Snapshot + Fortsetzungsstand behalten.
        # Aufgeben: alles verwerfen (kein dauerhaft festgehaltener Snapshot).
        _cleanup_nas_run(keep_resume=not give_up)
        _write_status("failed")
        if give_up:
            log.error("Auto-Resume: Max. Versuche (%d) erreicht – gebe auf", MAX_RESUME_ATTEMPTS)
            _resume["next_at"] = -1.0
            _clear_catchup()   # aufgegeben → auch keine Etappen-Fortsetzung
            return
        _resume["next_at"] = now + RESUME_BACKOFF_SECS
        log.warning("Auto-Resume in %d min geplant (Versuch %d/%d)",
                    RESUME_BACKOFF_SECS // 60, _resume["attempts"] + 1, MAX_RESUME_ATTEMPTS)


def _maybe_fire_resume():
    """Löst eine fällige, geplante Wiederaufnahme aus — zustandsunabhängig, da
    der Lauf nach dem Cleanup wieder `idle` ist."""
    if (_resume["next_at"] > 0 and time.time() >= _resume["next_at"]
            and not os.path.exists(ABORT_MARKER)
            and not os.path.exists(PERMANENT_FAIL_MARKER)
            and _auto_resume_enabled()):
        why = offsite_restore.blocks_backup()
        if why:
            # Kein Versuch verbrauchen: nach der Rueckholung erneut pruefen.
            _resume["next_at"] = time.time() + RESUME_BACKOFF_SECS
            log.info("Auto-Resume zurückgestellt: %s", why)
            return
        _resume["attempts"] += 1
        _resume["next_at"] = 0.0
        log.warning("Auto-Resume #%d des Offsite-Backups wird gestartet", _resume["attempts"])
        trigger_backup(_auto=True)


# --- Etappen-Modus ------------------------------------------------------------
# Offsite-Lauf und BackupPC dürfen nicht parallel laufen: ein Snapshot mitten im
# BackupPC_nightly ist nur crash-konsistent, und die Doppellast bremst beide
# Seiten massiv aus (Vorfall 2026-12-09/10). Statt fester Zeitfenster gilt:
#  - Wird BackupPC während des Transfers aktiv, pausiert der Lauf (Aufräumen wie
#    beim Abbruch, aber OHNE Abbruch-Marker) und der Etappen-Marker wird gesetzt.
#  - Ist BackupPC danach CATCHUP_IDLE_SECS ununterbrochen ruhig, startet die
#    nächste Etappe. rsync überträgt dann nur noch den Rest; der Storage-Box-
#    Snapshot entsteht erst nach einem vollständigen Lauf.
#  - Ein manueller Abbruch beendet den Etappen-Modus.
# Abschaltbar gemeinsam mit auto_resume_backup.
_catchup = {"idle_since": 0.0, "busy_hits": 0, "last_check": 0.0}

_BUSY_SNIPPET = (
    f"n=$(pgrep -fc -- '{BACKUPPC_BUSY_RE}' 2>/dev/null || true); "
    f"t=0; [ -f '{REMOTE_RUNDIR}/transfer_done' ] && t=1; "
    "printf 'busy=%s transfer_done=%s\\n' \"${n:-0}\" \"$t\""
)


def _backuppc_probe():
    """(Zahl aktiver BackupPC-Prozesse, Transfer abgeschlossen?) vom ZFS-Host,
    oder None, wenn nicht feststellbar (dann wird nichts entschieden)."""
    r = _nas_ssh(_BUSY_SNIPPET)
    if r is None:
        return None
    m = re.search(r"busy=(\d+) transfer_done=([01])", r.stdout or "")
    if not m:
        return None
    return int(m.group(1)), m.group(2) == "1"


def _catchup_enabled():
    return _auto_resume_enabled()


def _catchup_pending():
    return os.path.exists(CATCHUP_MARKER)


def _read_catchup():
    try:
        with open(CATCHUP_MARKER) as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def _set_catchup(cause):
    d = _read_catchup()
    d.setdefault("since", datetime.now(timezone.utc).isoformat())
    d["stages"] = int(d.get("stages", 0)) + 1
    d["last_cause"] = cause
    d["last_at"] = datetime.now(timezone.utc).isoformat()
    try:
        with open(CATCHUP_MARKER, "w") as f:
            json.dump(d, f)
    except OSError as e:
        log.warning("Etappen-Marker nicht schreibbar: %s", e)
    _catchup.update(idle_since=0.0, busy_hits=0)
    return d


def _clear_catchup():
    try:
        os.unlink(CATCHUP_MARKER)
    except OSError:
        pass
    _catchup.update(idle_since=0.0, busy_hits=0)


def _catchup_reason():
    d = _read_catchup()
    mins = CATCHUP_IDLE_SECS // 60
    return (f"Pausiert: BackupPC aktiv – Offsite-Lauf wird fortgesetzt, sobald BackupPC "
            f"{mins} min ruhig ist (Etappe {d.get('stages', 1)}, offen seit {d.get('since', '?')[:16]})")


def _stop_nas_run(keep_resume=False):
    """Beendet den NAS-Lauf und den lokalen Launcher (gemeinsam für Abbruch und Pause)."""
    global _backup_proc
    _cleanup_nas_run(keep_resume=keep_resume)
    proc = _backup_proc
    if proc is not None and proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
    try:
        os.unlink(BACKUP_LOCK)
    except OSError:
        pass


def _maybe_pause_for_backuppc(now=None):
    """Während eines laufenden Transfers: pausieren, wenn BackupPC aktiv wird.
    Rückgabe True, wenn pausiert wurde."""
    if not _catchup_enabled() or os.path.exists(ABORT_MARKER):
        return False
    now = time.time() if now is None else now
    if now - _catchup["last_check"] < BUSY_CHECK_SECS:
        return False
    _catchup["last_check"] = now
    probe = _backuppc_probe()
    if probe is None:
        return False
    busy, transfer_done = probe
    if busy == 0 or transfer_done:
        _catchup["busy_hits"] = 0
        return False
    _catchup["busy_hits"] += 1
    if _catchup["busy_hits"] < PAUSE_CONFIRM_CHECKS:
        return False
    log.warning("Etappen-Modus: BackupPC aktiv (%d Prozesse) – pausiere Offsite-Lauf", busy)
    tail = _nas_ssh(f"tail -n 400 '{REMOTE_RUNDIR}/run.log' 2>/dev/null", timeout=20)
    _set_catchup("BackupPC während des Transfers aktiv geworden")
    _stop_nas_run(keep_resume=True)   # Snapshot + erledigte Teile behalten
    if tail is not None and tail.stdout:
        _archive_run_log("paused", BACKUPPC_BUSY_RC, tail.stdout)
    _write_final_status("paused", reason=_catchup_reason())
    _state_cache["ts"] = 0.0
    return True


def _maybe_resume_catchup(now=None):
    """Im Leerlauf: nächste Etappe starten, sobald BackupPC lange genug ruhig ist.
    Rückgabe True, wenn gestartet wurde."""
    if not _catchup_pending() or not _catchup_enabled():
        return False
    if os.path.exists(ABORT_MARKER) or os.path.exists(PERMANENT_FAIL_MARKER):
        return False
    # Eine Absturz-Wiederaufnahme ist geplant (>0) oder hat aufgegeben (<0):
    # dann entscheidet allein diese (inkl. MAX_RESUME_ATTEMPTS), nicht der
    # Etappen-Modus.
    if _resume["next_at"] != 0.0:
        return False
    now = time.time() if now is None else now
    if now - _catchup["last_check"] < BUSY_CHECK_SECS:
        return False
    _catchup["last_check"] = now
    probe = _backuppc_probe()
    if probe is None:
        return False
    busy, _ = probe
    if busy > 0:
        if _catchup["idle_since"]:
            log.info("Etappen-Modus: BackupPC wieder aktiv – Ruhezeit beginnt neu")
        _catchup["idle_since"] = 0.0
        return False
    if not _catchup["idle_since"]:
        _catchup["idle_since"] = now
        log.info("Etappen-Modus: BackupPC ruhig – nächste Etappe in %d min, falls es ruhig bleibt",
                 CATCHUP_IDLE_SECS // 60)
        return False
    if now - _catchup["idle_since"] < CATCHUP_IDLE_SECS:
        return False
    why = offsite_restore.blocks_backup()
    if why:
        log.info("Etappen-Modus: Fortsetzung zurückgestellt: %s", why)
        return False
    _catchup["idle_since"] = 0.0
    log.warning("Etappen-Modus: BackupPC seit %d min ruhig – setze Offsite-Lauf fort (Etappe %s)",
                CATCHUP_IDLE_SECS // 60, _read_catchup().get("stages", "?"))
    ok, msg = trigger_backup(_auto=True)
    return ok


def _nas_watch_loop():
    """Zustandsmaschine über die NAS-Sonde: finalisiert beendete Läufe (auch ohne
    lebenden Launcher → Container-Neustart-Resilienz), erkennt Hänger/Crashes und
    nimmt das Backup nach Backoff automatisch wieder auf — außer es wurde manuell
    abgebrochen (Marker) oder Auto-Resume ist deaktiviert."""
    pending = False
    while True:
        time.sleep(20)
        try:
            cls = _nas_backup_state(force=True)["class"]
            if cls == "finished" or pending:
                pending = not _finalize_from_nas()
                if not pending:
                    _resume["attempts"] = 0
                    _resume["next_at"] = 0.0
            elif cls == "running":
                _resume["next_at"] = 0.0   # echte Aktivität → keine Wiederaufnahme nötig
                _maybe_pause_for_backuppc()  # Etappen-Modus: BackupPC aktiv → pausieren
            elif cls in ("stalled", "crashed"):
                _handle_stuck(cls)
            elif cls == "idle":
                _maybe_fire_resume()   # geplante Wiederaufnahme nach Cleanup auslösen
                _maybe_resume_catchup()  # Etappen-Modus: fortsetzen, sobald BackupPC ruhig
            # unknown → nichts tun
        except Exception as e:
            log.warning("NAS-Watch Fehler: %s", e)


def trigger_recovery(action, snapshot_name=""):
    try:
        if action == "start":
            opts = read_options()
            # Der Supervisor /options-Endpoint ersetzt die Optionen vollständig
            # und validiert gegen das komplette Schema – alle Pflichtfelder müssen
            # mit. offsite_path + backup_sources gehören seit 2.1.0 dazu; sie an
            # die Recovery durchzureichen spiegelt zugleich das Backup-Mapping 1:1.
            _supervisor_request("POST", f"/addons/{RECOVERY_ADDON_SLUG}/options", {
                "options": {
                    "offsite_user":    opts.get("offsite_user", ""),
                    "offsite_host":    opts.get("offsite_host", ""),
                    "offsite_port":    int(opts.get("offsite_port", 23)),
                    "offsite_path":    opts.get("offsite_path", "/home"),
                    "snapshot_name":   snapshot_name,
                    "mqtt_host":       opts.get("mqtt_host", ""),
                    "mqtt_port":       int(opts.get("mqtt_port", 1883)),
                    "mqtt_user":       opts.get("mqtt_user", ""),
                    "mqtt_password":   opts.get("mqtt_password", ""),
                    "ssh_key_offsite": opts.get("ssh_key_offsite", ""),
                    "backup_sources":  opts.get("backup_sources", []),
                }
            })
            _supervisor_request("POST", f"/addons/{RECOVERY_ADDON_SLUG}/start")
        else:
            _supervisor_request("POST", f"/addons/{RECOVERY_ADDON_SLUG}/stop")
        if _mqtt_client:
            threading.Timer(3, _mqtt_client.publish_state).start()
        return True, f"Recovery {action} ausgelöst"
    except Exception as e:
        log.warning("Recovery %s fehlgeschlagen: %s", action, e)
        return False, f"Recovery {action} fehlgeschlagen: {e}"


# ── Recovery-Smoke-Test-Orchestrierung (Wissen #751) ─────────────────────────
_smoke_active = threading.Lock()


def _smoke_enabled():
    return bool(read_options().get("smoke_test_after_backup", True))


def _write_final_status(status, reason="", smoke=None):
    """Einzige autoritative status.json-Schreibstelle für den Abschluss. Enthält
    optional Grund + Smoke-Zusammenfassung (Beobachtbarkeit)."""
    if status == "success":
        # erfolgreicher Lauf – persistenten Permanent-Fehler-Marker aufheben
        _clear_permanent_failure()
    payload = {"status": status,
               "last_run": datetime.now().astimezone().isoformat()}
    if reason:
        payload["reason"] = reason
    if smoke is not None:
        checks = smoke.get("checks") or {}
        payload["smoke"] = {
            "ok": smoke.get("ok"),
            "reason": smoke.get("reason", ""),
            "target": smoke.get("target"),
            "skipped": bool(smoke.get("skipped", False)),
            "checks": {k: bool(v.get("ok")) for k, v in checks.items()
                       if isinstance(v, dict)},
        }
    try:
        with open(STATUS_FILE, "w") as fobj:
            json.dump(payload, fobj)
    except OSError:
        pass
    if _mqtt_client:
        try:
            _mqtt_client.publish_state()
        except Exception:
            pass


def _recovery_smoke_url():
    return (f"http://{RECOVERY_ADDON_SLUG.replace('_', '-')}"
            f".local.hass.io:9080/smoke")


def _poll_recovery_smoke(timeout=SMOKE_POLL_TIMEOUT):
    """Pollt den Recovery-HTTP-Status auf ein fertiges Smoke-Ergebnis.
    Rückgabe: result-dict oder None (Timeout)."""
    url = _recovery_smoke_url()
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            with urllib.request.urlopen(url, timeout=5) as r:
                data = json.loads(r.read())
            if data.get("status") in ("done", "error"):
                return data.get("result")
        except Exception:
            pass  # Recovery bootet ggf. noch – weiter pollen
        time.sleep(SMOKE_POLL_INTERVAL)
    return None


def run_recovery_smoke(snapshot_name=""):
    """Startet die Recovery-Umgebung, holt das Smoke-Ergebnis, stoppt sie wieder.
    Rückgabe: (ok, reason, result). Läuft die Recovery bereits (manuelle Nutzung),
    wird der Smoke übersprungen (ok=True, skipped) statt die Sitzung zu stören."""
    if is_recovery_running():
        log.warning("Recovery-Umgebung in Benutzung – Smoke übersprungen")
        return True, "", {"ok": True, "skipped": True,
                          "reason": "Recovery-Umgebung in Benutzung – Smoke übersprungen",
                          "checks": {}, "target": {"host": None, "num": None}}
    ok_start, msg = trigger_recovery("start", snapshot_name)
    if not ok_start:
        return False, f"Recovery-Start fehlgeschlagen: {msg}", None
    try:
        result = _poll_recovery_smoke()
    finally:
        trigger_recovery("stop")
    if result is None:
        return False, "Smoke-Test Timeout (kein Ergebnis vom Recovery-Addon)", None
    return bool(result.get("ok")), result.get("reason", ""), result


def _smoke_and_finalize(ec, log_text):
    """Läuft im eigenen Thread nach erfolgreichem Transfer: Recovery-Smoke → der
    Erfolgsstatus ergibt sich AUSSCHLIESSLICH aus dem Smoke-Ergebnis."""
    if not _smoke_active.acquire(blocking=False):
        log.warning("Smoke bereits aktiv – überspringe zweiten Lauf")
        return
    try:
        ok, reason, result = run_recovery_smoke("")
        status = "success" if ok else "failed"
        note = f"\n{'#' * 60}\n# Recovery-Smoke-Test: ok={ok} – {reason or 'alle Checks grün'}\n"
        _archive_run_log(status, ec, (log_text or "") + note)
        _write_final_status(status, reason=("" if ok else reason), smoke=result)
        log.info("Recovery-Smoke abgeschlossen: status=%s reason=%s", status, reason or "-")
    finally:
        _smoke_active.release()


def list_snapshots():
    try:
        with open("/data/secrets/offsite_token") as f:
            token = f.read().strip()
    except Exception:
        return None, "offsite_token nicht gefunden (/data/secrets/offsite_token)"

    opts = read_options()
    box_id = opts.get("offsite_box_id", "")
    if not box_id:
        return None, "offsite_box_id nicht konfiguriert"

    req = urllib.request.Request(
        f"https://api.hetzner.com/v1/storage_boxes/{box_id}/snapshots",
        headers={"Authorization": f"Bearer {token}"},
    )
    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            return json.loads(resp.read()), None
    except Exception as e:
        return None, str(e)



_offsite_info_cache = {"data": None, "ts": 0.0}
_OFFSITE_CACHE_TTL = 300   # 5 Minuten


def get_offsite_box_info(force=False):
    """Hetzner Storage-Box: Platz + eigene Snapshot-Zähler — gecacht 5 min."""
    global _offsite_info_cache
    now = time.time()
    if (not force and _offsite_info_cache["data"] is not None
            and (now - _offsite_info_cache["ts"]) < _OFFSITE_CACHE_TTL):
        return _offsite_info_cache["data"], None

    try:
        with open("/data/secrets/offsite_token") as f:
            token = f.read().strip()
    except Exception:
        return None, "offsite_token nicht gefunden"

    opts = read_options()
    box_id = opts.get("offsite_box_id", "")
    if not box_id:
        return None, "offsite_box_id nicht konfiguriert"
    snapshot_keep = int(opts.get("offsite_snapshot_keep", 20) or 20)

    # Platz-Info über Storage-Box-Endpunkt
    disk_used_mb = disk_quota_mb = 0
    try:
        req = urllib.request.Request(
            f"https://api.hetzner.com/v1/storage_boxes/{box_id}",
            headers={"Authorization": f"Bearer {token}"},
        )
        with urllib.request.urlopen(req, timeout=15) as resp:
            sb = json.loads(resp.read()).get("storage_box", {})
        # Hetzner Cloud API: stats.size = Gesamtbelegung (Bytes), storage_box_type.size = Kapazität (Bytes)
        disk_used_mb  = int((sb.get("stats") or {}).get("size",  0) or 0) // (1024 * 1024)
        disk_quota_mb = int((sb.get("storage_box_type") or {}).get("size", 0) or 0) // (1024 * 1024)
    except Exception as e:
        log.warning("Hetzner Box-Info nicht abrufbar: %s", e)

    # Snapshot-Liste — nur eigene (Beschreibung beginnt mit "Snap_")
    snaps = []
    own_count = 0
    try:
        req = urllib.request.Request(
            f"https://api.hetzner.com/v1/storage_boxes/{box_id}/snapshots",
            headers={"Authorization": f"Bearer {token}"},
        )
        with urllib.request.urlopen(req, timeout=15) as resp:
            all_snaps = json.loads(resp.read()).get("snapshots", [])
        own = sorted(
            [s for s in all_snaps if (s.get("description") or "").startswith("Snap_")],
            key=lambda s: s.get("created", ""), reverse=True,
        )
        snaps = [{"name": s.get("name", ""), "created": s.get("created", ""),
                  "description": s.get("description", "")} for s in own]
        own_count = len(own)
    except Exception as e:
        log.warning("Hetzner Snapshot-Liste nicht abrufbar: %s", e)

    result = {
        "disk_used_mb":  disk_used_mb,
        "disk_quota_mb": disk_quota_mb,
        "disk_used_gb":  round(disk_used_mb  / 1024, 1) if disk_quota_mb else None,
        "disk_quota_gb": round(disk_quota_mb / 1024, 1) if disk_quota_mb else None,
        "disk_pct":      round(disk_used_mb / disk_quota_mb * 100, 1) if disk_quota_mb else None,
        "snapshot_count": own_count,
        "snapshot_keep":  snapshot_keep,
        "snapshots": snaps,
    }
    _offsite_info_cache = {"data": result, "ts": now}
    return result, None



# ── PBS/PVE Recovery API ──────────────────────────────────────────────────────

def _proxmox_api(base_url, auth_header, method, path, body=None, timeout=20):
    """Generischer Proxmox/PBS API Call – self-signed TLS wird akzeptiert."""
    ctx = ssl.create_default_context()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    url = base_url.rstrip("/") + path
    headers = dict(auth_header)
    data = None
    if body:
        data = json.dumps(body).encode()
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, context=ctx, timeout=timeout) as r:
            return json.loads(r.read()), None
    except urllib.error.HTTPError as e:
        msg = e.read().decode(errors="replace")[:300]
        return None, f"HTTP {e.code}: {msg}"
    except Exception as e:
        return None, str(e)


def _pbs_api(method, path, body=None):
    """PBS API Call gegen konfigurierten PBS-Server."""
    opts = read_options()
    host = opts.get("pbs_server_host", "")
    port = int(opts.get("pbs_server_port", 8007))
    token = opts.get("pbs_api_token", "")
    if not host or not token:
        return None, "PBS nicht konfiguriert (pbs_server_host/pbs_api_token fehlt)"
    return _proxmox_api(
        f"https://{host}:{port}",
        {"Authorization": f"PBSAPIToken={token}"},
        method, path, body,
    )


def _pve_api(method, path, body=None):
    """PVE API Call gegen konfigurierten PVE-Host."""
    opts = read_options()
    host = opts.get("pve_host", "")
    token = opts.get("pve_api_token", "")
    if not host or not token:
        return None, "PVE nicht konfiguriert (pve_host/pve_api_token fehlt)"
    return _proxmox_api(
        f"https://{host}:8006",
        {"Authorization": f"PVEAPIToken={token}"},
        method, path, body,
    )


_PBS_SNAP_CACHE = {"data": None, "ts": 0.0}
_PBS_SNAP_TTL = 120.0  # 2 Minuten


def get_pbs_snapshots(force=False):
    """Listet PBS-Snapshots via rsync --list-only auf Hetzner — gecacht 2 min.
    Pfad: <offsite_path>/ZPool/PBS/NAS/ns/<namespace>/{vm,ct}/<id>/<timestamp>/
    Hetzner Storage Box hat restricted shell (kein find/ls), rsync ist erlaubt."""
    global _PBS_SNAP_CACHE
    now = time.time()
    if (not force and _PBS_SNAP_CACHE["data"] is not None
            and (now - _PBS_SNAP_CACHE["ts"]) < _PBS_SNAP_TTL):
        return _PBS_SNAP_CACHE["data"], None
    opts = read_options()
    host = opts.get("offsite_host", "")
    user = opts.get("offsite_user", "")
    port = int(opts.get("offsite_port", 23))
    base = opts.get("offsite_path", "/home")
    ns   = opts.get("pbs_namespace", "GVMHP") or "GVMHP"
    if not host or not user or not os.path.exists(OFFSITE_KEY):
        return None, "Offsite-Verbindung nicht konfiguriert (offsite_host/user/key fehlt)"
    # PBS-Namespaces liegen unter ns/ innerhalb des Datastores
    pbs_base = f"{base}/ZPool/PBS/NAS/ns/{ns}"
    ssh_opt = (f"ssh -p {port} -i {OFFSITE_KEY} "
               f"-o StrictHostKeyChecking=no -o BatchMode=yes -o ConnectTimeout=15")
    result = []
    errors = []
    for btype in ("vm", "ct"):
        cmd = [
            "rsync", "-e", ssh_opt,
            "--list-only", "-r",
            f"{user}@{host}:{pbs_base}/{btype}/",
        ]
        try:
            r = subprocess.run(cmd, capture_output=True, text=True, timeout=60)
        except Exception as e:
            errors.append(f"{btype}: {e}")
            continue
        if r.returncode not in (0, 23):  # 23 = partial (Verzeichnis nicht vorhanden)
            errors.append(f"{btype}: rsync rc={r.returncode}: {r.stderr.strip()[:100]}")
            continue
        for line in r.stdout.splitlines():
            # rsync --list-only Format: "drwxr-xr-x  N YYYY/MM/DD HH:MM:SS relpath"
            # Snapshot-Zeilen: relpath = "<vmid>/2026-09-21T00:30:04Z"
            parts = line.split()
            if len(parts) < 5:
                continue
            path = parts[4]
            path_parts = path.split("/")
            if len(path_parts) != 2:
                continue
            bid, btime_str = path_parts
            # Nur ISO-Timestamp-Verzeichnisse (nicht "owner" o.ä.)
            if len(btime_str) < 16 or btime_str[4] != '-' or 'T' not in btime_str:
                continue
            try:
                dt = datetime.fromisoformat(btime_str.replace("Z", "+00:00"))
                bt = int(dt.timestamp())
            except ValueError:
                continue
            result.append({
                "backup_type":     btype,
                "backup_id":       bid,
                "backup_time":     bt,
                "backup_time_iso": btime_str,
                "size":            0,
                "protected":       False,
            })
    if not result and errors:
        return None, "; ".join(errors)
    result.sort(key=lambda x: (x["backup_type"], x["backup_id"], x["backup_time"]), reverse=True)
    _PBS_SNAP_CACHE = {"data": result, "ts": now}
    return result, None


def restore_from_pbs(backup_type, backup_id, backup_time_ts,
                     pve_node, target_storage, target_vmid=None):
    """Startet Restore-Job PBS → PVE.
    Gibt UPID (Task-ID) zurück oder (None, Fehlermeldung)."""
    opts = read_options()
    pbs_storage = opts.get("pbs_pve_storage_name", "PBS-GVMHP") or "PBS-GVMHP"
    dt_str = datetime.fromtimestamp(int(backup_time_ts)).strftime("%Y-%m-%dT%H:%M:%SZ")
    archive = f"{pbs_storage}:{backup_type}/{backup_id}/{dt_str}"
    vm_id = int(target_vmid) if target_vmid else int(backup_id)
    if backup_type == "vm":
        endpoint = f"/api2/json/nodes/{pve_node}/qemu"
        payload = {"vmid": vm_id, "restore": 1,
                   "storage": target_storage, "archive": archive}
    else:
        endpoint = f"/api2/json/nodes/{pve_node}/lxc"
        payload = {"vmid": vm_id, "restore": 1,
                   "storage": target_storage, "ostemplate": archive}
    data, err = _pve_api("POST", endpoint, payload)
    if err:
        return None, err
    return data.get("data"), None  # UPID


def get_pve_task_status(pve_node, upid):
    """Pollt den Status eines PVE Task (UPID)."""
    encoded = urllib.parse.quote(upid, safe="")
    data, err = _pve_api("GET", f"/api2/json/nodes/{pve_node}/tasks/{encoded}/status")
    if err:
        return None, err
    return data.get("data", {}), None



# ── PBS-Container wiederherstellen (aus vzdump auf dem ZFS-Host) ────────────
# Die Daten (Datastore, vzdump-Ablage) holt "Offsite zurückholen" von der
# Storage Box; diese Karte erzeugt nur den PBS-Container neu, aus einer vzdump-
# Datei, die auf dem ZFS-Host liegt. Kein Hetzner-Zugriff, kein Schlüssel auf
# der Platte (früher: nas_hetzner_key), kein Überschreiben eines Gastes.

PBS_LXC_STATUS_FILE = "/data/pbs_lxc_restore_status.json"
PBS_LXC_LOG_FILE    = "/data/logs/pbs_lxc_restore.log"
_PBS_LXC_THREAD = None
VZDUMP_RE = re.compile(r"^vzdump-lxc-(\d+)-(\d{4})_(\d{2})_(\d{2})-(\d{2})_(\d{2})_(\d{2})\.tar(\.(zst|gz|lzo))?$")
STORAGE_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]*$")

def _pbs_lxc_log(msg):
    os.makedirs("/data/logs", exist_ok=True)
    ts = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    line = f"{ts} | {msg}\n"
    log.info("PBS-LXC-Recovery: %s", msg)
    try:
        with open(PBS_LXC_LOG_FILE, "a") as f:
            f.write(line)
    except Exception:
        pass

def _pbs_lxc_status_write(status, step="", msg="", error=""):
    data = {"status": status, "step": step, "msg": msg, "error": error, "ts": time.time()}
    try:
        with open(PBS_LXC_STATUS_FILE, "w") as f:
            json.dump(data, f)
    except Exception:
        pass

def get_pbs_lxc_restore_status():
    try:
        with open(PBS_LXC_STATUS_FILE) as f:
            st = json.load(f)
        try:
            with open(PBS_LXC_LOG_FILE) as f:
                # bounded tail statt Vollladung
                lines = list(deque(f, maxlen=30))
            st["log_tail"] = "".join(lines)
        except Exception:
            st["log_tail"] = ""
        return st
    except Exception:
        return {"status": "idle", "step": "", "msg": "", "error": "", "log_tail": ""}


def _dump_dir_spec():
    """Wo liegen die vzdump-Dateien auf dem ZFS-Host? Abgeleitet aus
    pbs_lxc_hetzner_dump_path (Pfad wie auf der Storage Box) und der passenden
    Sicherungsquelle. Rückgabe (fester Pfad, Dataset, Rest) – genau eins von
    Pfad oder Dataset ist gesetzt."""
    opts = read_options()
    rel = (opts.get("pbs_lxc_hetzner_dump_path") or "ZPool/VMGuest/VMBackup/dump").strip().strip("/")
    best = None
    for s in opts.get("backup_sources") or []:
        dest = (s.get("dest") or "").strip().strip("/")
        if dest and (rel == dest or rel.startswith(dest + "/")) and (best is None or len(dest) > len(best[0])):
            best = (dest, s)
    if best is None:
        return "/" + rel, "", ""
    dest, s = best
    rest = rel[len(dest):].strip("/")
    path = (s.get("path") or "").strip().rstrip("/")
    dataset = (s.get("dataset") or "").strip().strip("/")
    if path.startswith("/"):
        return (path + ("/" + rest if rest else "")), "", ""
    if path and dataset:
        # Pfad relativ zum Dataset (wie beim Backup): gegen dessen Einhaengepunkt
        # aufloesen (Codex-Befund zu #22)
        return "", dataset, path.strip("/") + ("/" + rest if rest else "")
    return "", dataset, rest


def list_vzdump_snapshots():
    """vzdump-lxc-Dateien in der vzdump-Ablage auf dem ZFS-Host."""
    fixed, dataset, rest = _dump_dir_spec()
    if fixed:
        head = f"d={shlex.quote(fixed)}"
    else:
        head = (f"m=$(zfs get -H -o value mountpoint {shlex.quote(dataset)} 2>/dev/null) || m=''; "
                f"d=\"$m\"/{shlex.quote(rest)}")
    cmd = (head + '; echo "DIR=$d"; [ -d "$d" ] || { echo __NODIR__; exit 0; }; '
           'for f in "$d"/vzdump-lxc-*; do [ -f "$f" ] && stat -c "%s|%Y|%n" "$f"; done; true')
    r = _nas_ssh(cmd, timeout=30)
    if r is None or r.returncode != 0:
        return None, "ZFS-Host nicht erreichbar"
    out = r.stdout or ""
    d = next((l[4:] for l in out.splitlines() if l.startswith("DIR=")), "")
    if "__NODIR__" in out:
        return None, (f"vzdump-Ablage {d or '?'} gibt es (noch) nicht – nach einem Totalverlust zuerst "
                      "die Quelle mit der vzdump-Ablage über „Offsite zurückholen“ zurückholen")
    result = []
    for line in out.splitlines():
        parts = line.split("|", 2)
        if len(parts) != 3:
            continue
        fname = os.path.basename(parts[2])
        m = VZDUMP_RE.match(fname)
        if not m:
            continue
        size = int(parts[0]) if parts[0].isdigit() else 0
        result.append({"filename": fname, "vmid": int(m.group(1)), "size_bytes": size,
                       "size_gb": round(size / 1024 ** 3, 2),
                       "date_str": f"{m.group(2)}-{m.group(3)}-{m.group(4)} {m.group(5)}:{m.group(6)}",
                       "path": parts[2]})
    result.sort(key=lambda x: x["filename"], reverse=True)
    return result, None


def _nas_ssh_long(remote_cmd, timeout=7200):
    """Wie _nas_ssh aber mit langem Timeout."""
    opts = read_options()
    host = opts.get("zfs_storage_host", "")
    user = opts.get("zfs_storage_user", "root") or "root"
    if not host or not os.path.exists(NAS_KEY):
        return None
    cmd = ["ssh", "-o", "StrictHostKeyChecking=no", "-o", "BatchMode=yes",
           "-o", "ConnectTimeout=30", "-i", NAS_KEY, f"{user}@{host}"]
    try:
        return subprocess.run(cmd, input=remote_cmd, capture_output=True,
                              text=True, timeout=timeout)
    except Exception as e:
        _pbs_lxc_log(f"_nas_ssh_long Exception: {e}")
        return None


def _do_pbs_lxc_restore(dump_path, target_vmid, os_storage, start_after, original_vmid):
    """Hintergrund-Thread: PBS-Container aus einer vzdump-Datei neu anlegen."""
    def step(n, msg):
        _pbs_lxc_log(f"[Schritt {n}/3] {msg}")
        _pbs_lxc_status_write("running", f"Schritt {n}/3", msg)
    try:
        vmid = int(target_vmid)
        q = shlex.quote(dump_path)
        step(1, f"Prüfe {os.path.basename(dump_path)} ...")
        r = _nas_ssh_long(f"test -f {q} && echo dump_ok", timeout=30)
        if not r or "dump_ok" not in (r.stdout or ""):
            raise RuntimeError(f"vzdump-Datei fehlt: {dump_path}")

        step(2, f"Lege Container {vmid} an (pct restore, Storage {os_storage}) ...")
        r = _nas_ssh_long(f"pct restore {vmid} {q} --storage {shlex.quote(os_storage)} 2>&1; "
                          "echo \"pct_restore_done:$?\"", timeout=3600)
        out = (r.stdout or "") if r else ""
        if not r or "pct_restore_done:0" not in out:
            err = out[-400:] if out else ((r.stderr.strip()[-400:] if r else "NAS SSH Fehler"))
            raise RuntimeError(f"pct restore fehlgeschlagen: {err}")
        _pbs_lxc_log(f"pct restore: {out.strip()[-300:]}")

        if start_after:
            step(3, f"Starte Container {vmid} ...")
            r = _nas_ssh_long(f"pct start {vmid} 2>&1; echo \"start_done:$?\"", timeout=120)
            out = (r.stdout or "") if r else ""
            if not r or "start_done:0" not in out:
                raise RuntimeError(f"Container angelegt, Start fehlgeschlagen: {out[-300:]}")
            _pbs_lxc_log("Container gestartet.")
            _pbs_lxc_status_write("done", "Fertig", f"PBS-Container {vmid} angelegt und gestartet")
        else:
            msg = (f"Container {vmid} angelegt, NICHT gestartet: der ursprüngliche PBS (VMID {original_vmid}) "
                   "existiert noch – gleiche Netzwerk-Einstellungen und gleicher Datastore. "
                   "Vor einem Start Netzwerk und Datastore-Einbindung anpassen.")
            _pbs_lxc_log(msg)
            _pbs_lxc_status_write("done", "Fertig (nicht gestartet)", msg)
    except Exception as e:
        _pbs_lxc_log(f"FEHLER: {e}")
        _pbs_lxc_status_write("error", "", "", str(e))


def _vmid_in_use(vmid):
    """True/False: ist die VMID irgendwo im Cluster vergeben? None: nicht pruefbar.

    Quelle ist die Cluster-API (pvesh /cluster/resources), nicht das Dateisystem:
    ist /etc/pve nicht lesbar oder pmxcfs gestoppt, scheitert pvesh mit rc != 0
    und die Pruefung gilt als nicht moeglich (fail-closed, Codex-Befund zu #21).
    Eine leere Liste ist gueltig (frisch installierter Cluster nach Totalverlust).
    """
    vmid = int(vmid)
    r = _nas_ssh_long(
        'out=$(pvesh get /cluster/resources --type vm --output-format json 2>/dev/null); '
        'rc=$?; printf "%s\\n" "$out"; echo "vmid_check_rc=$rc"', timeout=60)
    lines = ((r.stdout or "") if r else "").rstrip("\n").split("\n")
    if lines[-1] != "vmid_check_rc=0":
        return None
    try:
        guests = json.loads("\n".join(lines[:-1]))
        if not isinstance(guests, list):
            return None
        ids = {int(g["vmid"]) for g in guests}
    except (ValueError, TypeError, KeyError):
        return None
    return vmid in ids


# Ein Start zur Zeit: die VMID-Pruefung dauert (SSH), und der HTTP-Server ist
# mehrfaedig. Ohne Sperre kaemen zwei gleichzeitige Anfragen beide durch die
# Lauf-Pruefung (Codex-Befund zu #21).
_PBS_LXC_START_LOCK = threading.Lock()


def start_pbs_lxc_restore(vzdump_file, target_vmid, os_storage):
    if not _PBS_LXC_START_LOCK.acquire(blocking=False):
        return False, "Ein Start läuft bereits"
    try:
        return _start_pbs_lxc_restore_locked(vzdump_file, target_vmid, os_storage)
    finally:
        _PBS_LXC_START_LOCK.release()


def _start_pbs_lxc_restore_locked(vzdump_file, target_vmid, os_storage):
    global _PBS_LXC_THREAD
    if _PBS_LXC_THREAD and _PBS_LXC_THREAD.is_alive():
        return False, "Restore läuft bereits"
    vzdump_file = (vzdump_file or "").strip()
    os_storage = (os_storage or "").strip()
    if not vzdump_file or not target_vmid or not os_storage:
        return False, "Pflichtfelder fehlen"
    if not VZDUMP_RE.match(vzdump_file):
        return False, "vzdump-Datei ungültig"
    if not STORAGE_RE.match(os_storage):
        return False, "Storage-Name ungültig"
    # Nie ueber einen vorhandenen Gast wiederherstellen (Befund 2026-12-21: vorbelegt
    # war VMID 901 = laufender PBS, dazu pct restore --force -> ein Klick haette ihn
    # ueberschrieben). Ist die Pruefung nicht moeglich, wird abgebrochen.
    try:
        vmid_int = int(str(target_vmid).strip())
    except ValueError:
        return False, f"VMID ungültig: {target_vmid}"
    if vmid_int < 100:
        return False, f"VMID ungültig: {vmid_int}"
    used = _vmid_in_use(vmid_int)
    if used is None:
        return False, "VMID-Prüfung nicht möglich (NAS nicht erreichbar) – nichts gestartet"
    if used:
        return False, (f"VMID {vmid_int} ist im Cluster bereits vergeben – eine Wiederherstellung "
                       "würde diesen Gast überschreiben. Bitte eine freie VMID wählen.")
    # Läuft der ursprüngliche PBS noch, wird der neue Container nicht gestartet:
    # gleiche IP, gleicher Datastore – zwei PBS auf einem Datastore wären schädlich.
    try:
        original = int(read_options().get("pbs_lxc_vmid") or 0)
    except (TypeError, ValueError):
        original = 0
    orig_present = _vmid_in_use(original) if original else False
    if orig_present is None:
        return False, "Prüfung des ursprünglichen PBS nicht möglich – nichts gestartet"
    dumps, err = list_vzdump_snapshots()
    if dumps is None:
        return False, err
    dump = next((d for d in dumps if d["filename"] == vzdump_file), None)
    if dump is None:
        return False, f"{vzdump_file} liegt nicht in der vzdump-Ablage"
    try:
        if os.path.exists(PBS_LXC_LOG_FILE):
            os.rename(PBS_LXC_LOG_FILE, PBS_LXC_LOG_FILE + ".bak")
    except Exception:
        pass
    _pbs_lxc_status_write("running", "Initialisierung", "Wird gestartet...")
    _pbs_lxc_log(f"Starte: {vzdump_file} -> VMID {vmid_int}, Storage {os_storage}, "
                 f"Start danach: {'ja' if not orig_present else 'nein (Original-PBS vorhanden)'}")
    _PBS_LXC_THREAD = threading.Thread(
        target=_do_pbs_lxc_restore,
        args=(dump["path"], vmid_int, os_storage, not orig_present, original),
        daemon=True,
    )
    _PBS_LXC_THREAD.start()
    return True, "Wiederherstellung gestartet"


# ── Offsite zurückholen (restore.py) ────────────────────────────────────────

def _box_snapshot_names():
    data, err = list_snapshots()
    if data is None:
        return None
    return {s.get("name") for s in (data.get("snapshots") or []) if s.get("name")}


def _backup_active():
    return _nas_backup_state(force=True)["class"] in _RUNNING_CLASSES


offsite_restore.configure(
    nas_ssh=_nas_ssh, read_options=read_options, box_snapshot_names=_box_snapshot_names,
    offsite_key=OFFSITE_KEY, backup_active=_backup_active, log=log)

pbs_env.configure(
    nas_ssh_long=_nas_ssh_long, read_options=read_options,
    restore_state=lambda force: offsite_restore.state(force=force),
    list_vzdump=list_vzdump_snapshots, log=log)


class MQTTClient:
    DEVICE = {
        "identifiers": ["offsite_backup"],
        "name": "Offsite Backup",
        "model": "HA Add-on v1.0",
        "manufacturer": "XtraLarge",
    }
    STATE_TOPIC = "offsite_backup/state"
    DISCOVERY_ENTITIES = [
        ("sensor", "offsite_backup_status", {
            "name": "Backup Status",
            "state_topic": "offsite_backup/state",
            "value_template": "{{ value_json.status }}",
            "icon": "mdi:cloud-check",
        }),
        ("sensor", "offsite_backup_last_run", {
            "name": "Letzter Backup",
            "device_class": "timestamp",
            "state_topic": "offsite_backup/state",
            "value_template": "{{ value_json.last_run }}",
            "icon": "mdi:clock-check",
        }),
        ("sensor", "offsite_backup_next_run", {
            "name": "Nächster Backup",
            "device_class": "timestamp",
            "state_topic": "offsite_backup/state",
            "value_template": "{{ value_json.next_run }}",
            "icon": "mdi:clock-outline",
        }),
        ("sensor", "offsite_backup_progress", {
            "name": "Backup Fortschritt",
            "state_topic": "offsite_backup/state",
            "value_template": "{{ value_json.progress }}",
            "icon": "mdi:progress-upload",
        }),
        ("binary_sensor", "offsite_backup_running", {
            "name": "Backup läuft",
            "state_topic": "offsite_backup/state",
            "value_template": "{{ value_json.backup_running }}",
            "payload_on": "True",
            "payload_off": "False",
            "device_class": "running",
        }),
        ("binary_sensor", "offsite_backup_recovery_running", {
            "name": "Recovery aktiv",
            "state_topic": "offsite_backup/state",
            "value_template": "{{ value_json.recovery_running }}",
            "payload_on": "True",
            "payload_off": "False",
            "icon": "mdi:hospital-box",
        }),
        ("button", "offsite_backup_trigger", {
            "name": "Backup starten",
            "command_topic": "offsite_backup/backup/trigger",
            "payload_press": "trigger",
            "icon": "mdi:cloud-upload",
        }),
        ("switch", "offsite_backup_recovery", {
            "name": "Recovery Umgebung",
            "state_topic": "offsite_backup/state",
            "value_template": "{{ value_json.recovery_running }}",
            "payload_on": "True",
            "payload_off": "False",
            "command_topic": "offsite_backup/recovery/set",
            "icon": "mdi:hospital-box",
        }),
    ]

    def __init__(self, host, port, username, password):
        import paho.mqtt.client as mqtt
        self._client = mqtt.Client(client_id="offsite_backup_addon")
        self._client.username_pw_set(username, password)
        self._client.reconnect_delay_set(min_delay=5, max_delay=60)
        self._client.on_connect = self._on_connect
        self._client.on_message = self._on_message
        self._client.connect(host, port, keepalive=60)
        self._client.loop_start()

    def _on_connect(self, client, userdata, flags, rc):
        if rc != 0:
            log.warning("MQTT Verbindung fehlgeschlagen (rc=%s)", rc)
            return
        log.info("MQTT verbunden")
        self._publish_discovery()
        self.publish_state()
        client.subscribe("offsite_backup/backup/trigger")
        client.subscribe("offsite_backup/recovery/set")

    def _on_message(self, client, userdata, msg):
        topic = msg.topic
        payload = msg.payload.decode().strip()
        if topic == "offsite_backup/backup/trigger":
            if payload == "trigger":
                log.info("MQTT: Backup-Trigger empfangen")
                trigger_backup()
        elif topic == "offsite_backup/recovery/set":
            if payload.upper() == "ON":
                log.info("MQTT: Recovery start")
                trigger_recovery("start")
            elif payload.upper() == "OFF":
                log.info("MQTT: Recovery stop")
                trigger_recovery("stop")

    def _publish_discovery(self):
        for entity_type, unique_id, config in self.DISCOVERY_ENTITIES:
            payload = dict(config)
            payload["unique_id"] = unique_id
            payload["device"] = self.DEVICE
            topic = f"homeassistant/{entity_type}/{unique_id}/config"
            self._client.publish(topic, json.dumps(payload, ensure_ascii=False), retain=True)
        log.info("MQTT auto-discovery veröffentlicht")

    def publish_state(self):
        status = read_status()
        state = {
            "status": status.get("status", "unbekannt"),
            "last_run": status.get("last_run"),
            "next_run": get_next_run(),
            "backup_running": is_backup_running(),
            "backup_started_at": get_backup_started_at(),
            "recovery_running": is_recovery_running(),
            "progress": get_progress(),
            # Seit wann der Etappen-Modus offen ist (fuer Monitoring: eine Pause,
            # die tagelang nicht weiterkommt, muss trotzdem auffallen).
            "catchup_since": _read_catchup().get("since") if _catchup_pending() else None,
        }
        self._client.publish(self.STATE_TOPIC, json.dumps(state, ensure_ascii=False), retain=True)

    def start_state_loop(self):
        def _loop():
            while True:
                try:
                    self.publish_state()
                except Exception as e:
                    log.warning("MQTT state publish Fehler: %s", e)
                time.sleep(30)
        t = threading.Thread(target=_loop, daemon=True)
        t.start()


def _get_mqtt_credentials():
    opts = read_options()
    host = opts.get("mqtt_host", "").strip()
    if host:
        return (
            host,
            int(opts.get("mqtt_port", 1883)),
            opts.get("mqtt_user", ""),
            opts.get("mqtt_password", ""),
        )

    supervisor_token = os.environ.get("SUPERVISOR_TOKEN")
    if supervisor_token:
        try:
            req = urllib.request.Request(
                "http://supervisor/services/mqtt",
                headers={"Authorization": f"Bearer {supervisor_token}"},
            )
            with urllib.request.urlopen(req, timeout=5) as resp:
                data = json.loads(resp.read())
            return (
                data["host"],
                int(data.get("port", 1883)),
                data["username"],
                data["password"],
            )
        except Exception as e:
            log.warning("Supervisor MQTT-Abfrage fehlgeschlagen: %s", e)

    return None


def start_mqtt():
    global _mqtt_client
    opts = read_options()
    if not opts.get("mqtt_discovery", False):
        log.info("MQTT auto-discovery deaktiviert")
        return

    creds = _get_mqtt_credentials()
    if not creds:
        log.warning("MQTT-Zugangsdaten nicht verfügbar, MQTT wird nicht gestartet")
        return

    host, port, username, password = creds
    try:
        _mqtt_client = MQTTClient(host, port, username, password)
        _mqtt_client.start_state_loop()
        log.info("MQTT gestartet (%s:%s)", host, port)
    except Exception as e:
        log.warning("MQTT-Start fehlgeschlagen: %s", e)
        _mqtt_client = None


DASHBOARD_HTML = """\
<!DOCTYPE html>
<html lang="de">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Offsite Backup</title>
  <style>
    :root { --ok:#4CAF50; --err:#f44336; --run:#2196F3; --warn:#FF9800; }
    * { box-sizing: border-box; margin: 0; padding: 0; }
    body { font-family: -apple-system, sans-serif; background: #f0f2f5; color: #333; }
    header { background: #1976D2; color: #fff; padding: 1rem 1.5rem; display: flex; align-items: center; gap: .75rem; }
    header h1 { font-size: 1.2rem; font-weight: 600; }
    main { max-width: 960px; margin: 1.5rem auto; padding: 0 1rem; display: grid; gap: 1rem; }
    .card { background: #fff; border-radius: 8px; padding: 1.25rem; box-shadow: 0 1px 4px rgba(0,0,0,.08); }
    .card-header { display: flex; align-items: center; justify-content: space-between; margin-bottom: .75rem; }
    .card-header h2 { font-size: .95rem; font-weight: 600; color: #555; text-transform: uppercase; letter-spacing: .04em; }
    .btn-icon { background: none; border: 1px solid #ddd; color: #888; border-radius: 50%; width: 28px; height: 28px; padding: 0; display: flex; align-items: center; justify-content: center; cursor: pointer; font-size: 1rem; line-height: 1; transition: background .15s, color .15s; flex-shrink: 0; }
    .btn-icon:hover { background: #f0f0f0; color: #333; opacity: 1; }
    .row { display: flex; align-items: center; gap: .5rem; margin: .35rem 0; font-size: .9rem; }
    .label { color: #888; min-width: 110px; }
    .badge { padding: .2em .6em; border-radius: 4px; font-weight: 600; font-size: .82rem; }
    .badge-ok    { background: #e8f5e9; color: var(--ok); }
    .badge-failed { background: #ffebee; color: var(--err); }
    .badge-running { background: #e3f2fd; color: var(--run); }
    .badge-paused { background: #fff8e1; color: #8a6d00; }
    .badge-unbekannt { background: #f5f5f5; color: #999; }
    .actions { display: flex; gap: .5rem; flex-wrap: wrap; margin-top: .75rem; }
    button { border: none; padding: .55rem 1.2rem; border-radius: 6px; cursor: pointer; font-size: .88rem; font-weight: 500; transition: opacity .15s; }
    button:hover { opacity: .85; }
    .btn-primary { background: #1976D2; color: #fff; }
    .btn-success { background: #388E3C; color: #fff; }
    .btn-danger  { background: #c62828; color: #fff; }
    .btn-secondary { background: #eee; color: #333; }
    pre { background: #1a1a2e; color: #a0d0a0; padding: 1rem; border-radius: 6px; font-size: .78rem; line-height: 1.45; overflow: auto; max-height: 420px; white-space: pre-wrap; word-break: break-word; }
    .spinner { display: inline-block; width: 14px; height: 14px; border: 2px solid #ccc; border-top-color: var(--run); border-radius: 50%; animation: spin .8s linear infinite; vertical-align: middle; margin-right: 4px; }
    @keyframes spin { to { transform: rotate(360deg); } }
    code { background: #f5f5f5; padding: .1em .35em; border-radius: 3px; font-size: .85em; }
    #msg { position: fixed; bottom: 1.5rem; right: 1.5rem; background: #333; color: #fff; padding: .7rem 1.2rem; border-radius: 8px; display: none; font-size: .88rem; z-index: 999; }
  </style>
</head>
<body>
<header>
  <span style="font-size:1.5rem">&#9729;</span>
  <h1>Offsite Backup</h1>
</header>
<main>

  <!-- Karte 1: Status -->
  <div class="card" id="status-card">
    <div class="card-header"><h2>Status</h2></div>
    <div class="row"><span class="label">Letzter Lauf</span><span id="last-run">—</span></div>
    <div class="row"><span class="label">Ergebnis</span><span id="status-badge" class="badge">—</span></div>
    <div class="row" id="backup-running-row" style="display:none">
      <span class="label">L&auml;uft seit</span><span id="backup-running-since">—</span>
      <span style="margin-left:.5rem;color:#888;font-size:.85rem" id="backup-progress-label"></span>
    </div>
    <div class="row"><span class="label">ZFS-Storage</span><code id="nas-host">—</code></div>
    <div class="row"><span class="label">Zeitplan</span><code id="schedule">—</code></div>
    <div class="row"><span class="label">N&auml;chster Backup</span><span id="next-run">—</span></div>
    <div class="row"><span class="label">BackupPC</span><span id="recovery-status">—</span></div>
    <div class="actions">
      <button id="start-btn" class="btn-primary" onclick="triggerBackup()">&#9654; Backup jetzt starten</button>
      <button id="abort-btn" class="btn-danger" onclick="abortBackup()" style="display:none">&#9632; Backup abbrechen</button>
    </div>
  </div>


  <!-- Karte 2: Offsite (Hetzner) -->
  <div class="card" id="offsite-card">
    <div class="card-header">
      <h2>Offsite (Hetzner)</h2>
      <button class="btn-icon" onclick="loadOffsiteInfo(true)" title="Aktualisieren">&#8635;</button>
    </div>
    <div class="row"><span class="label">Belegung</span><span id="offsite-disk">&#8230;</span></div>
    <div class="row"><span class="label">Kopien</span><span id="offsite-snaps">&#8230;</span></div>
    <div id="offsite-snap-list" style="margin-top:.4rem;display:none">
      <table style="width:100%;font-size:.82rem;border-collapse:collapse" id="offsite-snap-table"></table>
    </div>
    <div class="actions" style="margin-top:.5rem">
      <button class="btn-secondary" id="offsite-toggle-btn" onclick="toggleSnapList()">&#9658; Snapshots anzeigen</button>
    </div>
  </div>

  <!-- Karte 3: BackupPC Recovery Umgebung -->
  <div class="card">
    <div class="card-header"><h2>BackupPC Recovery Umgebung</h2></div>
    <p style="font-size:.88rem;color:#666;margin-bottom:.75rem">
      Startet BackupPC via SSHFS (read-only) &mdash; Lesezugriff auf alle Sicherungen, keine neuen Backups.
    </p>
    <div class="actions">
      <button class="btn-success" onclick="triggerRecovery('start')">&#9654; BackupPC starten</button>
      <button class="btn-danger"  onclick="triggerRecovery('stop')">&#9632; BackupPC beenden</button>
      <button id="recovery-open-btn" class="btn-primary" onclick="openRecoveryUI()" style="display:none">&#10548; BackupPC UI öffnen</button>
    </div>
  </div>

  <!-- Karte 6: Offsite zurückholen -->
  <div class="card" id="restore-card">
    <div class="card-header">
      <h2>Offsite zur&#252;ckholen</h2>
      <button class="btn-icon" onclick="loadRestoreState(true)" title="Aktualisieren">&#8635;</button>
    </div>
    <div id="rs-block" style="display:none;padding:.6rem .75rem;background:#ffebee;color:#8e0000;border-radius:6px;font-size:.85rem;margin-bottom:.6rem"></div>
    <p style="font-size:.85rem;color:#666;margin-bottom:.6rem">
      Holt gesicherte Daten von der Storage Box zur&#252;ck &mdash; in eine <b>Nebenablage</b>
      (&#228;ndert nichts am Bestand; zum Pr&#252;fen oder um einzelne Dateien zu holen) oder an den
      <b>Originalort</b>: betroffene Dienste (BackupPC, PBS) werden gestoppt, vorher entsteht ein
      Sicherungs-Snapshot, danach werden die Dienste gestartet und gepr&#252;ft. Zur&#252;ckrollen ist
      jederzeit m&#246;glich. Bis eine Originalort-R&#252;ckholung vollst&#228;ndig ist, ist das Offsite-Backup gesperrt.
    </p>
    <div id="rs-new" style="padding:.75rem;background:#f9f9f9;border-radius:6px;display:grid;gap:.45rem;font-size:.88rem">
      <div class="row"><span class="label">Stand</span>
        <select id="rs-snap" style="border:1px solid #ddd;border-radius:4px;padding:.3rem .5rem;font-size:.88rem;flex:1">
          <option value="">Aktueller Stand (live)</option>
        </select>
      </div>
      <div><span class="label">Quellen</span><div id="rs-sources" style="margin-top:.25rem">Lade&#8230;</div></div>
      <div class="row"><span class="label">Ziel</span>
        <label style="margin-right:1rem"><input type="radio" name="rs-mode" value="side" checked> Nebenablage</label>
        <label><input type="radio" name="rs-mode" value="orig"> Originalort</label>
      </div>
      <div class="actions"><button class="btn-secondary" onclick="restorePreview()">Vorschau</button></div>
      <div id="rs-preview" style="display:none;font-size:.84rem"></div>
    </div>
    <div id="rs-run" style="display:none;margin-top:.75rem;padding:.75rem;background:#f0f8ff;border-radius:6px;font-size:.85rem">
      <div style="font-weight:600" id="rs-run-title"></div>
      <div style="color:#555;margin:.3rem 0" id="rs-run-progress"></div>
      <pre id="rs-run-log" style="max-height:220px;overflow-y:auto;background:#fff;padding:.5rem;border-radius:4px;font-size:.76rem;margin-top:.4rem"></pre>
      <div class="actions" style="margin-top:.5rem">
        <button class="btn-danger btn-sm" id="rs-abort-btn" onclick="restoreAbort()">&#9632; Abbrechen</button>
      </div>
    </div>
    <div id="rs-list" style="margin-top:.75rem;font-size:.84rem"></div>
    <details style="margin-top:.5rem;font-size:.84rem" ontoggle="if (this.open) loadRestoreLogs()">
      <summary style="cursor:pointer;color:#666">Protokolle</summary>
      <div id="rs-logs" style="margin-top:.4rem"></div>
      <pre id="rs-log-text" style="display:none;max-height:300px;overflow-y:auto;background:#fff;border:1px solid #eee;padding:.5rem;border-radius:4px;font-size:.76rem"></pre>
    </details>
  </div>

  <!-- Karte 5: PBS-Server wiederherstellen (Container aus vzdump) -->
  <div class="card" id="pbs-lxc-card">
    <div class="card-header">
      <h2>PBS-Server wiederherstellen</h2>
      <button class="btn-icon" onclick="loadPbsLxcDumps(true)" title="Aktualisieren">&#8635;</button>
    </div>
    <p style="font-size:.85rem;color:#666;margin-bottom:.75rem">
      Legt den PBS-Container aus einer vzdump-Sicherung neu an, die auf dem ZFS-Host liegt.
      Nach einem Totalverlust zuerst mit &bdquo;Offsite zur&#252;ckholen&ldquo; die vzdump-Ablage und den
      Datastore an den Originalort holen. Nur auf eine freie VMID; l&#228;uft der urspr&#252;ngliche PBS
      noch, wird der neue Container nicht gestartet (gleiche IP, gleicher Datastore).
    </p>
    <div id="pbs-lxc-dumps-container">
      <span style="color:#999;font-size:.88rem">Lade&#8230;</span>
    </div>
    <div id="pbs-lxc-form" style="display:none;margin-top:.75rem;padding:.75rem;background:#f9f9f9;border-radius:6px">
      <div style="font-size:.85rem;font-weight:600;margin-bottom:.5rem" id="pbs-lxc-selected-label"></div>
      <div style="display:grid;gap:.4rem">
        <div class="row"><span class="label">Ziel-VMID</span>
          <input id="pbs-lxc-vmid" type="number" style="border:1px solid #ddd;border-radius:4px;padding:.3rem .5rem;font-size:.88rem;flex:1" placeholder="freie VMID">
        </div>
        <div class="row"><span class="label">Storage (Root-Disk)</span>
          <input id="pbs-lxc-os-storage" type="text" style="border:1px solid #ddd;border-radius:4px;padding:.3rem .5rem;font-size:.88rem;flex:1" placeholder="local-lvm">
        </div>
      </div>
      <div class="actions" style="margin-top:.6rem">
        <button class="btn-success" onclick="startPbsLxcRestore()">&#9654; Wiederherstellen</button>
        <button class="btn-secondary" onclick="closePbsLxcForm()">&#10005; Abbrechen</button>
      </div>
    </div>
    <div id="pbs-lxc-status" style="display:none;margin-top:.75rem;padding:.75rem;background:#f0f8ff;border-radius:6px;font-size:.85rem">
      <div style="font-weight:600" id="pbs-lxc-status-title"></div>
      <div style="color:#555;margin:.3rem 0" id="pbs-lxc-status-msg"></div>
      <pre id="pbs-lxc-log" style="max-height:200px;overflow-y:auto;background:#fff;padding:.5rem;border-radius:4px;font-size:.78rem;margin-top:.4rem"></pre>
      <div class="actions" style="margin-top:.5rem">
        <button class="btn-secondary btn-sm" onclick="loadPbsLxcStatus(true)">&#8635; Status aktualisieren</button>
        <button class="btn-primary btn-sm" onclick="resetPbsLxcStatus()" id="pbs-lxc-reset-btn" style="display:none">&#10006; Zur&#252;cksetzen</button>
      </div>
    </div>
  </div>

  <!-- Karte 6: PBS-Pruefumgebung auf der Offsite-Kopie -->
  <div class="card" id="pbs-env-card">
    <div class="card-header">
      <h2>PBS-Pr&#252;fumgebung (Offsite-Kopie)</h2>
      <button class="btn-icon" onclick="loadPbsEnv(true)" title="Aktualisieren">&#8635;</button>
    </div>
    <p style="font-size:.85rem;color:#666;margin-bottom:.6rem">
      Startet einen tempor&#228;ren PBS (Container 9901) auf der Offsite-Kopie des Datenspeichers &ndash;
      vorher mit &bdquo;Offsite zur&#252;ckholen&ldquo; den PBS-Datenspeicher in eine <b>Nebenablage</b> holen.
      Der Pr&#252;f-PBS liest nur (Datenspeicher schreibgesch&#252;tzt, keine Jobs), seine Adresse kommt per DHCP.
      In Proxmox erscheint er als Speicher <b>PBS-OFFSITE</b>: Sicherungen durchsehen und auf eine <b>freie</b>
      VMID wiederherstellen. &bdquo;Alle Sicherungen pr&#252;fen&ldquo; liest jeden Chunk der Kopie.
      Beenden entfernt Speicher und Container; die Nebenablage bleibt bis zum Aufr&#228;umen.
    </p>
    <div id="pe-body" style="font-size:.86rem">Lade&#8230;</div>
    <details style="margin-top:.5rem;font-size:.84rem">
      <summary style="cursor:pointer;color:#666">Protokoll</summary>
      <pre id="pe-log" style="max-height:260px;overflow-y:auto;background:#fff;border:1px solid #eee;padding:.5rem;border-radius:4px;font-size:.76rem"></pre>
    </details>
  </div>

  <!-- Karte 4: Log -->
  <div class="card">
    <div class="card-header">
      <h2>Log (letzte 100 Zeilen)</h2>
      <button class="btn-icon" onclick="loadLog(true)" title="Log aktualisieren">&#8635;</button>
    </div>
    <pre id="log-content">Lade...</pre>
  </div>

</main>
<div id="msg"></div>

<script>
const base = "__INGRESS_PATH__";


function showMsg(text, dur=3000) {
  const el = document.getElementById('msg');
  el.textContent = text;
  el.style.display = 'block';
  clearTimeout(el._t);
  el._t = setTimeout(() => el.style.display = 'none', dur);
}

function fmtDate(iso) {
  if (!iso) return '\u2014';
  const d = new Date(iso);
  if (isNaN(d)) return iso;
  return d.toLocaleString('de-DE', {day:'2-digit', month:'2-digit', year:'numeric', hour:'2-digit', minute:'2-digit'});
}

function statusBadgeClass(s) {
  const map = { success:'ok', failed:'failed', paused:'paused', running:'running', unbekannt:'unbekannt' };
  return 'badge badge-' + (map[s] || 'unbekannt');
}

async function loadStatus() {
  try {
    const [s, o] = await Promise.all([
      fetch(base + '/api/status').then(r => r.json()),
      fetch(base + '/api/options').then(r => r.json()),
    ]);
    const el = id => document.getElementById(id);
    el('last-run').textContent = fmtDate(s.last_run);
    const badge = el('status-badge');

    if (s.backup_running) {
      badge.textContent = 'l\u00e4uft';
      badge.className = 'badge badge-running';
      const row = el('backup-running-row');
      if (row) row.style.display = 'flex';
      const since = el('backup-running-since');
      if (since) since.innerHTML = '<span class="spinner"></span>' + fmtDate(s.backup_started_at);
      const prog = el('backup-progress-label');
      if (prog) prog.textContent = s.progress || '';
      const sb = el('start-btn'); if (sb) sb.style.display = 'none';
      const ab = el('abort-btn');
      if (ab) { ab.style.display = 'inline-block'; ab.textContent = '■ Backup abbrechen'; }
    } else {
      badge.textContent = s.status || '\u2014';
      badge.className = statusBadgeClass(s.status);
      const row = el('backup-running-row');
      if (row) row.style.display = 'none';
      const sb = el('start-btn'); if (sb) sb.style.display = 'inline-block';
      const ab = el('abort-btn');
      if (ab) {
        // Etappen-Modus pausiert: Fortsetzung steht aus und muss abbrechbar sein.
        ab.style.display = s.catchup_pending ? 'inline-block' : 'none';
        ab.textContent = s.catchup_pending ? '■ Etappen-Modus beenden' : '■ Backup abbrechen';
      }
      if (s.catchup_pending) {
        badge.textContent = 'pausiert';
        badge.title = s.progress || '';
      } else {
        badge.title = '';
      }
    }

    el('nas-host').textContent = o.zfs_storage_host || '?';
    el('schedule').textContent = o.backup_schedule || '?';
    el('next-run').textContent = fmtDate(s.next_run);

    const rec = el('recovery-status');
    const openBtn = el('recovery-open-btn');
    if (s.recovery_running) {
      rec.innerHTML = '<span class="badge badge-running"><span class="spinner"></span>l\u00e4uft</span>';
      const port = o.backuppc_port || 8080;
      openBtn.dataset.url = `http://${location.hostname}:${port}/BackupPC_Admin`;
      openBtn.style.display = 'inline-block';
    } else {
      rec.innerHTML = '<span class="badge badge-unbekannt">inaktiv</span>';
      openBtn.style.display = 'none';
    }
  } catch(e) { console.error('loadStatus Fehler:', e); }
}

async function loadLog(showFeedback=false) {
  try {
    const d = await fetch(base + '/api/log').then(r => r.json());
    const pre = document.getElementById('log-content');
    const atBottom = pre.scrollHeight - pre.scrollTop - pre.clientHeight < 60;
    pre.textContent = d.lines.join('') || '(kein Log)';
    if (atBottom) pre.scrollTop = pre.scrollHeight;
    if (showFeedback) showMsg('Log aktualisiert', 1500);
  } catch(e) { document.getElementById('log-content').textContent = 'Fehler beim Laden: ' + e; }
}

async function triggerBackup() {
  if (!confirm('Backup jetzt manuell starten?')) return;
  const d = await fetch(base + '/api/backup', {method:'POST'}).then(r => r.json());
  showMsg(d.message, 4000);
  setTimeout(loadStatus, 1000);
}

async function abortBackup() {
  if (!confirm('Laufendes Backup abbrechen?\\n\\nDer SSH-Prozess zur NAS wird beendet.')) return;
  const d = await fetch(base + '/api/backup/abort', {method:'POST'}).then(r => r.json());
  showMsg(d.message, 5000);
  setTimeout(loadStatus, 1500);
}

async function triggerRecovery(action) {
  const label = action === 'start' ? 'starten' : 'beenden';
  if (!confirm(`BackupPC Recovery Umgebung ${label}?`)) return;
  const body = action === 'start' ? {snapshot_name: ''} : {};
  const d = await fetch(base + `/api/recovery/${action}`, {
    method: 'POST',
    headers: {'Content-Type': 'application/json'},
    body: JSON.stringify(body),
  }).then(r => r.json());
  showMsg(d.message, 4000);
  setTimeout(loadStatus, 2000);
}

async function loadOffsiteInfo(showFeedback) {
  if (showFeedback === undefined) showFeedback = false;
  try {
    const d = await fetch(base + '/api/offsite_info').then(r => r.json());
    const diskEl = document.getElementById('offsite-disk');
    const snapsEl = document.getElementById('offsite-snaps');
    if (d.error) { if (diskEl) diskEl.textContent = 'Fehler: ' + d.error; return; }
    if (diskEl) {
      const used  = d.disk_used_gb  != null ? d.disk_used_gb  + ' GB' : '?';
      const total = d.disk_quota_gb != null ? d.disk_quota_gb + ' GB' : '?';
      const pct   = d.disk_pct      != null ? ' (' + d.disk_pct + ' %)' : '';
      diskEl.textContent = used + ' / ' + total + pct;
    }
    if (snapsEl) {
      const keep = d.snapshot_keep  != null ? d.snapshot_keep  : '?';
      const cnt  = d.snapshot_count != null ? d.snapshot_count : '?';
      snapsEl.textContent = cnt + ' / ' + keep + ' (konfiguriert)';
    }
    const tbl = document.getElementById('offsite-snap-table');
    if (tbl) {
      tbl.innerHTML = '';
      (d.snapshots || []).forEach(function(s) {
        var tr = document.createElement('tr');
        var created = s.created
          ? new Date(s.created).toLocaleString('de-DE', {day:'2-digit', month:'2-digit', year:'numeric', hour:'2-digit', minute:'2-digit'})
          : '&mdash;';
        tr.innerHTML = '<td style="padding:.15rem .4rem;color:#888;white-space:nowrap">' + created + '</td>'
                     + '<td style="padding:.15rem .4rem">' + (s.description || s.name || '&mdash;') + '</td>';
        tbl.appendChild(tr);
      });
    }
    // Stand-Auswahl fuer "Offsite zurueckholen" befuellen (Wert = Snapshot-Name
    // auf der Storage Box, Anzeige = Beschreibung + Datum)
    const rsSnapSel = document.getElementById('rs-snap');
    if (rsSnapSel && d.snapshots && d.snapshots.length) {
      const keep = rsSnapSel.value;
      while (rsSnapSel.options.length > 1) rsSnapSel.remove(1);
      d.snapshots.forEach(function(s) {
        if (!s.name) return;
        const opt = document.createElement('option');
        opt.value = s.name;
        opt.textContent = (s.description || s.name) + (s.created ? ' (' + s.created.slice(0, 10) + ')' : '');
        rsSnapSel.appendChild(opt);
      });
      rsSnapSel.value = keep;
    }
    if (showFeedback) showMsg('Aktualisiert', 1500);
  } catch(e) { console.error('loadOffsiteInfo:', e); }
}

function toggleSnapList() {
  var div = document.getElementById('offsite-snap-list');
  var btn = document.getElementById('offsite-toggle-btn');
  if (!div || !btn) return;
  var visible = div.style.display !== 'none';
  div.style.display = visible ? 'none' : 'block';
  btn.innerHTML = visible ? '&#9658; Snapshots anzeigen' : '&#9660; Snapshots verbergen';
}

function openRecoveryUI() {
  const url = document.getElementById('recovery-open-btn').dataset.url;
  if (url) window.open(url, '_blank');
}

// ── PBS-Server wiederherstellen (Container aus vzdump) ──────────────────────
let _pbsLxcSelected = null;
let _pbsLxcPollTimer = null;

function esc(t) {
  return String(t == null ? '' : t).replace(/[&<>"']/g, c => ({'&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;'}[c]));
}

async function rsPost(path, body) {
  try {
    const resp = await fetch(base + path, {method: 'POST', headers: {'Content-Type': 'application/json'}, body: JSON.stringify(body || {})});
    return await resp.json();
  } catch (e) {
    return {ok: false, message: e.message};
  }
}

async function loadPbsLxcDumps(force) {
  const container = document.getElementById('pbs-lxc-dumps-container');
  container.innerHTML = '<span style="color:#999;font-size:.88rem">Lade&#8230;</span>';
  try {
    const d = await fetch(base + '/api/recovery/pbs_lxc/dumps').then(r => r.json());
    if (d.error) { container.innerHTML = `<span style="color:#c62828">${esc(d.error)}</span>`; return; }
    const dumps = d.dumps || [];
    if (!dumps.length) { container.innerHTML = '<span style="color:#999;font-size:.88rem">Keine vzdump-Dateien in der Ablage.</span>'; return; }
    let html = '<table style="width:100%;border-collapse:collapse;font-size:.83rem">';
    html += '<tr style="background:#f5f5f5"><th style="text-align:left;padding:.3rem .4rem">Datei</th><th style="text-align:right;padding:.3rem .4rem">VMID</th><th style="text-align:right;padding:.3rem .4rem">Gr&#246;&#223;e</th><th style="text-align:right;padding:.3rem .4rem">Datum</th><th></th></tr>';
    dumps.forEach((x, i) => {
      html += `<tr style="border-top:1px solid #eee">
        <td style="padding:.3rem .4rem;font-family:monospace">${esc(x.filename)}</td>
        <td style="text-align:right;padding:.3rem .4rem">${esc(x.vmid)}</td>
        <td style="text-align:right;padding:.3rem .4rem">${esc(x.size_gb)} GB</td>
        <td style="text-align:right;padding:.3rem .4rem">${esc(x.date_str)}</td>
        <td style="padding:.3rem .4rem"><button class="btn-secondary" style="padding:.2rem .5rem;font-size:.8rem" onclick="selectPbsLxcDump(${i})">Ausw&#228;hlen</button></td>
      </tr>`;
    });
    html += '</table>';
    container.innerHTML = html;
    container._dumps = dumps;
    loadPbsLxcStatus(false);
  } catch (e) {
    container.innerHTML = `<span style="color:#c62828">Fehler: ${esc(e.message)}</span>`;
  }
}

function selectPbsLxcDump(i) {
  const dumps = document.getElementById('pbs-lxc-dumps-container')._dumps || [];
  const dump = dumps[i];
  if (!dump) return;
  _pbsLxcSelected = dump;
  document.getElementById('pbs-lxc-selected-label').textContent =
    'Ausgewählt: ' + dump.filename + ' (' + dump.size_gb + ' GB, ' + dump.date_str + ')';
  const storEl = document.getElementById('pbs-lxc-os-storage');
  if (!storEl.value) storEl.value = (window._opts && window._opts.pbs_lxc_os_storage) || 'local-lvm';
  document.getElementById('pbs-lxc-vmid').value = '';
  document.getElementById('pbs-lxc-form').style.display = '';
}

function closePbsLxcForm() {
  _pbsLxcSelected = null;
  document.getElementById('pbs-lxc-form').style.display = 'none';
}

async function startPbsLxcRestore() {
  if (!_pbsLxcSelected) return;
  const vmid = document.getElementById('pbs-lxc-vmid').value.trim();
  const storage = document.getElementById('pbs-lxc-os-storage').value.trim();
  if (!vmid || !storage) { showMsg('Bitte VMID und Storage angeben'); return; }
  if (!confirm('PBS-Container aus ' + _pbsLxcSelected.filename + ' als VMID ' + vmid + ' anlegen? Die VMID muss frei sein (wird geprüft).')) return;
  const file = _pbsLxcSelected.filename;
  closePbsLxcForm();
  const d = await rsPost('/api/recovery/pbs_lxc/start', {vzdump_file: file, target_vmid: parseInt(vmid, 10), os_storage: storage});
  if (!d.ok) { showMsg('Fehler: ' + d.message, 8000); return; }
  showMsg(d.message);
  loadPbsLxcStatus(true);
  _startPbsLxcPoll();
}

async function loadPbsLxcStatus(force) {
  try {
    const d = await fetch(base + '/api/recovery/pbs_lxc/status').then(r => r.json());
    const statusEl = document.getElementById('pbs-lxc-status');
    if (d.status === 'idle') { statusEl.style.display = 'none'; return; }
    statusEl.style.display = '';
    const icons = {running: '⏳', done: '✅', error: '❌'};
    document.getElementById('pbs-lxc-status-title').textContent = (icons[d.status] || '') + ' ' + (d.step || d.status);
    const msgEl = document.getElementById('pbs-lxc-status-msg');
    if (d.error) msgEl.innerHTML = `<span style="color:#c62828">${esc(d.error)}</span>`;
    else msgEl.textContent = d.msg || '';
    const logEl = document.getElementById('pbs-lxc-log');
    if (d.log_tail) { logEl.textContent = d.log_tail; logEl.scrollTop = logEl.scrollHeight; }
    document.getElementById('pbs-lxc-reset-btn').style.display = (d.status !== 'running') ? '' : 'none';
    if (d.status === 'running') _startPbsLxcPoll(); else _stopPbsLxcPoll();
  } catch (e) { /* ignore */ }
}

function resetPbsLxcStatus() {
  rsPost('/api/recovery/pbs_lxc/reset', {});
  document.getElementById('pbs-lxc-status').style.display = 'none';
}

function _startPbsLxcPoll() {
  if (_pbsLxcPollTimer) return;
  _pbsLxcPollTimer = setInterval(() => loadPbsLxcStatus(false), 10000);
}
function _stopPbsLxcPoll() {
  if (_pbsLxcPollTimer) { clearInterval(_pbsLxcPollTimer); _pbsLxcPollTimer = null; }
}

// ── Offsite zurückholen ─────────────────────────────────────────────────────
let _rsState = null;
let _rsPreview = null;
let _rsTimer = null;

function rsIdDate(id) {
  const s = String(id || '');
  if (s.length < 13 || s[8] !== '-') return s;
  return s.slice(6, 8) + '.' + s.slice(4, 6) + '.' + s.slice(0, 4) + ' ' + s.slice(9, 11) + ':' + s.slice(11, 13);
}

async function loadRestoreSources() {
  const el = document.getElementById('rs-sources');
  try {
    const d = await fetch(base + '/api/restore/sources').then(r => r.json());
    const src = d.sources || [];
    if (!src.length) { el.textContent = 'Keine Quellen konfiguriert'; return; }
    el.innerHTML = src.map(s => `<label style="display:block;margin:.1rem 0"><input type="checkbox" class="rs-src" value="${esc(s.dest)}"> <code>${esc(s.dest)}</code></label>`).join('');
  } catch (e) { el.textContent = 'Fehler: ' + e.message; }
}

async function restorePreview() {
  const dests = Array.from(document.querySelectorAll('.rs-src:checked')).map(e => e.value);
  const mode = (document.querySelector('input[name=rs-mode]:checked') || {}).value || 'side';
  const snapshot = document.getElementById('rs-snap').value;
  if (!dests.length) { showMsg('Bitte mindestens eine Quelle wählen'); return; }
  const box = document.getElementById('rs-preview');
  box.style.display = '';
  box.textContent = 'Prüfe den Bestand auf dem ZFS-Host …';
  _rsPreview = null;
  const d = await rsPost('/api/restore/preview', {sources: dests, snapshot: snapshot, mode: mode});
  if (!d.ok) { box.innerHTML = `<span style="color:#c62828">${esc(d.message)}</span>`; return; }
  _rsPreview = {dests: dests, snapshot: snapshot, mode: mode};
  const where = mode === 'side' ? 'Nebenablage' : 'Originalort';
  let h = `<table style="width:100%;border-collapse:collapse;margin:.3rem 0"><tr style="background:#f0f0f0"><th style="text-align:left;padding:.25rem .4rem">Quelle</th><th style="text-align:left;padding:.25rem .4rem">${where}</th><th style="text-align:left;padding:.25rem .4rem">Dienst</th><th style="text-align:left;padding:.25rem .4rem">Eigentümer</th><th style="text-align:right;padding:.25rem .4rem">Größe</th></tr>`;
  for (const r of d.rows) {
    h += `<tr style="border-top:1px solid #eee"><td style="padding:.25rem .4rem"><code>${esc(r.dest)}</code></td>`
       + `<td style="padding:.25rem .4rem"><code>${esc(mode === 'side' ? r.side : r.target)}</code></td>`
       + `<td style="padding:.25rem .4rem">${esc(mode === 'orig' && r.service ? r.service + ' – wird gestoppt' : (r.service || '–'))}</td>`
       + `<td style="padding:.25rem .4rem">${esc(r.owner || '?')}</td>`
       + `<td style="text-align:right;padding:.25rem .4rem">${r.size_gb != null ? esc(r.size_gb) + ' GB' : '?'}</td></tr>`;
  }
  h += '</table>';
  if (d.notes && d.notes.length) h += '<ul style="margin:.3rem 0 .3rem 1.2rem;color:#666">' + d.notes.map(n => `<li>${esc(n)}</li>`).join('') + '</ul>';
  if (d.problems && d.problems.length) {
    h += '<div style="color:#c62828"><b>Kann nicht starten:</b><ul style="margin-left:1.2rem">' + d.problems.map(n => `<li>${esc(n)}</li>`).join('') + '</ul></div>';
  } else if (mode === 'orig') {
    h += `<div style="margin-top:.4rem;padding:.5rem;background:#fff3f3;border-radius:4px">Überschreibt den Originalort mit dem gewählten Stand der Storage Box (genauer Spiegel: neuere Dateien dort werden entfernt). Vorher entsteht ein Sicherungs-Snapshot. Zum Bestätigen <b>ÜBERSCHREIBEN</b> eingeben:<br>`
       + `<input id="rs-confirm" type="text" autocomplete="off" style="margin-top:.3rem;border:1px solid #ddd;border-radius:4px;padding:.3rem .5rem"> `
       + `<button class="btn-danger" onclick="restoreStart()">Zurückholen</button></div>`;
  } else {
    h += '<div class="actions" style="margin-top:.4rem"><button class="btn-success" onclick="restoreStart()">&#9654; In Nebenablage zurückholen</button></div>';
  }
  box.innerHTML = h;
}

async function restoreStart() {
  if (!_rsPreview) return;
  const action = _rsPreview.mode === 'orig' ? 'box-orig' : 'box-side';
  const word = (document.getElementById('rs-confirm') || {}).value || '';
  if (action === 'box-side' && !confirm('In die Nebenablage zurückholen? Der Bestand bleibt unverändert.')) return;
  const d = await rsPost('/api/restore/start', {action: action, sources: _rsPreview.dests, snapshot: _rsPreview.snapshot, confirm: word});
  showMsg(d.message || 'Fehler', d.ok ? 4000 : 9000);
  if (d.ok) {
    document.getElementById('rs-preview').style.display = 'none';
    _rsPreview = null;
    loadRestoreState(true);
  }
}

async function restoreAction(action, id) {
  const st = _rsState || {};
  const label = (st.labels || {})[action] || action;
  const need = (st.confirm || {})[action];
  let word = '';
  if (need) {
    word = prompt(`${label} – Rückholung vom ${rsIdDate(id)}. Zum Bestätigen ${need} eingeben:`);
    if (word === null) return;
  } else if (!confirm(`${label} – Rückholung vom ${rsIdDate(id)} starten?`)) {
    return;
  }
  const d = await rsPost('/api/restore/start', {action: action, id: id, confirm: word});
  showMsg(d.message || 'Fehler', d.ok ? 4000 : 9000);
  loadRestoreState(true);
}

async function restoreUnblock(id) {
  const word = prompt(`Backup-Sperre der Rückholung vom ${rsIdDate(id)} aufheben? Danach spiegelt das nächste Offsite-Backup den jetzigen Stand zur Storage Box. Zum Bestätigen FREIGEBEN eingeben:`);
  if (word === null) return;
  const d = await rsPost('/api/restore/unblock', {id: id, confirm: word});
  showMsg(d.message || 'Fehler', d.ok ? 4000 : 9000);
  loadRestoreState(true);
}

async function restoreAbort() {
  if (!confirm('Laufende Rückholung abbrechen? Bei einer Rückholung an den Originalort bleiben die Dienste gestoppt und die Backup-Sperre bestehen; danach fortsetzen oder zurückrollen.')) return;
  const d = await rsPost('/api/restore/abort', {});
  showMsg(d.message || 'Fehler', d.ok ? 4000 : 9000);
  loadRestoreState(true);
}

function rsButton(cls, text, onclick) {
  return `<button class="${cls} btn-sm" style="margin:.15rem .25rem .15rem 0" onclick="${onclick}">${text}</button>`;
}

async function loadRestoreState(force) {
  let d;
  try {
    d = await fetch(base + '/api/restore/state' + (force ? '?force=1' : '')).then(r => r.json());
  } catch (e) { return; }
  _rsState = d;
  const list = document.getElementById('rs-list');
  const blk = document.getElementById('rs-block');
  const run = document.getElementById('rs-run');
  if (!d.reachable) { list.textContent = 'ZFS-Host nicht erreichbar.'; return; }
  if (d.block) {
    blk.style.display = '';
    blk.innerHTML = `<b>Offsite-Backup gesperrt:</b> die Rückholung vom ${esc(rsIdDate(d.block.split(' ')[0]))} an den Originalort ist nicht vollständig. Fortsetzen oder zurückrollen.`;
  } else {
    blk.style.display = 'none';
  }
  if (d.run) {
    run.style.display = '';
    let t = (d.running ? '⏳ ' : '') + (d.run.label || 'Rückholung') + ' – ' + rsIdDate(d.run.id);
    if (d.class === 'stalled') t += ` – seit ${Math.round((d.run.age || 0) / 60)} min keine Ausgabe`;
    document.getElementById('rs-run-title').textContent = t;
    document.getElementById('rs-run-progress').textContent = d.run.progress || '';
    const lg = document.getElementById('rs-run-log');
    lg.textContent = d.run.log_tail || '';
    lg.scrollTop = lg.scrollHeight;
    document.getElementById('rs-abort-btn').style.display = d.running ? '' : 'none';
  } else {
    run.style.display = 'none';
  }
  document.getElementById('rs-new').style.display = (d.running || d.backup_running) ? 'none' : 'grid';
  if (d.running) { if (!_rsTimer) _rsTimer = setInterval(() => loadRestoreState(false), 10000); }
  else if (_rsTimer) { clearInterval(_rsTimer); _rsTimer = null; }

  const rs = d.restores || [];
  if (!rs.length) { list.innerHTML = d.backup_running ? '<span style="color:#999">Offsite-Backup läuft – Rückholung erst danach.</span>' : ''; return; }
  let h = '<div style="font-weight:600;color:#555;margin-bottom:.3rem">Bisherige Rückholungen</div>';
  for (const r of rs) {
    const last = r.last || null;
    const okTxt = last ? (String(last.rc) === '0' ? '<span class="badge badge-ok">ok</span>' : '<span class="badge badge-failed">rc ' + esc(last.rc) + '</span>') : '<span class="badge badge-unbekannt">–</span>';
    let btns = '';
    const envUses = !!(d.pbs_env && (d.pbs_env.id === r.id || d.pbs_env.id === '?'));
    if (!d.running && !d.backup_running) {
      if (last && String(last.rc) !== '0' && last.action !== 'cleanup' && !(envUses && ['box-side', 'side-orig'].includes(last.action)))
        btns += rsButton('btn-primary', 'Fortsetzen', `restoreAction('${esc(last.action)}','${esc(r.id)}')`);
      if (r.side_complete && r.side_exists && !envUses)
        btns += rsButton('btn-danger', 'Umschalten', `restoreAction('side-orig','${esc(r.id)}')`);
      if (r.snapshots && r.snapshots.length)
        btns += rsButton('btn-secondary', 'Zurückrollen', `restoreAction('undo','${esc(r.id)}')`);
      if (r.blocked)
        btns += rsButton('btn-secondary', 'Sperre aufheben', `restoreUnblock('${esc(r.id)}')`);
      else if (!envUses)
        btns += rsButton('btn-secondary', 'Aufräumen', `restoreAction('cleanup','${esc(r.id)}')`);
    }
    const extra = [];
    if (r.side_exists) extra.push('Nebenablage ' + (r.side_used / 1024 ** 3).toFixed(1) + ' GB' + (r.side_complete ? '' : ' (unvollständig)'));
    if (r.snapshots && r.snapshots.length) extra.push(r.snapshots.length + ' Sicherungs-Snapshot(s)');
    if (r.blocked) extra.push('<b style="color:#c62828">sperrt das Backup</b>');
    if (envUses) extra.push('<b>von der PBS-Prüfumgebung benutzt</b>');
    h += `<div style="border-top:1px solid #eee;padding:.4rem 0">`
       + `<div><b>${esc(rsIdDate(r.id))}</b> · Stand ${esc(r.snapshot || 'live')} · ${okTxt} ${last ? esc((d.labels || {})[last.action] || last.action) : ''}</div>`
       + `<div style="color:#666">${(r.items || []).map(i => '<code>' + esc(i.dest) + '</code>').join(', ')}</div>`
       + (last && last.msg ? `<div style="color:#666">${esc(last.msg)}</div>` : '')
       + (extra.length ? `<div style="color:#666">${extra.join(' · ')}</div>` : '')
       + `<div>${btns}</div></div>`;
  }
  list.innerHTML = h;
}

let _peTimer = null;
let _peCands = [];
function peBox(color, html) {
  return `<div style="padding:.5rem .7rem;background:${color};border-radius:6px;margin-bottom:.5rem">${html}</div>`;
}
async function loadPbsEnv(force) {
  const body = document.getElementById('pe-body');
  let d;
  try {
    d = await fetch(base + '/api/pbs_env/state' + (force ? '?force=1' : '')).then(r => r.json());
  } catch (e) { body.textContent = 'Fehler: ' + e.message; return; }
  const env = d.env || {}, st = env.state || null, op = d.op || {};
  const lg = document.getElementById('pe-log');
  lg.textContent = d.log_tail || ''; lg.scrollTop = lg.scrollHeight;
  let h = '';
  if (d.busy) h += peBox('#f0f8ff', '&#8987; ' + esc(op.op) + ' l&#228;uft &hellip;');
  else if (op.status === 'error') h += peBox('#ffebee', '<b>' + esc(op.op) + ' fehlgeschlagen:</b> ' + esc(op.msg));
  else if (op.status === 'done' && op.msg) h += peBox('#e8f5e9', esc(op.msg));
  if (env.ok === false && !st) h += peBox('#fff8e1', 'Zustand nicht abrufbar: ' + esc(env.msg));
  let verifyRunning = false;
  if (st && st.phase) {
    const rows = [];
    rows.push(['Nebenablage', esc(rsIdDate(st.id)) + ' <code>' + esc(st.side) + '</code>']);
    rows.push(['Zustand', st.phase === 'laeuft' ? '<span class="badge badge-ok">l&#228;uft</span>' : esc(st.phase)
               + (env.ct ? ' &middot; Container ' + esc(d.vmid) + ': ' + esc(env.ct) : '')]);
    if (st.url) rows.push(['PBS-Oberfl&#228;che', `<a href="${esc(st.url)}" target="_blank" rel="noopener">${esc(st.url)}</a> (Anmeldung wie beim echten PBS)`]);
    rows.push(['PVE-Speicher', '<b>' + esc(env.storage_name || d.storage) + '</b> ' + esc(env.storage || '')
               + (st.namespace ? ' &middot; Namespace ' + esc(st.namespace) : '')]);
    if (st.counts) rows.push(['Sicherungen', Object.entries(st.counts).map(([k, v]) => esc(k || 'Wurzel') + ': ' + esc(v)).join(', ')]);
    if (st.verify_upid) {
      const v = env.verify || {};
      let t;
      if (v.status === 'running') { verifyRunning = true; t = '&#8987; l&#228;uft'; }
      else if (v.status === 'stopped') t = v.exitstatus === 'OK' ? '<span class="badge badge-ok">ohne Fehler</span>' : '<span class="badge badge-failed">' + esc(v.exitstatus || 'Fehler') + '</span>';
      else t = 'unbekannt';
      const tail = (env.verify_tail || '').trim().split('\\n').slice(-2).join(' &middot; ');
      rows.push(['Pr&#252;fung', t + (tail ? '<div style="color:#666;font-size:.8rem">' + esc(tail) + '</div>' : '')]);
    }
    h += '<div style="display:grid;gap:.3rem">' + rows.map(r => `<div class="row"><span class="label">${r[0]}</span><span>${r[1]}</span></div>`).join('') + '</div>';
    h += '<div class="actions" style="margin-top:.6rem">';
    if (st.phase === 'laeuft' && !d.busy && !verifyRunning) h += rsButton('btn-primary', 'Alle Sicherungen pr&#252;fen', 'pbsEnvVerify()');
    if (!d.busy) h += rsButton('btn-danger', 'Beenden', 'pbsEnvStop()');
    h += '</div>';
  } else if (!d.busy) {
    _peCands = d.candidates || [];
    if (!_peCands.length) {
      h += '<div style="color:#666">Keine vollst&#228;ndige PBS-Nebenablage. Zuerst unter &bdquo;Offsite zur&#252;ckholen&ldquo; den PBS-Datenspeicher in eine Nebenablage holen.</div>';
    } else {
      h += '<div class="row"><span class="label">Nebenablage</span><select id="pe-cand" style="border:1px solid #ddd;border-radius:4px;padding:.3rem .5rem;font-size:.88rem;flex:1">'
         + _peCands.map((c, i) => `<option value="${i}">${esc(rsIdDate(c.id))} · Stand ${esc(c.snapshot || 'live')} · ${esc(c.dest)} (${(c.side_used / 1024 ** 3).toFixed(0)} GB)</option>`).join('')
         + '</select></div>';
      h += '<div style="color:#666;margin:.3rem 0">Container aus: ' + (d.dump ? '<code>' + esc(d.dump.filename) + '</code>' : '<b>keine vzdump-Sicherung des PBS gefunden</b>') + '</div>';
      if (d.restore_running) h += '<div style="color:#666">Eine R&#252;ckholung l&#228;uft &ndash; Start erst danach.</div>';
      else if (d.dump) h += '<div class="actions">' + rsButton('btn-success', '&#9654; Pr&#252;fumgebung starten', 'pbsEnvStart()') + '</div>';
    }
  }
  body.innerHTML = h;
  if (d.busy || verifyRunning) { if (!_peTimer) _peTimer = setInterval(() => loadPbsEnv(false), 15000); }
  else if (_peTimer) { clearInterval(_peTimer); _peTimer = null; }
}
async function pbsEnvStart() {
  const c = _peCands[parseInt(document.getElementById('pe-cand').value, 10)];
  if (!c) return;
  if (!confirm('PBS-Prüfumgebung auf der Nebenablage vom ' + rsIdDate(c.id) + ' starten?\\n\\nLegt Container 9901 und den PVE-Speicher PBS-OFFSITE an. Der echte PBS bleibt unberührt.')) return;
  const r = await rsPost('/api/pbs_env/start', {id: c.id, side: c.side});
  alert(r.message || (r.ok ? 'gestartet' : 'Fehler'));
  loadPbsEnv(true);
}
async function pbsEnvVerify() {
  if (!confirm('Alle Sicherungen der Offsite-Kopie prüfen?\\n\\nLiest jeden Chunk der Nebenablage – das dauert Stunden. Der Prüf-PBS bleibt dabei nutzbar.')) return;
  const r = await rsPost('/api/pbs_env/verify', {});
  alert(r.message || (r.ok ? 'gestartet' : 'Fehler'));
  loadPbsEnv(true);
}
async function pbsEnvStop() {
  if (!confirm('Prüfumgebung beenden?\\n\\nEntfernt den PVE-Speicher PBS-OFFSITE und löscht Container 9901. Wiederherstellungen aus PBS-OFFSITE vorher abschließen. Die Nebenablage bleibt.')) return;
  const r = await rsPost('/api/pbs_env/stop', {});
  alert(r.message || (r.ok ? 'wird beendet' : 'Fehler'));
  loadPbsEnv(true);
}

async function loadRestoreLogs() {
  const el = document.getElementById('rs-logs');
  try {
    const d = await fetch(base + '/api/restore/logs').then(r => r.json());
    const names = d.logs || [];
    if (!names.length) { el.textContent = 'Noch keine Protokolle.'; return; }
    el.innerHTML = names.slice(0, 15).map(n => `<div><a href="#" onclick="showRestoreLog('${esc(n)}');return false">${esc(n)}</a></div>`).join('');
  } catch (e) { el.textContent = 'Fehler: ' + e.message; }
}

async function showRestoreLog(name) {
  const pre = document.getElementById('rs-log-text');
  const d = await fetch(base + '/api/restore/log?name=' + encodeURIComponent(name)).then(r => r.json());
  pre.style.display = '';
  pre.textContent = d.text || d.error || '';
  pre.scrollTop = pre.scrollHeight;
}

fetch(base + '/api/options').then(r => r.json()).then(o => { window._opts = o; }).catch(() => {});
loadPbsLxcDumps(false);
loadRestoreSources();
loadRestoreState(false);
loadPbsEnv(false);
loadStatus(); loadLog(); loadOffsiteInfo();
setInterval(loadStatus, 15000);
setInterval(() => loadLog(false), 30000);
setInterval(function() { loadOffsiteInfo(false); }, 300000);
</script>
</body>
</html>
"""


_API_ROUTES = (
    "/api/recovery/start", "/api/recovery/stop",
    "/api/status", "/api/options", "/api/log", "/api/backups",
    "/api/backup/abort", "/api/backup", "/api/offsite_info",
    "/api/recovery/pbs/snapshots", "/api/recovery/pbs/restore", "/api/recovery/pbs/task",
    "/api/recovery/pbs_lxc/dumps", "/api/recovery/pbs_lxc/status",
    "/api/recovery/pbs_lxc/start", "/api/recovery/pbs_lxc/reset",
    "/api/restore/state", "/api/restore/sources", "/api/restore/logs", "/api/restore/log",
    "/api/restore/preview", "/api/restore/start", "/api/restore/abort", "/api/restore/unblock",
    "/api/pbs_env/state", "/api/pbs_env/start", "/api/pbs_env/verify", "/api/pbs_env/stop",
)


def _normalize_path(raw, ingress=""):
    p = raw.split("?")[0].rstrip("/")
    prefix = ingress or INGRESS_PATH
    if prefix and p.startswith(prefix):
        return p[len(prefix):].rstrip("/") or "/"
    for route in _API_ROUTES:
        if p == route or p.endswith(route):
            return route
    return "/"


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        ingress = INGRESS_PATH or self.headers.get("X-Ingress-Path", "")
        path = _normalize_path(self.path, ingress)

        if path == "/":
            html = DASHBOARD_HTML.replace("__INGRESS_PATH__", ingress)
            self._html(html)
        elif path == "/api/status":
            s = read_status()
            s["backup_running"] = is_backup_running()
            s["backup_state"] = _nas_backup_state()["class"]
            s["backup_started_at"] = get_backup_started_at()
            s["recovery_running"] = is_recovery_running()
            s["next_run"] = get_next_run()
            s["progress"] = get_progress()
            s["catchup_pending"] = _catchup_pending() and _catchup_enabled()
            self._json(s)
        elif path == "/api/options":
            opts = read_options()
            _hidden = {"offsite_user", "offsite_host", "offsite_box_id",
                       "ssh_key_storage", "ssh_key_offsite",
                       "offsite_token", "mqtt_password"}
            safe = {k: v for k, v in opts.items() if k not in _hidden}
            self._json(safe)
        elif path == "/api/log":
            self._json({"lines": get_log_lines()})
        elif path == "/api/backups":
            data, err = list_snapshots()
            if err:
                self._json({"error": err}, 500)
            else:
                self._json(data)
        elif path == "/api/offsite_info":
            data, err = get_offsite_box_info()
            if err:
                self._json({"error": err}, 500)
            else:
                self._json(data)
        elif path == "/api/recovery/pbs/snapshots":
            data, err = get_pbs_snapshots(force="force" in self.path)
            if err:
                self._json({"error": err}, 500)
            else:
                self._json({"snapshots": data})
        elif path == "/api/recovery/pbs_lxc/dumps":
            data, err = list_vzdump_snapshots()
            if err:
                self._json({"error": err}, 500)
            else:
                self._json({"dumps": data})
        elif path == "/api/recovery/pbs_lxc/status":
            self._json(get_pbs_lxc_restore_status())
        elif path == "/api/pbs_env/state":
            q = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
            self._json(pbs_env.state(force=bool(q.get("force"))))
        elif path in ("/api/restore/state", "/api/restore/sources", "/api/restore/logs", "/api/restore/log"):
            q = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
            if path == "/api/restore/state":
                self._json(offsite_restore.state(force=bool(q.get("force"))))
            elif path == "/api/restore/sources":
                self._json({"sources": offsite_restore.sources_overview()})
            elif path == "/api/restore/logs":
                self._json({"logs": offsite_restore.logs_list()})
            else:
                text = offsite_restore.log_text((q.get("name") or [""])[0])
                self._json({"text": text} if text is not None else {"error": "Protokoll nicht gefunden"},
                           200 if text is not None else 404)
        else:
            self._json({"error": "Not found"}, 404)

    def do_POST(self):
        ingress = INGRESS_PATH or self.headers.get("X-Ingress-Path", "")
        path = _normalize_path(self.path, ingress)
        length = int(self.headers.get("Content-Length", 0))
        body = json.loads(self.rfile.read(length)) if length else {}

        if path == "/api/backup":
            ok_flag, msg = trigger_backup()
            self._json({"ok": ok_flag, "message": msg})
        elif path == "/api/backup/abort":
            ok_flag, msg = abort_backup()
            self._json({"ok": ok_flag, "message": msg})
        elif path == "/api/recovery/start":
            ok_flag, msg = trigger_recovery("start", body.get("snapshot_name", ""))
            self._json({"ok": ok_flag, "message": msg})
        elif path == "/api/recovery/stop":
            ok_flag, msg = trigger_recovery("stop")
            self._json({"ok": ok_flag, "message": msg})
        elif path == "/api/recovery/pbs/restore":
            btype  = body.get("backup_type", "vm")
            bid    = body.get("backup_id", "")
            btime  = body.get("backup_time", 0)
            node   = body.get("pve_node", "")
            stor   = body.get("target_storage", "")
            tvmid  = body.get("target_vmid")
            if not bid or not node or not stor:
                self._json({"ok": False, "message": "backup_id, pve_node, target_storage fehlen"}, 400)
                return
            upid, err = restore_from_pbs(btype, bid, btime, node, stor, tvmid)
            if err:
                self._json({"ok": False, "message": err}, 500)
            else:
                self._json({"ok": True, "upid": upid})
        elif path == "/api/recovery/pbs/task":
            node = body.get("pve_node", "")
            upid = body.get("upid", "")
            if not node or not upid:
                self._json({"ok": False, "message": "pve_node und upid fehlen"}, 400)
                return
            status, err = get_pve_task_status(node, upid)
            if err:
                self._json({"ok": False, "message": err}, 500)
            else:
                self._json({"ok": True, "status": status})
        elif path == "/api/recovery/pbs_lxc/start":
            ok, msg = start_pbs_lxc_restore(body.get("vzdump_file", ""), body.get("target_vmid"),
                                            body.get("os_storage", ""))
            self._json({"ok": ok, "message": msg}, 200 if ok else 409)
        elif path == "/api/recovery/pbs_lxc/reset":
            if _PBS_LXC_THREAD and _PBS_LXC_THREAD.is_alive():
                self._json({"ok": False, "message": "Läuft noch"}, 409)
            else:
                _pbs_lxc_status_write("idle")
                self._json({"ok": True, "message": "Zurückgesetzt"})
        elif path == "/api/restore/preview":
            res = offsite_restore.preview(body.get("sources") or [], body.get("snapshot", ""),
                                          body.get("mode", "side"))
            res.pop("probe", None)
            res.pop("plan", None)
            self._json(res, 200 if res.get("ok") else 409)
        elif path == "/api/restore/start":
            ok, msg = offsite_restore.start(body.get("action", ""), rid=body.get("id") or None,
                                            dests=body.get("sources") or [], snapshot=body.get("snapshot", ""),
                                            confirm=body.get("confirm", ""))
            self._json({"ok": ok, "message": msg}, 200 if ok else 409)
        elif path == "/api/restore/abort":
            ok, msg = offsite_restore.abort()
            self._json({"ok": ok, "message": msg}, 200 if ok else 409)
        elif path == "/api/restore/unblock":
            ok, msg = offsite_restore.unblock(body.get("id", ""), body.get("confirm", ""))
            self._json({"ok": ok, "message": msg}, 200 if ok else 409)
        elif path in ("/api/pbs_env/start", "/api/pbs_env/verify", "/api/pbs_env/stop"):
            if path == "/api/pbs_env/start":
                ok, msg = pbs_env.start(body.get("id", ""), body.get("side", ""))
            elif path == "/api/pbs_env/verify":
                ok, msg = pbs_env.verify()
            else:
                ok, msg = pbs_env.stop()
            self._json({"ok": ok, "message": msg}, 200 if ok else 409)
        else:
            self._json({"error": "Not found"}, 404)

    def _json(self, data, code=200):
        body = json.dumps(data, ensure_ascii=False, indent=2).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _html(self, html, code=200):
        body = html.encode('utf-8')
        self.send_response(code)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, fmt, *args):
        log.info("HTTP %s", fmt % args)




class ThreadedHTTPServer(ThreadingMixIn, HTTPServer):
    """Requests in separaten Threads — kein Blockieren bei SSH-Calls."""
    daemon_threads = True


# Dateien früherer Versionen, die nichts mehr liest (alter BackupPC-Restore, bis 1.18.1)
OBSOLETE_FILES = ("/data/backuppc_restore_status.json", "/data/logs/backuppc_restore.log",
                  "/data/logs/backuppc_restore.log.bak")


def _remove_obsolete_files():
    for f in OBSOLETE_FILES:
        try:
            os.unlink(f)
            log.info("Veraltete Datei entfernt: %s", f)
        except FileNotFoundError:
            pass
        except OSError as e:
            log.warning("Veraltete Datei %s nicht entfernt: %s", f, e)


if __name__ == "__main__":
    os.makedirs("/data/logs", exist_ok=True)
    _remove_obsolete_files()
    if not os.environ.get("SUPERVISOR_TOKEN"):
        log.warning("SUPERVISOR_TOKEN nicht verfügbar — BackupPC-Steuerung deaktiviert")
    start_mqtt()
    threading.Thread(target=_nas_watch_loop, daemon=True).start()
    server = ThreadedHTTPServer(("0.0.0.0", PORT), Handler)
    print(f"API läuft auf Port {PORT} (ingress: '{INGRESS_PATH}')", flush=True)
    server.serve_forever()
