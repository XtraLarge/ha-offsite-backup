#!/usr/bin/env bash
# nas_bootstrap.sh: der ssh-agent (mit dem Offsite-Key im RAM) endet mit dem
# Lauf – bei normalem Ende UND bei Abbruch (Befund 2026-12-21: nach einem
# abgebrochenen Lauf blieb der Agent als Waise mit dem Key zurueck).
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
BOOT="$HERE/../offsite-backup/scripts/nas_bootstrap.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
FAILS=0
ok() { echo "[OK ] $*"; }
bad() { echo "[FAIL] $*"; FAILS=$((FAILS + 1)); }

alive() { kill -0 "$1" 2>/dev/null; }

setup() {   # $1 = Inhalt des Lauf-Skripts
  rm -rf "$WORK/run"; mkdir -p "$WORK/run"
  ssh-keygen -q -t ed25519 -N '' -f "$WORK/run/offsite_key" >/dev/null
  rm -f "$WORK/run/offsite_key.pub"
  printf '%s\n' "$1" > "$WORK/run/restore_nas.sh"
}
agent_pid() {   # wartet, bis agent.pid geschrieben ist
  local _; for _ in $(seq 1 50); do [[ -s "$WORK/run/agent.pid" ]] && { cat "$WORK/run/agent.pid"; return; }; sleep 0.1; done
}

# 1) normales Ende: rc des Laufs, Agent beendet, Key-Datei geschreddert
setup 'ssh-add -l >/dev/null && exit 7; exit 9'
RUNDIR="$WORK/run" NAS_SCRIPT=restore_nas.sh bash "$BOOT"
rc_file="$(cat "$WORK/run/exit_code" 2>/dev/null)"
[[ "$rc_file" == 7 ]] && ok "Key im Agent fuer den Lauf verfuegbar, rc durchgereicht" || bad "exit_code '$rc_file' (erwartet 7)"
[[ ! -e "$WORK/run/offsite_key" ]] && ok "Key-Datei entfernt" || bad "Key-Datei liegt noch"
[[ ! -e "$WORK/run/agent.pid" ]] && ok "agent.pid aufgeraeumt" || bad "agent.pid liegt noch"
grep -q "Bootstrap beendet (rc=7)" "$WORK/run/run.log" && ok "Ende protokolliert" || bad "kein Endeintrag"

# 2) Abbruch per TERM an den Bootstrap waehrend eines langen Laufs
setup 'sleep 300'
setsid env RUNDIR="$WORK/run" NAS_SCRIPT=restore_nas.sh bash "$BOOT" &
bpid=$!
apid="$(agent_pid)"
[[ -n "$apid" ]] && alive "$apid" && ok "Agent laeuft waehrend des Laufs" || bad "Agent nicht gestartet"
sleep 0.5
kill -TERM "$bpid"
for _ in $(seq 1 50); do alive "$bpid" || break; sleep 0.1; done
alive "$bpid" && bad "Bootstrap reagiert nicht auf TERM" || ok "Bootstrap beendet sich sofort"
alive "$apid" && { bad "Agent lebt nach Abbruch weiter (Key im RAM)"; kill "$apid"; } || ok "Agent nach Abbruch beendet"
[[ "$(cat "$WORK/run/exit_code" 2>/dev/null)" == 143 ]] && ok "exit_code 143 nach Abbruch" || bad "exit_code fehlt/falsch"
pgrep -f "sleep 300" >/dev/null && { bad "Lauf-Prozess lebt weiter"; pkill -f "sleep 300"; } || ok "Lauf-Prozess beendet"

# 3) HUP (screen -X quit) wirkt genauso
setup 'sleep 301'
setsid env RUNDIR="$WORK/run" NAS_SCRIPT=restore_nas.sh bash "$BOOT" &
bpid=$!
apid="$(agent_pid)"
sleep 0.5
kill -HUP "$bpid"
for _ in $(seq 1 50); do alive "$bpid" || break; sleep 0.1; done
alive "$apid" && { bad "Agent lebt nach HUP weiter"; kill "$apid"; } || ok "Agent nach HUP beendet"
pgrep -f "sleep 301" >/dev/null && { bad "Lauf-Prozess lebt nach HUP weiter"; pkill -f "sleep 301"; } || ok "Lauf-Prozess nach HUP beendet"

# 4) unbekanntes Skript wird nicht ausgefuehrt
setup 'exit 0'
RUNDIR="$WORK/run" NAS_SCRIPT="../evil.sh" bash "$BOOT"
[[ "$(cat "$WORK/run/exit_code")" == 2 ]] && ok "unbekanntes Skript abgewiesen (rc 2)" || bad "unbekanntes Skript nicht abgewiesen"

echo
if (( FAILS > 0 )); then echo "$FAILS Fehler"; exit 1; fi
echo "Alle Pruefungen bestanden"
