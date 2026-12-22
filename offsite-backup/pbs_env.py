"""PBS-Prüfumgebung auf der Offsite-Kopie (Add-on-Seite).

Ein temporärer PBS-Container (VMID 9901) arbeitet auf der Nebenablage einer
Rückholung des PBS-Datenspeichers – nur lesend, ohne Jobs, per DHCP im Netz.
Dazu kommt ein PVE-Speicher PBS-OFFSITE, über den sich Sicherungen der
Offsite-Kopie in Proxmox durchsehen und wiederherstellen lassen. Die Arbeit
macht scripts/pbs_env_nas.sh auf dem ZFS-Host; hier werden Eingaben geprüft,
die Aktionen gestartet und der Zustand für das Dashboard aufbereitet.
"""
import base64
import json
import os
import re
import shlex
import threading
import time
from collections import deque

SCRIPTS_DIR = os.environ.get("OFFSITE_SCRIPTS_DIR", "/scripts")
STATUS_FILE = os.environ.get("PBS_ENV_STATUS_FILE", "/data/pbs_env_status.json")
LOG_FILE = os.environ.get("PBS_ENV_LOG_FILE", "/data/logs/pbs_env.log")
ENV_VMID = 9901
STORAGE_NAME = "PBS-OFFSITE"
ID_RE = re.compile(r"^\d{8}-\d{6}$")
STORAGE_RE = re.compile(r"^[A-Za-z][A-Za-z0-9_.-]*$")
STORE_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]*$")
RESULT_PREFIX = "PBS_ENV_RESULT "
STATUS_TTL = 15

_hooks = {}
_lock = threading.Lock()
_thread = None
_cache = {"ts": 0.0, "val": None}


def configure(**kw):
    """nas_ssh_long(cmd, timeout), read_options(), restore_state(force),
    list_vzdump() -> (liste, fehler), log"""
    _hooks.update(kw)


def _log(msg, *a):
    lg = _hooks.get("log")
    if lg:
        lg.info("PBS-Prüfumgebung: " + msg, *a)


def _append_log(text):
    try:
        os.makedirs(os.path.dirname(LOG_FILE), exist_ok=True)
        with open(LOG_FILE, "a") as f:
            f.write(text if text.endswith("\n") else text + "\n")
    except OSError:
        pass


def _status_write(status, op="", msg=""):
    try:
        with open(STATUS_FILE, "w") as f:
            json.dump({"status": status, "op": op, "msg": msg, "ts": int(time.time())}, f)
    except OSError:
        pass


def op_status():
    try:
        with open(STATUS_FILE) as f:
            st = json.load(f)
    except (OSError, ValueError):
        st = {"status": "idle", "op": "", "msg": "", "ts": 0}
    if st.get("status") == "running" and not (_thread and _thread.is_alive()):
        st.update(status="error", msg="unterbrochen (Add-on neu gestartet) – Zustand prüfen, ggf. Beenden")
    return st


def log_tail(lines=60):
    try:
        with open(LOG_FILE, errors="replace") as f:
            return "".join(deque(f, maxlen=lines))
    except OSError:
        return ""


def _cfg():
    o = _hooks["read_options"]()

    def num(k, d=0):
        try:
            return int(o.get(k) or d)
        except (TypeError, ValueError):
            return d
    return {"pbs_vmid": num("pbs_lxc_vmid"), "store": (o.get("pbs_datastore") or "").strip(),
            "os_storage": (o.get("pbs_lxc_os_storage") or "local-lvm").strip()}


def remote_cmd(action, env):
    """Skript als Datei auf den Host, mit stdin von /dev/null ausführen (pct exec
    o. ä. dürfen nicht den Rest der ssh-Eingabe lesen), danach entfernen."""
    with open(os.path.join(SCRIPTS_DIR, "pbs_env_nas.sh"), "rb") as f:
        b64 = base64.b64encode(f.read()).decode()
    assigns = " ".join(f"{k}={shlex.quote(str(v))}" for k, v in sorted(env.items()))
    return ("R=$(mktemp -d /dev/shm/offsite-pbs-env.XXXXXX) || exit 1\n"
            "base64 -d > \"$R/pbs_env_nas.sh\" <<'B_PBS_ENV'\n" + b64 + "\nB_PBS_ENV\n"
            f"PBS_ENV_ACTION={shlex.quote(action)} {assigns} bash \"$R/pbs_env_nas.sh\" < /dev/null 2>&1\n"
            "rc=$?\nrm -rf \"$R\"\nexit $rc\n")


def parse_result(out):
    """Letzte Zeile 'PBS_ENV_RESULT {...}' -> dict, sonst None."""
    for line in reversed((out or "").splitlines()):
        if line.startswith(RESULT_PREFIX):
            try:
                val = json.loads(line[len(RESULT_PREFIX):])
            except ValueError:
                return None
            return val if isinstance(val, dict) else None
    return None


def _run(action, env, timeout):
    cfg = _cfg()
    base = {"PBS_VMID": cfg["pbs_vmid"], "PBS_STORE": cfg["store"],
            "PBS_ENV_VMID": ENV_VMID, "PBS_ENV_STORAGE": STORAGE_NAME}
    base.update(env)
    r = _hooks["nas_ssh_long"](remote_cmd(action, base), timeout=timeout)
    out = (r.stdout or "") if r else ""
    res = parse_result(out)
    if res is None:
        err = ((r.stderr or "").strip()[-300:] if r else "") or "ZFS-Host nicht erreichbar"
        res = {"ok": False, "msg": err, "state": None}
    return res, out


def candidates(rstate):
    """Vollständige Nebenablagen mit einem PBS-Eintrag (je Eintrag ein Kandidat)."""
    res = []
    for r in (rstate or {}).get("restores") or []:
        if not (r.get("side_complete") and r.get("side_exists")):
            continue
        for it in r.get("items") or []:
            svcs = [s for s in (it.get("service") or "").split(",") if s]
            if "pbs" in svcs and (it.get("side") or "").startswith("/"):
                res.append({"id": r["id"], "snapshot": r.get("snapshot", ""), "dest": it.get("dest", ""),
                            "side": it["side"], "side_used": r.get("side_used", 0)})
    return res


def newest_dump(dumps, vmid):
    own = [d for d in (dumps or []) if d.get("vmid") == vmid]
    own.sort(key=lambda d: d.get("filename", ""), reverse=True)
    return own[0] if own else None


def status(force=False):
    now = time.time()
    if not force and _cache["val"] is not None and now - _cache["ts"] < STATUS_TTL:
        return _cache["val"]
    res, _ = _run("status", {}, timeout=90)
    _cache.update(ts=now, val=res)
    return res


def state(force=False):
    """Alles fürs Dashboard: Umgebung, laufende Aktion, Kandidaten."""
    rst = _hooks["restore_state"](force)
    busy = bool(_thread and _thread.is_alive())
    env = status(force=force or busy)
    cfg = _cfg()
    dump = None
    if not (env.get("state") or {}).get("phase"):
        dumps, _err = _hooks["list_vzdump"]()
        d = newest_dump(dumps, cfg["pbs_vmid"])
        dump = d and {"filename": d["filename"], "date_str": d.get("date_str", "")}
    return {"env": env, "op": op_status(), "busy": busy, "log_tail": log_tail(),
            "candidates": candidates(rst) if rst.get("reachable") else [],
            "restore_running": bool(rst.get("running")), "dump": dump,
            "vmid": ENV_VMID, "storage": STORAGE_NAME}


def _bg(op, action, env, timeout):
    global _thread

    def work():
        try:
            _append_log(f"===== {time.strftime('%F %T')} {op} =====")
            res, out = _run(action, env, timeout)
            _append_log(out)
            _cache["ts"] = 0.0
            if res.get("ok"):
                _status_write("done", op, res.get("msg", ""))
                _log("%s: %s", op, res.get("msg", ""))
            else:
                _status_write("error", op, res.get("msg", "fehlgeschlagen"))
                _log("%s FEHLER: %s", op, res.get("msg", ""))
        except Exception as e:  # noqa: BLE001 – Zustand nie auf "running" stehen lassen
            _status_write("error", op, str(e))
            _append_log(f"FEHLER: {e}")
    _status_write("running", op, "läuft …")
    _thread = threading.Thread(target=work, daemon=True)
    _thread.start()


def start(rid, side):
    if not _lock.acquire(blocking=False):
        return False, "Ein Start läuft bereits"
    try:
        return _start_locked(rid, side)
    finally:
        _lock.release()


def _start_locked(rid, side):
    if _thread and _thread.is_alive():
        return False, "Eine Aktion der Prüfumgebung läuft bereits"
    rid = (rid or "").strip()
    side = (side or "").strip()
    if not ID_RE.match(rid) or not side.startswith("/"):
        return False, "Nebenablage ungültig"
    cfg = _cfg()
    if cfg["pbs_vmid"] <= 0 or cfg["pbs_vmid"] == ENV_VMID:
        return False, "pbs_lxc_vmid ist nicht (sinnvoll) gesetzt"
    if not STORE_RE.match(cfg["store"]):
        return False, "pbs_datastore ist nicht gesetzt"
    if not STORAGE_RE.match(cfg["os_storage"]):
        return False, "pbs_lxc_os_storage ungültig"
    rst = _hooks["restore_state"](True)
    if not rst.get("reachable"):
        return False, "ZFS-Host nicht erreichbar"
    if rst.get("running"):
        return False, "Eine Rückholung läuft – Prüfumgebung erst danach"
    if not any(c["id"] == rid and c["side"] == side for c in candidates(rst)):
        return False, f"Keine vollständige PBS-Nebenablage {rid} ({side})"
    env = status(force=True)
    if (env.get("state") or {}).get("phase"):
        return False, "Die Prüfumgebung läuft bereits – zuerst beenden"
    dumps, err = _hooks["list_vzdump"]()
    if dumps is None:
        return False, err or "vzdump-Ablage nicht lesbar"
    d = newest_dump(dumps, cfg["pbs_vmid"])
    if d is None:
        return False, f"Keine vzdump-Sicherung des PBS (VMID {cfg['pbs_vmid']}) in der vzdump-Ablage"
    try:
        if os.path.exists(LOG_FILE):
            os.replace(LOG_FILE, LOG_FILE + ".bak")
    except OSError:
        pass
    _bg("Start", "start", {"PBS_ENV_ID": rid, "PBS_ENV_SIDE": side, "PBS_ENV_DUMP": d["path"],
                           "PBS_ENV_OS_STORAGE": cfg["os_storage"]}, timeout=3600)
    return True, f"Prüfumgebung wird angelegt (aus {d['filename']}, Nebenablage {rid})"


def verify():
    if not _lock.acquire(blocking=False):
        return False, "Eine Aktion läuft gerade an"
    try:
        if _thread and _thread.is_alive():
            return False, "Eine Aktion der Prüfumgebung läuft"
        res, out = _run("verify", {}, timeout=180)
        _append_log(f"===== {time.strftime('%F %T')} Prüfung =====")
        _append_log(out)
        _cache["ts"] = 0.0
        return bool(res.get("ok")), res.get("msg", "")
    finally:
        _lock.release()


def stop():
    if not _lock.acquire(blocking=False):
        return False, "Eine Aktion läuft gerade an"
    try:
        if _thread and _thread.is_alive():
            return False, "Eine Aktion der Prüfumgebung läuft"
        _bg("Beenden", "stop", {}, timeout=900)
        return True, "Prüfumgebung wird beendet"
    finally:
        _lock.release()
