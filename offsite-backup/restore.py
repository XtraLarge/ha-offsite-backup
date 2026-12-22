"""Offsite zurueckholen: Planung, Start, Status und Abbruch im Add-on.

Die Arbeit macht scripts/restore_nas.sh auf dem ZFS-Host, losgeloest in der
screen-Session "offsite-restore" und mit dem Offsite-Key nur im RAM (gleicher
Bootstrap wie beim Backup). Dieses Modul
  * prueft den Bestand auf dem ZFS-Host (probe) und plant daraus, was wohin
    zurueckkommt (build_plan: rein, ohne Seiteneffekte, testbar),
  * startet Aktionen nur mit passender Bestaetigung,
  * liest Fortschritt und Ergebnis, archiviert Protokolle und meldet Abbrueche.

Aktionen:
  box-side   Storage Box -> Nebenablage <pool>/OffsiteRestore/<id> (harmlos)
  box-orig   Storage Box -> Originalort       (Bestaetigung UEBERSCHREIBEN)
  side-orig  Nebenablage -> Originalort       (Bestaetigung UMSCHALTEN)
  undo       Sicherungs-Snapshot -> Originalort (Bestaetigung ZURUECKROLLEN)
  cleanup    Nebenablage + Sicherungs-Snapshots loeschen (Bestaetigung LOESCHEN)
"""
import base64
import json
import os
import posixpath
import re
import shlex
import threading
import time
import uuid
from collections import deque
from datetime import datetime

SCREEN = "offsite-restore"
RUNDIR = "/dev/shm/offsite-restore"
STATE_ROOT = "/var/lib/offsite-restore"
SCRIPTS_DIR = os.environ.get("OFFSITE_SCRIPTS_DIR", "/scripts")
LOG_DIR = "/data/logs/restore"
LOG_KEEP = 40
SIDE_PARENT = "OffsiteRestore"
STALL_SECS = 1800
JOB_LOCK = "/run/lock/offsite-job.lock"   # gemeinsam mit backup.sh/backup_nas.sh
LOCK_WAIT = 30

ID_RE = re.compile(r"^\d{8}-\d{6}$")
SNAP_RE = re.compile(r"^[A-Za-z0-9_:-][A-Za-z0-9._:-]*$")
OWNER_RE = re.compile(r"^\d+:\d+$")
DS_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.:-]*(/[A-Za-z0-9_.:-]+)*$")

ACTIONS = ("box-side", "box-orig", "side-orig", "undo", "cleanup")
REMOTE_ACTIONS = ("box-side", "box-orig")
# Aktionen, die die Nebenablage neu befuellen, lesen oder loeschen: gesperrt,
# solange die PBS-Pruefumgebung darauf arbeitet (wie in restore_nas.sh).
ENV_BLOCKED_ACTIONS = ("box-side", "side-orig", "cleanup")
ACTION_LABEL = {
    "box-side": "Offsite -> Nebenablage",
    "box-orig": "Offsite -> Originalort",
    "side-orig": "Umschalten (Nebenablage -> Originalort)",
    "undo": "Zurueckrollen",
    "cleanup": "Aufraeumen",
}
# Bestaetigungswort je Aktion (Umlaut oder ue/oe, Gross-/Kleinschreibung egal).
CONFIRM = {
    "box-orig": "ÜBERSCHREIBEN",
    "side-orig": "UMSCHALTEN",
    "undo": "ZURÜCKROLLEN",
    "cleanup": "LÖSCHEN",
    "unblock": "FREIGEBEN",
}
SERVICE_LABEL = {"backuppc": "BackupPC", "pbs": "Proxmox Backup Server", "": ""}

# Vom Add-on gesetzt (api.configure_restore): nas_ssh, read_options,
# box_snapshot_names, offsite_key, backup_active, log
_hooks = {}
_lock = threading.Lock()          # ein Start/Abbruch zur Zeit
_cache = {"ts": 0.0, "val": None}


def configure(**kw):
    _hooks.update(kw)


def _log(msg, *a):
    lg = _hooks.get("log")
    if lg:
        lg.info("Rueckholung: " + msg, *a)


# --- Pfade -------------------------------------------------------------------

def _fold(word):
    w = (word or "").strip().upper()
    for a, b in (("Ä", "AE"), ("Ö", "OE"), ("Ü", "UE")):
        w = w.replace(a, b)
    return w


def confirm_ok(action, word):
    need = CONFIRM.get(action)
    return need is None or _fold(word) == _fold(need)


def norm_abs(p):
    """Normalisierter absoluter Pfad mit mind. zwei Ebenen, sonst None."""
    p = (p or "").strip()
    if len(p) > 1:
        p = p.rstrip("/")
    if not p.startswith("/") or "\\" in p or "\n" in p or "//" in p:
        return None
    if posixpath.normpath(p) != p or p.count("/") < 2:
        return None
    return p


def norm_rel(p):
    p = (p or "").strip().strip("/")
    if not p or "\\" in p or "\n" in p or "//" in p:
        return None
    if posixpath.normpath(p) != p or p.startswith("..") or "/../" in f"/{p}/" or "/./" in f"/{p}/":
        return None
    return p


def under(base, p):
    return p == base or p.startswith(base + "/")


# --- Planung (rein) ------------------------------------------------------------

def _service_of(src, target, pbs_binds):
    """Betroffene Dienste als Komma-Liste (ein Ziel kann zu BackupPC UND PBS gehoeren)."""
    out = []
    if (src.get("recovery") or "none") in ("topdir", "import"):
        out.append("backuppc")
    for b in pbs_binds or []:
        b = (b or "").rstrip("/")
        if b and (under(b, target) or under(target, b)):
            out.append("pbs")
            break
    return ",".join(out)


def _service_label(svc):
    return ", ".join(SERVICE_LABEL.get(x, x) for x in (svc or "").split(",") if x)


def _future_mount(ds, dataset):
    """Einhaengepunkt, den ein noch fehlendes Dataset erben wuerde: vom naechsten
    vorhandenen Vorfahren plus restliche Namensteile (Codex-Befund zu #22)."""
    parts = dataset.split("/")
    for k in range(len(parts) - 1, 0, -1):
        anc = "/".join(parts[:k])
        if anc in ds:
            m = ds[anc].get("mnt") or ""
            if not m.startswith("/"):
                return None          # legacy/none: kein vererbter Einhaengepunkt
            return m.rstrip("/") + "/" + "/".join(parts[k:])
    return None


def build_plan(sources, probe, rid, snapshot, cfg, mode):
    """Plan fuer die gewaehlten Quellen. mode: 'side' oder 'orig'.

    Rueckgabe {"plan": {...}, "rows": [...], "problems": [...], "notes": [...]}.
    problems verhindern den Start, notes sind Hinweise.
    """
    ds = probe.get("datasets") or {}
    paths = probe.get("paths") or {}
    pbs_binds = probe.get("pbs_binds") or []
    items, rows, problems, notes = [], [], [], []
    for src in sources:
        dest = norm_rel(src.get("dest"))
        if not dest:
            problems.append(f"Ziel '{src.get('dest')}' ungültig")
            continue
        dataset = (src.get("dataset") or "").strip().strip("/")
        path = (src.get("path") or "").strip()
        if dataset and not DS_RE.match(dataset):
            problems.append(f"{dest}: Dataset '{dataset}' ungültig")
            continue
        if path and not path.startswith("/"):
            # Pfad relativ zum Dataset (wie beim Backup, snapshot_subpath)
            rel = norm_rel(path)
            if not dataset or not rel:
                problems.append(f"{dest}: relativer Pfad '{path}' ohne gültiges Dataset")
                continue
            mnt = (ds.get(dataset) or {}).get("mnt") or _future_mount(ds, dataset) or ""
            target = norm_abs(mnt.rstrip("/") + "/" + rel) if mnt.startswith("/") else None
        elif path:
            target = norm_abs(path)
        elif dataset:
            mnt = (ds.get(dataset) or {}).get("mnt") or _future_mount(ds, dataset)
            target = norm_abs(mnt) if mnt else None
        else:
            target = None
        if not target:
            problems.append(f"{dest}: kein gültiger Originalort")
            continue
        whole = bool(dataset) and (not path or (ds.get(dataset) or {}).get("mnt") == target)
        snap_ds = snap_rel = create = ""
        existed = True
        if whole:
            if dataset in ds:
                snap_ds = dataset
                if mode == "orig" and not ds[dataset].get("mounted"):
                    problems.append(f"{dest}: Dataset {dataset} ist nicht eingehängt")
                    continue
            else:
                create = dataset
                existed = False
        else:
            pi = paths.get(target) or {}
            if pi.get("real") and pi["real"] != target:
                problems.append(f"{dest}: {target} enthält eine symbolische Verknüpfung ({pi['real']})")
                continue
            fs = pi.get("fs_source") or ""
            if pi.get("fs_type") != "zfs" or fs not in ds:
                problems.append(f"{dest}: {target} liegt nicht auf einem ZFS-Dataset")
                continue
            snap_ds = fs
            m = ds[fs]["mnt"]
            snap_rel = "" if target == m else posixpath.relpath(target, m)
            if snap_rel.startswith(".."):
                problems.append(f"{dest}: {target} liegt nicht unter {m}")
                continue
            existed = bool(pi.get("exists"))
        pool = (snap_ds or create).split("/")[0]
        if pool not in ds:
            problems.append(f"{dest}: Pool {pool} nicht gefunden")
            continue
        parent = f"{pool}/{SIDE_PARENT}"
        side_root = (ds[parent]["mnt"] + "/" + rid) if parent in ds else (ds[pool]["mnt"].rstrip("/") + f"/{SIDE_PARENT}/{rid}")
        side = norm_abs(side_root + "/" + dest)
        if not side:
            problems.append(f"{dest}: Nebenablage nicht bestimmbar")
            continue
        service = _service_of(src, target, pbs_binds)
        # Eigentuemer nach der Rueckholung: Vorgabe der Quelle (owner), sonst der
        # heutige Eigentuemer des Ziels. Die Storage Box selbst bewahrt ihn nicht.
        owner = (src.get("owner") or "").strip()
        if owner and not OWNER_RE.match(owner):
            problems.append(f"{dest}: Eigentümer '{owner}' ungültig (uid:gid)")
            continue
        if not owner:
            owner = ((ds.get(dataset) or {}).get("owner") if whole and dataset in ds
                     else (paths.get(target) or {}).get("owner")) or ""
        if not owner:
            notes.append(f"{dest}: Eigentümer unbekannt – zurückgeholte Dateien gehören dem Storage-Box-Benutzer "
                         "(Option owner in backup_sources setzen)")
        est = int((ds.get(dataset) or {}).get("lref") or 0) if whole else 0
        children = sorted(v["mnt"] for n, v in ds.items()
                          if v.get("mounted") and v.get("mnt", "").startswith(target + "/"))
        if mode == "orig":
            if children:
                problems.append(f"{dest}: unter {target} hängen weitere Datasets ({', '.join(children[:3])})")
            if "backuppc" in service.split(",") and not cfg.get("bpc_container"):
                problems.append(f"{dest}: BackupPC-Container nicht konfiguriert (backuppc_container_name) – "
                                "kann BackupPC nicht sicher stoppen")
            if "pbs" in service.split(",") and not cfg.get("pbs_vmid"):
                problems.append(f"{dest}: PBS-Container nicht konfiguriert (pbs_lxc_vmid)")
            if not existed:
                notes.append(f"{dest}: {target} gibt es derzeit nicht – wird angelegt"
                             + (" (neues Dataset)" if create else ""))
        items.append({
            "dest": dest, "parallel": bool(src.get("parallel")), "service": service,
            "target": target, "side": side, "side_dataset": f"{pool}/{SIDE_PARENT}/{rid}",
            "snap_dataset": snap_ds, "snap_rel": snap_rel, "create_dataset": create,
            "est_bytes": est, "owner": owner,
        })
        rows.append({"dest": dest, "target": target, "side": side,
                     "service": _service_label(service),
                     "size_gb": round(est / 1024 ** 3, 1) if est else None, "owner": owner,
                     "exists": existed})
    tg = [i["target"] for i in items]
    for a in tg:
        for b in tg:
            if a != b and under(a, b):
                problems.append(f"Ziele überlappen: {a} und {b}")
    if mode == "side" and items:
        need = sum(i["est_bytes"] for i in items)
        pool = items[0]["side_dataset"].split("/")[0]
        avail = int((ds.get(pool) or {}).get("avail") or 0)
        if need and avail and avail < need * 1.05:
            problems.append(f"Zu wenig Platz in {pool}: benötigt ca. {need / 1024 ** 4:.2f} TB, frei {avail / 1024 ** 4:.2f} TB")
        if any(not i["est_bytes"] for i in items):
            notes.append("Größe von Verzeichnis-Quellen unbekannt – Platz wird während der Übertragung beansprucht")
    plan = {"id": rid, "snapshot": snapshot or "", "items": items}
    return {"plan": plan, "rows": rows, "problems": problems, "notes": notes}


# --- NAS-Sonde -----------------------------------------------------------------

_PROBE_PY = r'''
import base64, json, os, re, subprocess, sys, time
req = json.loads(base64.b64decode(sys.argv[1]).decode())
RUNDIR, ROOT = req["rundir"], req["state_root"]
def run(*a):
    try:
        p = subprocess.run(list(a), capture_output=True, text=True, timeout=60)
        return p.returncode, p.stdout
    except Exception:
        return 1, ""
def rd(p, n=None):
    try:
        with open(p, errors="replace") as f:
            return f.read() if n is None else "".join(f.readlines()[-n:])
    except OSError:
        return None
out = {"ok": True, "ts": int(time.time())}
rc, s = run("zfs", "list", "-H", "-p", "-t", "filesystem", "-o", "name,mountpoint,mounted,available,logicalreferenced,used")
if rc != 0:
    print(json.dumps({"ok": False, "error": "zfs list fehlgeschlagen"})); sys.exit(0)
ds = {}
for line in s.splitlines():
    f = line.split("\t")
    if len(f) < 6: continue
    num = lambda x: int(x) if x.isdigit() else 0
    ds[f[0]] = {"mnt": f[1], "mounted": f[2] == "yes", "avail": num(f[3]), "lref": num(f[4]), "used": num(f[5])}
for n, v in ds.items():
    # Eigentuemer des Einhaengepunkts (Vorlage, falls die Quelle keinen vorgibt)
    if v["mounted"] and v["mnt"].startswith("/"):
        try:
            st = os.stat(v["mnt"])
            v["owner"] = "%d:%d" % (st.st_uid, st.st_gid)
        except OSError:
            pass
out["datasets"] = ds
paths = {}
for d, rel in req.get("rel_paths", []):
    m = (ds.get(d) or {}).get("mnt") or ("/" + d)
    req.setdefault("paths", []).append(m.rstrip("/") + "/" + rel)
for p in req.get("paths", []):
    q = p
    while q not in ("/", "") and not os.path.lexists(q):
        q = os.path.dirname(q)
    rc, s = run("findmnt", "-n", "-o", "SOURCE,FSTYPE,TARGET", "--target", q or "/")
    f = s.split() if rc == 0 else []
    # realpath des Pfads (vorhandener Teil aufgeloest): Abweichung = symbolische Verknuepfung
    try:
        st = os.lstat(p)
        owner = "%d:%d" % (st.st_uid, st.st_gid)
    except OSError:
        owner = ""
    paths[p] = {"exists": os.path.lexists(p), "real": os.path.realpath(p), "owner": owner,
                "fs_source": f[0] if len(f) > 0 else "",
                "fs_type": f[1] if len(f) > 1 else "", "fs_target": f[2] if len(f) > 2 else ""}
out["paths"] = paths
def binds(v):
    try:
        txt = open("/etc/pve/lxc/%d.conf" % int(v)).read()
    except (OSError, ValueError):
        return None
    res = []
    for l in txt.split("\n[")[0].splitlines():
        if l.startswith("lxc.mount.entry:"):
            p = l.split(":", 1)[1].split()
            if p and p[0].startswith("/"): res.append(p[0])
        elif re.match(r"^mp\d+:", l):
            p = l.split(":", 1)[1].strip().split(",")[0]
            if p.startswith("/"): res.append(p)
    return res
out["pve"] = os.path.isdir("/etc/pve/lxc")
out["pbs_binds"] = binds(req["pbs_vmid"]) if req.get("pbs_vmid") else None
rc, s = run("screen", "-ls")
out["screen"] = "." + req["screen"] in s
out["backup_screen"] = ".offsite-backup" in s
rc, s = run("pgrep", "-f", RUNDIR + "/restore_nas.sh")
out["proc"] = rc == 0
rc, s = run("pgrep", "-f", "/dev/shm/offsite-backup/backup_nas.sh")
out["backup_proc"] = rc == 0
r = {"rundir": os.path.isdir(RUNDIR)}
if r["rundir"]:
    try:
        r["dir_age"] = int(time.time() - os.path.getmtime(RUNDIR))
    except OSError:
        r["dir_age"] = 0
    r["exit_code"] = (rd(RUNDIR + "/exit_code") or "").strip() or None
    r["progress"] = (rd(RUNDIR + "/progress") or "").strip()
    r["aborted"] = os.path.exists(RUNDIR + "/aborted")
    try:
        r["meta"] = json.loads(rd(RUNDIR + "/meta.json") or "{}")
    except ValueError:
        r["meta"] = {}
    try:
        r["age"] = int(time.time() - os.path.getmtime(RUNDIR + "/run.log"))
    except OSError:
        r["age"] = -1
    r["log_tail"] = rd(RUNDIR + "/run.log", req.get("tail", 80)) or ""
    if req.get("full_log"):
        r["log"] = rd(RUNDIR + "/run.log") or ""
out["run"] = r
out["block"] = (rd(ROOT + "/backup-blocked") or "").strip()
rc, s = run("zfs", "list", "-H", "-t", "snapshot", "-o", "name")
snaps = [l for l in s.splitlines() if "@pre_restore_" in l]
rest = []
if os.path.isdir(ROOT):
    for rid in sorted(os.listdir(ROOT), reverse=True):
        d = os.path.join(ROOT, rid)
        if not re.match(r"^\d{8}-\d{6}$", rid) or not os.path.isdir(d): continue
        try: plan = json.loads(rd(d + "/plan.json") or "{}")
        except ValueError: plan = {}
        try: last = json.loads(rd(d + "/last.json") or "null")
        except ValueError: last = None
        hist = []
        for l in (rd(d + "/history.tsv", 12) or "").splitlines():
            f = l.split("\t", 3)
            if len(f) == 4 and f[0].isdigit():
                hist.append({"ts": int(f[0]), "action": f[1], "rc": f[2], "msg": f[3]})
        sides = sorted({i.get("side_dataset", "") for i in plan.get("items", [])} - {""})
        side_used = sum(ds[x]["used"] for x in sides if x in ds)
        rest.append({"id": rid, "snapshot": plan.get("snapshot", ""),
                     "items": [{"dest": i.get("dest"), "target": i.get("target"), "service": i.get("service", ""),
                                "side": i.get("side", "")}
                               for i in plan.get("items", [])],
                     "last": last, "history": hist,
                     "side_complete": os.path.exists(d + "/side-complete"),
                     "side_exists": any(x in ds for x in sides), "side_used": side_used,
                     "snapshots": [x for x in snaps if x.endswith("@pre_restore_" + rid)],
                     "blocked": out["block"].split(" ")[0] == rid if out["block"] else False})
out["restores"] = rest
# PBS-Pruefumgebung (pbs_env_nas.sh): arbeitet sie auf einer Nebenablage?
pe = rd(ROOT + "/pbs-env.json")
if pe is None:
    out["pbs_env"] = None
else:
    try:
        out["pbs_env"] = json.loads(pe)
    except ValueError:
        out["pbs_env"] = {"id": "?", "phase": "unlesbar"}
print(json.dumps(out))
'''


def _probe(paths=(), pbs_vmid=0, tail=80, full_log=False, timeout=60, rel_paths=()):
    req = {"rundir": RUNDIR, "state_root": STATE_ROOT, "screen": SCREEN, "paths": list(paths),
           "rel_paths": [list(x) for x in rel_paths],
           "pbs_vmid": int(pbs_vmid or 0), "tail": tail, "full_log": full_log}
    b64 = base64.b64encode(json.dumps(req).encode()).decode()
    cmd = ("python3 - " + shlex.quote(b64) + " <<'OFFSITE_PROBE'\n" + _PROBE_PY + "\nOFFSITE_PROBE\n")
    r = _hooks["nas_ssh"](cmd, timeout=timeout)
    if r is None or r.returncode != 0:
        return None
    try:
        out = json.loads((r.stdout or "").strip().splitlines()[-1])
    except (ValueError, IndexError):
        return None
    return out if out.get("ok") else None


def _cfg():
    o = _hooks["read_options"]()

    def num(k):
        try:
            return int(o.get(k) or 0)
        except (TypeError, ValueError):
            return 0
    return {
        "opts": o,
        "pbs_vmid": num("pbs_lxc_vmid"),
        "pbs_store": (o.get("pbs_datastore") or "").strip(),
        "bpc_vmid": num("backuppc_lxc_vmid"),
        "bpc_container": (o.get("backuppc_container_name") or "").strip(),
        "sources": o.get("backup_sources") or [],
    }


def sources_overview():
    """Quellen aus der Konfiguration fuer die Auswahl (ohne NAS-Zugriff)."""
    return [{"dest": s.get("dest"), "dataset": s.get("dataset") or "", "path": s.get("path") or "",
             "parallel": bool(s.get("parallel")), "recovery": s.get("recovery") or "none"}
            for s in _cfg()["sources"] if norm_rel(s.get("dest"))]


def _select(cfg, dests):
    by = {norm_rel(s.get("dest")): s for s in cfg["sources"] if norm_rel(s.get("dest"))}
    sel, bad = [], []
    for d in dests or []:
        k = norm_rel(d)
        (sel if k in by else bad).append(by.get(k) or d)
    return sel, bad


def _candidate_paths(sel):
    out = []
    for s in sel:
        p = norm_abs(s.get("path") or "")
        if p:
            out.append(p)
    return out


def _rel_paths(sel):
    """[Dataset, relativer Pfad] fuer Quellen mit Pfad relativ zum Dataset."""
    out = []
    for s in sel:
        path = (s.get("path") or "").strip()
        ds = (s.get("dataset") or "").strip().strip("/")
        if path and not path.startswith("/") and ds and norm_rel(path):
            out.append([ds, norm_rel(path)])
    return out


def _new_id():
    return datetime.now().strftime("%Y%m%d-%H%M%S")


def preview(dests, snapshot, mode, rid=None):
    cfg = _cfg()
    if mode not in ("side", "orig"):
        return {"ok": False, "message": "Ziel muss 'side' oder 'orig' sein"}
    sel, bad = _select(cfg, dests)
    if bad:
        return {"ok": False, "message": f"Unbekannte Quellen: {', '.join(map(str, bad))}"}
    if not sel:
        return {"ok": False, "message": "Keine Quelle gewählt"}
    snapshot = (snapshot or "").strip()
    if snapshot:
        if not SNAP_RE.match(snapshot):
            return {"ok": False, "message": "Snapshot-Name ungültig"}
        names = _hooks["box_snapshot_names"]()
        if names is None:
            return {"ok": False, "message": "Snapshot-Liste der Storage Box nicht abrufbar"}
        if snapshot not in names:
            return {"ok": False, "message": f"Snapshot {snapshot} gibt es auf der Storage Box nicht"}
    pr = _probe(_candidate_paths(sel), cfg["pbs_vmid"], rel_paths=_rel_paths(sel))
    if pr is None:
        return {"ok": False, "message": "ZFS-Host nicht erreichbar oder Prüfung fehlgeschlagen"}
    res = build_plan(sel, pr, rid or _new_id(), snapshot, cfg, mode)
    res.update(ok=True, mode=mode, probe=pr)
    return res


# --- Start / Abbruch -------------------------------------------------------------

def _read(path):
    with open(path, "rb") as f:
        return f.read()


def _launcher(action, rid, plan, env, with_key):
    """Bash-Skript fuer den Start auf dem ZFS-Host (per stdin an bash -s)."""
    b = lambda data: base64.b64encode(data).decode()  # noqa: E731
    parts = [
        "set -euo pipefail", "umask 077", f"R={shlex.quote(RUNDIR)}",
        "command -v screen >/dev/null 2>&1 || { echo __NO_SCREEN__; exit 0; }",
        # Pruefen und Starten unter der gemeinsamen Sperre mit dem Backup
        f"exec 8>{shlex.quote(JOB_LOCK)}",
        f"flock -w {int(LOCK_WAIT)} 8 || {{ echo __LOCK_BUSY__; exit 0; }}",
        's="$(screen -ls 2>/dev/null || true)"',
        'case "$s" in *.offsite-backup*) echo __BACKUP_RUNNING__; exit 0 ;; esac',
        "pgrep -f /dev/shm/offsite-backup/backup_nas.sh >/dev/null 2>&1 && { echo __BACKUP_RUNNING__; exit 0; }",
        f'case "$s" in *.{SCREEN}*) echo __ALREADY_RUNNING__; exit 0 ;; esac',
        'pgrep -f "$R/restore_nas.sh" >/dev/null 2>&1 && { echo __ALREADY_RUNNING__; exit 0; }',
        'rm -rf "$R"; mkdir -p "$R"; chmod 700 "$R"',
        "base64 -d > \"$R/restore_nas.sh\" <<'B_ENGINE'\n" + b(_read(os.path.join(SCRIPTS_DIR, "restore_nas.sh"))) + "\nB_ENGINE",
        "base64 -d > \"$R/nas_bootstrap.sh\" <<'B_BOOT'\n" + b(_read(os.path.join(SCRIPTS_DIR, "nas_bootstrap.sh"))) + "\nB_BOOT",
        "base64 -d > \"$R/meta.json\" <<'B_META'\n"
        + b(json.dumps({"id": rid, "action": action, "started": int(time.time()),
                        "run_id": uuid.uuid4().hex}).encode()) + "\nB_META",
    ]
    if with_key:
        parts.append("base64 -d > \"$R/offsite_key\" <<'B_KEY'\n" + b(_read(_hooks["offsite_key"])) + "\nB_KEY")
        parts.append('chmod 600 "$R/offsite_key"')
    if plan is not None:
        parts.append("base64 -d > \"$R/plan.json\" <<'B_PLAN'\n" + b(json.dumps(plan).encode()) + "\nB_PLAN")
    parts.append(': > "$R/run.log"')
    for k, v in env.items():
        parts.append(f"export {k}={shlex.quote(str(v))}")
    parts += [
        'export RUNDIR="$R" NAS_SCRIPT=restore_nas.sh',
        # 8>&-: die Session darf die Start-Sperre nicht erben (sonst bekaeme
        # restore_nas.sh die gemeinsame Sperre nie)
        f'screen -dmS {SCREEN} bash "$R/nas_bootstrap.sh" 8>&-',
        "sleep 1",
        f'case "$(screen -ls 2>/dev/null || true)" in *.{SCREEN}*) echo __STARTED__ ;; *) echo __START_FAILED__ ;; esac',
    ]
    return "\n".join(parts) + "\n"


def _env(cfg, action, rid):
    o = cfg["opts"]
    low = "false" if o.get("rsync_low_priority") is False else "true"
    try:
        jobs = max(1, min(16, int(o.get("rsync_parallel_jobs") or 4)))
    except (TypeError, ValueError):
        jobs = 4
    return {
        "RESTORE_ID": rid, "RESTORE_ACTION": action,
        "OFFSITE_USER": o.get("offsite_user", ""), "OFFSITE_HOST": o.get("offsite_host", ""),
        "OFFSITE_PORT": int(o.get("offsite_port") or 23), "OFFSITE_PATH": o.get("offsite_path") or "/home",
        "RSYNC_PARALLEL_JOBS": jobs, "RSYNC_LOW_PRIORITY": low,
        "BPC_VMID": cfg["bpc_vmid"], "BPC_CONTAINER": cfg["bpc_container"],
        "PBS_VMID": cfg["pbs_vmid"], "PBS_STORE": cfg["pbs_store"],
    }


def start(action, rid=None, dests=None, snapshot="", confirm=""):
    if action not in ACTIONS:
        return False, "Unbekannte Aktion"
    if not confirm_ok(action, confirm):
        return False, f"Bestätigung fehlt: bitte {CONFIRM[action]} eingeben"
    if not _lock.acquire(blocking=False):
        return False, "Ein Start läuft bereits"
    try:
        return _start_locked(action, rid, dests, snapshot)
    finally:
        _lock.release()


def _start_locked(action, rid, dests, snapshot):
    busy = _hooks.get("backup_active")
    if busy and busy():
        return False, "Ein Offsite-Backup läuft – Rückholung erst danach"
    cfg = _cfg()
    plan = None
    if action in REMOTE_ACTIONS and not rid:
        rid = _new_id()
        res = preview(dests, snapshot, "side" if action == "box-side" else "orig", rid=rid)
        if not res.get("ok"):
            return False, res.get("message", "Prüfung fehlgeschlagen")
        if res["problems"]:
            return False, "Nicht gestartet: " + "; ".join(res["problems"])
        pr = res["probe"]
        plan = res["plan"]
    else:
        if not rid or not ID_RE.match(rid):
            return False, "Rückholung fehlt oder ID ungültig"
        pr = _probe(pbs_vmid=cfg["pbs_vmid"])
        if pr is None:
            return False, "ZFS-Host nicht erreichbar"
        if not any(r["id"] == rid for r in pr.get("restores", [])):
            return False, f"Rückholung {rid} gibt es nicht"
    if pr.get("screen") or pr.get("proc"):
        return False, "Es läuft bereits eine Rückholung"
    if pr.get("backup_screen") or pr.get("backup_proc"):
        return False, "Ein Offsite-Backup läuft – Rückholung erst danach"
    env = pr.get("pbs_env") or {}
    if env and env.get("id") in (rid, "?") and action in ENV_BLOCKED_ACTIONS:
        return False, (f"Die PBS-Prüfumgebung arbeitet auf der Nebenablage von {rid} – "
                       "zuerst die Prüfumgebung beenden")
    run = pr.get("run") or {}
    if run.get("rundir"):
        _finalize_locked(pr)  # Rest des letzten Laufs archivieren (Sperre gehalten)
    with_key = action in REMOTE_ACTIONS
    if with_key and not os.path.exists(_hooks["offsite_key"]):
        return False, "Offsite-Key fehlt (/data/secrets)"
    script = _launcher(action, rid, plan, _env(cfg, action, rid), with_key)
    r = _hooks["nas_ssh"](script, timeout=60)
    out = (r.stdout or "") if r else ""
    _cache["ts"] = 0.0
    if "__STARTED__" in out:
        _log("%s gestartet (ID %s)", ACTION_LABEL[action], rid)
        return True, f"{ACTION_LABEL[action]} gestartet (ID {rid})"
    for marker, msg in (("__BACKUP_RUNNING__", "Ein Offsite-Backup läuft – Rückholung erst danach"),
                        ("__ALREADY_RUNNING__", "Es läuft bereits eine Rückholung"),
                        ("__LOCK_BUSY__", "Ein Offsite-Backup oder eine Rückholung läuft gerade an – bitte gleich erneut versuchen"),
                        ("__NO_SCREEN__", "screen fehlt auf dem ZFS-Host")):
        if marker in out:
            return False, msg
    err = ((r.stderr or "").strip()[-200:] if r else "ZFS-Host nicht erreichbar")
    return False, f"Start fehlgeschlagen: {err or 'unbekannt'}"


_ABORT_SH = f'''R={RUNDIR}
[ -d "$R" ] && : > "$R/aborted"
pid=$(pgrep -f "$R/nas_bootstrap.sh" | head -n1)
[ -n "$pid" ] || pid=$(pgrep -f "$R/restore_nas.sh" | head -n1)
pg=""
[ -n "$pid" ] && pg=$(ps -o pgid= -p "$pid" | tr -d ' ')
if [ -n "$pg" ] && [ "$pg" -gt 1 ]; then kill -TERM -- "-$pg" 2>/dev/null; fi
for i in $(seq 1 30); do pgrep -f "$R/restore_nas.sh" >/dev/null || break; sleep 1; done
if pgrep -f "$R/restore_nas.sh" >/dev/null && [ -n "$pg" ] && [ "$pg" -gt 1 ]; then kill -KILL -- "-$pg" 2>/dev/null; fi
if [ -s "$R/agent.pid" ]; then a=$(cat "$R/agent.pid"); case "$a" in *[!0-9]*) ;; *) [ "$(ps -o comm= -p "$a" 2>/dev/null)" = ssh-agent ] && kill "$a" 2>/dev/null ;; esac; fi
screen -S {SCREEN} -X quit 2>/dev/null
pgrep -f "$R/restore_nas.sh" >/dev/null && echo __STILL_RUNNING__ || echo __STOPPED__
'''


def abort():
    if not _lock.acquire(blocking=False):
        return False, "Ein Start/Abbruch läuft bereits"
    try:
        r = _hooks["nas_ssh"](_ABORT_SH, timeout=60)
        out = (r.stdout or "") if r else ""
        _cache["ts"] = 0.0
        if "__STOPPED__" in out:
            _log("Abbruch durch Benutzer")
            return True, "Rückholung abgebrochen"
        return False, "Abbruch nicht bestätigt – Status prüfen"
    finally:
        _lock.release()


def unblock(rid, confirm):
    """Backup-Sperre einer unvollstaendigen Rueckholung bewusst aufheben."""
    if not confirm_ok("unblock", confirm):
        return False, f"Bestätigung fehlt: bitte {CONFIRM['unblock']} eingeben"
    if not rid or not ID_RE.match(rid):
        return False, "ID ungültig"
    with _lock:
        cmd = (f"R={shlex.quote(STATE_ROOT)}; f=\"$R/backup-blocked\"; "
               f"if screen -ls 2>/dev/null | grep -q '\\.{SCREEN}'; then echo __RUNNING__; "
               f"elif [ -f \"$f\" ] && [ \"$(cut -d' ' -f1 \"$f\")\" = {shlex.quote(rid)} ]; then "
               f"rm -f \"$f\" && printf '%s\\tunblock\\t0\\tBackup-Sperre manuell aufgehoben\\n' \"$(date +%s)\" "
               f">> \"$R/{rid}/history.tsv\" && echo __OK__; else echo __NONE__; fi")
        r = _hooks["nas_ssh"](cmd, timeout=30)
        out = (r.stdout or "") if r else ""
        _cache["ts"] = 0.0
    if "__OK__" in out:
        _log("Backup-Sperre von %s manuell aufgehoben", rid)
        return True, "Backup-Sperre aufgehoben"
    if "__RUNNING__" in out:
        return False, "Es läuft eine Rückholung"
    return False, "Keine Sperre dieser Rückholung gefunden"


# --- Status ----------------------------------------------------------------------

def _classify(pr):
    run = pr.get("run") or {}
    if pr.get("screen") or pr.get("proc"):
        age = run.get("age", -1)
        if run.get("rundir") and 0 <= age <= STALL_SECS:
            return "running"
        return "stalled" if run.get("rundir") else "running"
    if run.get("rundir"):
        return "finished" if run.get("exit_code") is not None else "crashed"
    return "idle"


def _archive(meta, text, rc):
    os.makedirs(LOG_DIR, exist_ok=True)
    rid = meta.get("id") or "unbekannt"
    act = meta.get("action") or "lauf"
    if not ID_RE.match(str(rid)) or act not in ACTIONS:
        rid, act = "unbekannt", "lauf"
    name = f"{rid}-{act}-{datetime.now().strftime('%Y%m%d-%H%M%S')}-rc{rc}.log"
    with open(os.path.join(LOG_DIR, name), "w") as f:
        f.write(text)
    files = sorted((os.path.join(LOG_DIR, n) for n in os.listdir(LOG_DIR) if n.endswith(".log")),
                   key=os.path.getmtime, reverse=True)
    for old in files[LOG_KEEP:]:
        try:
            os.unlink(old)
        except OSError:
            pass
    return name


def finalize(pr=None):
    """Beendeten (oder abgestuerzten) Lauf archivieren und RUNDIR raeumen.

    Nur unter der Start-Sperre: sonst koennte ein gleichzeitiger Start sein
    frisch hochgeladenes RUNDIR geraeumt bekommen (Codex-Befund zu #22)."""
    if not _lock.acquire(blocking=False):
        return False
    try:
        return _finalize_locked(pr)
    finally:
        _lock.release()


def _finalize_locked(pr=None):
    pr = pr or _probe(full_log=True)
    if not pr:
        return False
    cls = _classify(pr)
    if cls not in ("finished", "crashed"):
        return False
    run = pr.get("run") or {}
    if cls == "crashed":
        # Ohne exit_code erst nach 2 min Stille: sonst koennte ein gerade
        # startender Lauf (RUNDIR angelegt, screen noch nicht da) geraeumt werden.
        ages = [a for a in (run.get("age", -1), run.get("dir_age", -1)) if a is not None and a >= 0]
        if not ages or min(ages) < 120:
            return False
    if "log" not in run:
        pr = _probe(full_log=True)
        if not pr or _classify(pr) not in ("finished", "crashed"):
            return False
        run = pr["run"]
    rc = run.get("exit_code")
    if rc is None:
        rc = "abgebrochen" if run.get("aborted") else "abgestuerzt"
    meta = run.get("meta") or {}
    name = _archive(meta, run.get("log") or "", rc)
    # Nur das RUNDIR dieses Laufs raeumen: run_id in meta.json muss noch passen.
    rid_now = str(meta.get("run_id") or "")
    _hooks["nas_ssh"](
        f"R={shlex.quote(RUNDIR)}; "
        f"screen -ls 2>/dev/null | grep -q '\\.{SCREEN}' && exit 0; "
        f'pgrep -f "$R/restore_nas.sh" >/dev/null && exit 0; '
        f'cur=$(python3 -c \'import json,sys; print(json.load(open(sys.argv[1])).get("run_id",""))\' "$R/meta.json" 2>/dev/null); '
        f'[ "$cur" = {shlex.quote(rid_now)} ] && rm -rf "$R"; true',
        timeout=30)
    last = next((x.get("last") for x in pr.get("restores", []) if x["id"] == meta.get("id")), None) or {}
    _log("%s (ID %s) beendet: rc=%s %s – Protokoll %s", ACTION_LABEL.get(meta.get("action"), "Lauf"),
         meta.get("id"), rc, last.get("msg", ""), name)
    _cache["ts"] = 0.0
    return True


def state(force=False):
    now = time.time()
    if not force and _cache["val"] is not None and now - _cache["ts"] < 5:
        return _cache["val"]
    cfg = _cfg()
    pr = _probe(pbs_vmid=cfg["pbs_vmid"])
    if pr is None:
        val = {"reachable": False}
    else:
        cls = _classify(pr)
        if cls in ("finished", "crashed") and finalize():
            pr = _probe(pbs_vmid=cfg["pbs_vmid"]) or pr
            cls = _classify(pr)
        run = pr.get("run") or {}
        meta = run.get("meta") or {}
        val = {
            "reachable": True, "class": cls,
            "running": cls in ("running", "stalled"),
            "run": {"id": meta.get("id"), "action": meta.get("action"),
                    "label": ACTION_LABEL.get(meta.get("action"), ""), "started": meta.get("started"),
                    "progress": run.get("progress", ""), "age": run.get("age", -1),
                    "log_tail": run.get("log_tail", "")} if run.get("rundir") else None,
            "block": pr.get("block", ""),
            "backup_running": bool(pr.get("backup_screen") or pr.get("backup_proc")),
            "restores": pr.get("restores", []),
            "pbs_env": pr.get("pbs_env"),
            "confirm": CONFIRM, "labels": ACTION_LABEL,
        }
    _cache.update(ts=now, val=val)
    return val


def blocks_backup():
    """Grund, warum gerade kein Offsite-Backup laufen darf, sonst ''."""
    st = state()
    if not st.get("reachable"):
        return ""
    if st.get("running"):
        return "Eine Rückholung läuft"
    if st.get("block"):
        return f"Rückholung {st['block'].split(' ')[0]} ist unvollständig (Backup-Sperre)"
    return ""


def logs_list():
    try:
        names = sorted((n for n in os.listdir(LOG_DIR) if n.endswith(".log")), reverse=True)
    except OSError:
        names = []
    return names[:LOG_KEEP]


def log_text(name, lines=400):
    if not re.match(r"^[0-9A-Za-z_.-]+\.log$", name or ""):
        return None
    try:
        with open(os.path.join(LOG_DIR, name), errors="replace") as f:
            return "".join(deque(f, maxlen=lines))
    except OSError:
        return None
