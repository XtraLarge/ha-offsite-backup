#!/usr/bin/env bash
# Läuft IN der detached screen-Session auf der NAS (gestartet von backup.sh
# bzw. für die Rückholung von restore.py).
# Zweck: die Offsite-Authentifizierung lebt NUR im RAM.
#   1. ssh-agent starten  -> privater Key liegt ausschließlich im Agent-Speicher
#   2. Key/Token aus tmpfs (/dev/shm) laden und die Dateien sofort schreddern
#   3. backup_nas.sh (bzw. restore_nas.sh) ausführen – SSH_AUTH_SOCK und
#      OFFSITE_API_TOKEN werden als Umgebungsvariablen an alle Kindprozesse
#      (rsync/ssh) vererbt.
# Dadurch landet kein Geheimnis je auf der Platte und der Lauf ist von der
# SSH-Pipe zum HA-Add-on entkoppelt (Netzwerk-/Container-Probleme stören nicht).
#
# Der Agent endet mit dem Lauf, auch bei Abbruch (TERM/HUP/INT): vorher blieb
# er nach einem abgebrochenen Lauf als Waise mit dem Key im RAM zurueck
# (Befund 2026-12-21). Zusaetzlich traegt der Key eine Lebensdauer (Netz unter
# dem Netz, falls der Bootstrap hart beendet wird) und agent.pid erlaubt dem
# Add-on das gezielte Beenden.
set -uo pipefail

RUNDIR="${RUNDIR:-/dev/shm/offsite-backup}"
KEY_LIFETIME="${OFFSITE_KEY_LIFETIME:-604800}"   # 7 Tage
exec >>"$RUNDIR/run.log" 2>&1

echo "$(date '+%F %T'): Bootstrap gestartet – ssh-agent (RAM-only) initialisieren"
eval "$(ssh-agent -s)" >/dev/null
echo "$SSH_AGENT_PID" > "$RUNDIR/agent.pid"

child=""
# Alle Nachfahren eines Prozesses (rsync/ssh unter dem Lauf-Skript): ohne
# Job-Kontrolle wuerde ein TERM nur das Skript treffen, ein laufendes rsync im
# Vordergrund liefe weiter.
desc_pids() { local c; for c in $(pgrep -P "$1" 2>/dev/null); do echo "$c"; desc_pids "$c"; done; }
stop_agent() { ssh-agent -k >/dev/null 2>&1 || true; rm -f "$RUNDIR/agent.pid"; }
on_signal() {
  trap - TERM HUP INT
  echo "$(date '+%F %T'): Bootstrap: Abbruch-Signal – beende Lauf und ssh-agent"
  if [[ -n "$child" ]]; then
    local pids; pids="$(desc_pids "$child")"
    kill -TERM "$child" $pids 2>/dev/null || true
    wait "$child" 2>/dev/null || true
    pids="$(desc_pids "$child") $pids"
    kill -KILL $pids 2>/dev/null || true
  fi
  stop_agent
  echo 143 > "$RUNDIR/exit_code"
  exit 143
}
trap on_signal TERM HUP INT

if [[ -f "$RUNDIR/offsite_key" ]]; then
  if ssh-add -t "$KEY_LIFETIME" "$RUNDIR/offsite_key" 2>&1; then
    echo "$(date '+%F %T'): Offsite-Key in ssh-agent geladen (nur RAM)"
  else
    echo "$(date '+%F %T'): FEHLER: Offsite-Key konnte nicht geladen werden"
  fi
  # Key-Datei aus tmpfs entfernen – der Key lebt jetzt nur noch im Agent.
  shred -u "$RUNDIR/offsite_key" 2>/dev/null || rm -f "$RUNDIR/offsite_key"
fi

if [[ -f "$RUNDIR/token" ]]; then
  OFFSITE_API_TOKEN="$(base64 -d < "$RUNDIR/token")"
  export OFFSITE_API_TOKEN
  shred -u "$RUNDIR/token" 2>/dev/null || rm -f "$RUNDIR/token"
fi

export RUNNING_IN_SCREEN=1
# Gleicher Bootstrap fuer Backup und Rueckholung (restore.py setzt NAS_SCRIPT).
# Im Hintergrund + wait, damit ein Abbruch-Signal sofort greift (ein Vordergrund-
# Kind wuerde den Trap bis zu seinem Ende aufschieben).
case "${NAS_SCRIPT:-backup_nas.sh}" in
  backup_nas.sh|restore_nas.sh)
    bash "$RUNDIR/${NAS_SCRIPT:-backup_nas.sh}" &
    child=$!
    wait "$child"
    rc=$? ;;
  *) echo "$(date '+%F %T'): FEHLER: unbekanntes Skript '${NAS_SCRIPT}'"; rc=2 ;;
esac
trap - TERM HUP INT

# Agent (und damit der Key) endgültig aus dem RAM entfernen.
stop_agent
echo "$rc" > "$RUNDIR/exit_code"
echo "$(date '+%F %T'): Bootstrap beendet (rc=$rc)"
