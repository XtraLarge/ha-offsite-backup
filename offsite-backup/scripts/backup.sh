#!/usr/bin/env bash
# Läuft auf HA-RPi. Startet das eigentliche Backup in einer detached screen-
# Session AUF DER NAS und verfolgt nur deren Log. Dadurch läuft das Backup
# unabhängig von dieser SSH-Pipe weiter, falls das Add-on neu startet oder das
# Netzwerk zwischen RPi und NAS wackelt. Die Offsite-Auth (Key + Token) wird per
# stdin (nie als Argument -> nicht in ps sichtbar) übertragen und auf der NAS
# ausschließlich im RAM gehalten (ssh-agent + tmpfs), siehe nas_bootstrap.sh.
set -euo pipefail

SCRIPT_DIR="/scripts"
SECRETS_DIR="/data/secrets"
LOG_FILE="/data/logs/backup.log"
OPTIONS_FILE="/data/options.json"
# Marker von api.py (gleiche Pfade wie ABORT_MARKER / PERMANENT_FAIL_MARKER dort).
ABORT_MARKER_FILE="${ABORT_MARKER_FILE:-/data/aborted-by-user}"
PERMANENT_FAIL_MARKER_FILE="${PERMANENT_FAIL_MARKER_FILE:-/data/permanent-fail}"

SCREEN_NAME="offsite-backup"
REMOTE_RUNDIR="/dev/shm/offsite-backup"

exec >> "$LOG_FILE" 2>&1

# --- Log-Rotation: backup.log hart auf Groesse begrenzen ---------------------
# Verhindert unbegrenztes Wachstum des Live-Mirrors. Ein zu grosser Log trieb
# das Dashboard-Backend (api.py) in einen Host-OOM, weil es die Datei ganz in
# den RAM las. Die vollstaendige Historie je Lauf liegt archiviert unter
# /data/logs/runs/ (RUNS_KEEP), hier reicht ein begrenzter Live-Mirror.
LOG_MAX_BYTES=${LOG_MAX_BYTES:-5242880}   # 5 MiB
if [ -f "$LOG_FILE" ] && [ "$(stat -c%s "$LOG_FILE" 2>/dev/null || echo 0)" -gt "$LOG_MAX_BYTES" ]; then
  tail -c "$LOG_MAX_BYTES" "$LOG_FILE" > "${LOG_FILE}.rot" 2>/dev/null \
    && cat "${LOG_FILE}.rot" > "$LOG_FILE" \
    && rm -f "${LOG_FILE}.rot"
fi

echo ""
echo "$(date '+%F %T'): ============================================"
echo "$(date '+%F %T'): Offsite Backup gestartet (screen-on-NAS)"
echo "$(date '+%F %T'): ============================================"

_finalize() {
  # WICHTIG: Dieser Launcher (HA-Seite) ist NUR Anstoesser/Mitschreiber. Sein
  # Exit-Code ist ein PROXY: bei SSH-Pipe-Abriss / Container-Neustart schlaegt er
  # fehl, obwohl der Lauf auf der NAS sauber weiterlaeuft. Er DARF daher NICHT den
  # Erfolgsstatus schreiben (sonst False-Positive "failed", Wissen #744, bzw. eine
  # widerspruechliche Statusquelle). AUTORITATIV ist api.py:_finalize_from_nas
  # (NAS-exit_code) + der nachgelagerte Recovery-Smoke-Test (Wissen #751).
  # Hier nur informativer Loki-Log-Versand, KEIN Status.
  local rc=$?
  local ship_status="success"
  [[ $rc -ne 0 ]] && ship_status="incomplete"
  LOKI_URL=$(jq -r '.loki_url // ""' "$OPTIONS_FILE")
  [[ -n "$LOKI_URL" ]] && LOKI_URL="$LOKI_URL" bash "$SCRIPT_DIR/loki_ship.sh" "$LOG_FILE" "$ship_status" || true
}
trap '_finalize' EXIT

# Optionen lesen
ZFS_HOST=$(jq -r '.zfs_storage_host' "$OPTIONS_FILE")
ZFS_USER=$(jq -r '.zfs_storage_user // "root"' "$OPTIONS_FILE")
OFFSITE_USER=$(jq -r '.offsite_user' "$OPTIONS_FILE")
OFFSITE_HOST=$(jq -r '.offsite_host' "$OPTIONS_FILE")
OFFSITE_PORT=$(jq -r '.offsite_port // 23' "$OPTIONS_FILE")
OFFSITE_BOX_ID=$(jq -r '.offsite_box_id' "$OPTIONS_FILE")
OFFSITE_PATH=$(jq -r '.offsite_path // "/home"' "$OPTIONS_FILE")
SNAPSHOT_PREFIX=$(jq -r '.snapshot_prefix // "pre_rsync"' "$OPTIONS_FILE")
OFFSITE_SNAPSHOT_KEEP=$(jq -r '.offsite_snapshot_keep // 20' "$OPTIONS_FILE")
# Drosselung des rsync auf der NAS (1.17.0): weniger parallele Shards und
# niedrige CPU-/IO-Prioritaet, damit der Lauf andere Dienste auf dem Pool
# nicht ausbremst.
RSYNC_PARALLEL_JOBS=$(jq -r '.rsync_parallel_jobs // 6' "$OPTIONS_FILE")
[[ "$RSYNC_PARALLEL_JOBS" =~ ^[1-9][0-9]*$ ]] || RSYNC_PARALLEL_JOBS=6
RSYNC_LOW_PRIORITY=$(jq -r 'if .rsync_low_priority == false then "false" else "true" end' "$OPTIONS_FILE")
# Frei konfigurierbare Quell-Mounts (Liste). base64, damit das JSON unverändert
# durch den Launcher-Heredoc auf die NAS gelangt (keine Quoting-Probleme).
BACKUP_SOURCES_B64=$(jq -c '.backup_sources // []' "$OPTIONS_FILE" | base64 -w0)

# Secrets prüfen
for secret in offsite_token id_ed25519_storage id_ed25519_offsite; do
  if [[ ! -f "$SECRETS_DIR/$secret" ]]; then
    echo "$(date '+%F %T'): FEHLER: $SECRETS_DIR/$secret fehlt – Setup nötig (siehe DOCS.md)"
    exit 1
  fi
done
chmod 600 "$SECRETS_DIR"/id_ed25519_*

if [[ ! -s "$SECRETS_DIR/offsite_token" ]]; then
  echo "$(date '+%F %T'): FEHLER: offsite_token ist leer"
  exit 1
fi

SSH_OPTS=(
  -o StrictHostKeyChecking=no
  -o BatchMode=yes
  -o ConnectTimeout=30
  -o ServerAliveInterval=30
  -o ServerAliveCountMax=10
  -i "$SECRETS_DIR/id_ed25519_storage"
)
NAS_TARGET="${ZFS_USER}@${ZFS_HOST}"

# base64 vermeidet jegliche Quoting-Probleme im Launcher-Heredoc und enthält
# selbst keine Sonderzeichen (nur [A-Za-z0-9+/=]).
NAS_B64=$(base64 -w0 < "$SCRIPT_DIR/backup_nas.sh")
BOOT_B64=$(base64 -w0 < "$SCRIPT_DIR/nas_bootstrap.sh")
KEY_B64=$(base64 -w0 < "$SECRETS_DIR/id_ed25519_offsite")
TOKEN_B64=$(base64 -w0 < "$SECRETS_DIR/offsite_token")

echo "$(date '+%F %T'): Starte Backup in screen-Session '$SCREEN_NAME' auf $NAS_TARGET"

# --- Launcher auf der NAS: legt /dev/shm-RunDir an, dekodiert Skripte/Secrets,
#     stellt screen sicher und startet die detached Session. ---
# Achtung: lokale ${VARS} werden hier expandiert, remote-$ als \$ geschützt.
# shellcheck disable=SC2087  # Client-seitige Expansion ist hier gewollt.
launch_out=$(ssh "${SSH_OPTS[@]}" "$NAS_TARGET" "bash -s" <<LAUNCHER || true
set -euo pipefail
umask 077
SCREEN_NAME='${SCREEN_NAME}'
RUNDIR='${REMOTE_RUNDIR}'

if ! command -v screen >/dev/null 2>&1; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y >/dev/null 2>&1 || true
  apt-get install -y screen >/dev/null 2>&1 || true
fi

sessions="\$(screen -ls 2>/dev/null || true)"
# Bash-Mustervergleich statt "printf | grep -q": unter pipefail kann grep -q
# die Pipe vor printf schliessen (SIGPIPE) und das if faelschlich verneinen.
if [[ "\$sessions" == *"\$SCREEN_NAME"* ]]; then
  echo "__ALREADY_RUNNING__"
  exit 0
fi
# Keine Sicherung waehrend einer Rueckholung und solange eine Rueckholung an den
# Originalort unvollstaendig ist: sonst spiegelte dieser Lauf einen halben
# Stand zur Storage Box (--delete). Pruefen und Starten unter der gemeinsamen
# Sperre mit der Rueckholung, damit beide nicht gleichzeitig durchkommen.
exec 8>/run/lock/offsite-job.lock
if ! flock -w 30 8; then
  echo "__RESTORE_ACTIVE__"
  exit 0
fi
sessions="\$(screen -ls 2>/dev/null || true)"
if [[ "\$sessions" == *"\$SCREEN_NAME"* ]]; then
  echo "__ALREADY_RUNNING__"
  exit 0
fi
if [[ "\$sessions" == *".offsite-restore"* ]] || pgrep -f /dev/shm/offsite-restore/restore_nas.sh >/dev/null 2>&1; then
  echo "__RESTORE_ACTIVE__"
  exit 0
fi
if [[ -f /var/lib/offsite-restore/backup-blocked ]]; then
  echo "__RESTORE_BLOCKED__ \$(cut -d' ' -f1 /var/lib/offsite-restore/backup-blocked)"
  exit 0
fi

rm -rf "\$RUNDIR"
mkdir -p "\$RUNDIR"
chmod 700 "\$RUNDIR"

base64 -d > "\$RUNDIR/backup_nas.sh" <<'B_NAS'
${NAS_B64}
B_NAS
base64 -d > "\$RUNDIR/nas_bootstrap.sh" <<'B_BOOT'
${BOOT_B64}
B_BOOT
base64 -d > "\$RUNDIR/offsite_key" <<'B_KEY'
${KEY_B64}
B_KEY
chmod 600 "\$RUNDIR/offsite_key"
base64 -d > "\$RUNDIR/backup_sources.json" <<'B_SRC'
${BACKUP_SOURCES_B64}
B_SRC
printf '%s' '${TOKEN_B64}' > "\$RUNDIR/token"
: > "\$RUNDIR/run.log"

export RUNDIR
export OFFSITE_USER='${OFFSITE_USER}'
export OFFSITE_HOST='${OFFSITE_HOST}'
export OFFSITE_PORT='${OFFSITE_PORT}'
export OFFSITE_BOX_ID='${OFFSITE_BOX_ID}'
export OFFSITE_PATH='${OFFSITE_PATH}'
export SNAPSHOT_PREFIX='${SNAPSHOT_PREFIX}'
export OFFSITE_SNAPSHOT_KEEP='${OFFSITE_SNAPSHOT_KEEP}'
export RSYNC_PARALLEL_JOBS='${RSYNC_PARALLEL_JOBS}'
export RSYNC_LOW_PRIORITY='${RSYNC_LOW_PRIORITY}'
# 8>&-: die screen-Session darf die Start-Sperre nicht erben, sonst hielte sie
# sie fuer immer und der Lauf (backup_nas.sh) bekaeme sie nicht.
screen -dmS "\$SCREEN_NAME" bash "\$RUNDIR/nas_bootstrap.sh" 8>&-
sleep 1
sessions="\$(screen -ls 2>/dev/null || true)"
if [[ "\$sessions" == *"\$SCREEN_NAME"* ]]; then
  echo "__STARTED__"
else
  echo "__START_FAILED__"
fi
LAUNCHER
)

echo "$launch_out"
case "$launch_out" in
  *__ALREADY_RUNNING__*)
    echo "$(date '+%F %T'): Es läuft bereits ein Backup auf der NAS – breche ab."
    exit 1
    ;;
  *__RESTORE_ACTIVE__*)
    echo "$(date '+%F %T'): Auf der NAS läuft eine Rückholung (Offsite zurückholen) – Backup nicht gestartet."
    exit 1
    ;;
  *__RESTORE_BLOCKED__*)
    echo "$(date '+%F %T'): Backup gesperrt: eine Rückholung an den Originalort ist unvollständig – im Dashboard unter \"Offsite zurückholen\" fortsetzen oder zurückrollen. Nicht gestartet."
    exit 1
    ;;
  *__STARTED__*)
    echo "$(date '+%F %T'): screen-Session gestartet – verfolge Log."
    # >>> marker-reset
    # Geplanter Start (cron ruft dieses Skript direkt auf) = frische Absicht wie
    # ein manueller Start: ein alter Abbruch- oder Permanent-Fehler-Marker gilt
    # nicht mehr. Sonst wuerden Pause, Etappen-Fortsetzung und Auto-Resume fuer
    # alle weiteren geplanten Laeufe stillgelegt bleiben. Starts ueber die API
    # (manuell, Auto-Resume, Etappen-Fortsetzung) verwalten die Marker selbst
    # und setzen OFFSITE_START_VIA_API=1.
    if [[ "${OFFSITE_START_VIA_API:-0}" != "1" ]]; then
      rm -f "$ABORT_MARKER_FILE" "$PERMANENT_FAIL_MARKER_FILE"
      echo "$(date '+%F %T'): Geplanter Start – alte Abbruch-/Fehler-Marker zurückgesetzt."
    fi
    # <<< marker-reset
    ;;
  *)
    echo "$(date '+%F %T'): FEHLER: screen-Session konnte nicht gestartet werden."
    exit 1
    ;;
esac

# Log der laufenden Session in das lokale LOG_FILE spiegeln, solange die Session
# lebt. Endet die SSH-Verbindung (Netzwerk/Container-Neustart), läuft das Backup
# auf der NAS einfach weiter; dieses Skript endet dann nur das Mitschreiben.
# shellcheck disable=SC2087  # Client-seitige Expansion ist hier gewollt.
ssh "${SSH_OPTS[@]}" "$NAS_TARGET" "bash -s" <<TAILER || true
tail -n +1 -F '${REMOTE_RUNDIR}/run.log' 2>/dev/null &
tpid=\$!
while screen -ls 2>/dev/null | grep -q '${SCREEN_NAME}'; do sleep 5; done
sleep 2
kill \$tpid 2>/dev/null || true
TAILER

# Exit-Code der NAS-Session abholen (von nas_bootstrap.sh geschrieben).
# Hinweis: Der Storage-Key ist auf `command="bash -s"` festgenagelt, daher
# müssen Befehle über stdin kommen (Argument-Befehle würden ignoriert).
RC=$(echo "cat '${REMOTE_RUNDIR}/exit_code' 2>/dev/null" | ssh "${SSH_OPTS[@]}" "$NAS_TARGET" || true)
RC="${RC//[^0-9]/}"

# RunDir NICHT hier löschen: das vollständige run.log wird nach Abschluss vom
# Add-on (api.py _finalize_from_nas) von der NAS geholt und persistent nach
# /data/logs/runs/ archiviert; erst danach räumt der Finalizer das tmpfs-RunDir
# auf. So bleibt das Log auch dann erhalten, wenn dieser Launcher mitten im Lauf
# durch einen Container-Neustart stirbt.

if [[ "$RC" == "0" ]]; then
  echo "$(date '+%F %T'): ============================================"
  echo "$(date '+%F %T'): Offsite Backup erfolgreich abgeschlossen"
  echo "$(date '+%F %T'): ============================================"
  exit 0
else
  echo "$(date '+%F %T'): ============================================"
  echo "$(date '+%F %T'): Offsite Backup fehlgeschlagen oder abgebrochen (rc=${RC:-unbekannt})"
  echo "$(date '+%F %T'): ============================================"
  exit 1
fi
