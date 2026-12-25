#!/usr/bin/env bash
# rsync-Dateiliste (1.21.2): nicht mehr in /tmp (tmpfs = RAM), sondern unter
# RSYNC_LOG_DIR; nach dem Lauf komprimiert, alte Listen nach RSYNC_LOG_DAYS
# Tagen geloescht, unkomprimierte Reste abgebrochener Etappen komprimiert.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
TARGET="$HERE/../offsite-backup/scripts/backup_nas.sh"
command -v gzip >/dev/null || { echo "FAIL [setup] gzip fehlt"; exit 1; }
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
FAILS=0
ok() { echo "[OK ] $*"; }
bad() { echo "[FAIL] $*"; FAILS=$((FAILS + 1)); }
check() { local msg="$1"; shift; if "$@"; then ok "$msg"; else bad "$msg"; fi; }

extract() { awk -v name="$1" '$0 ~ "^"name"\\(\\) \\{" {on=1} on{print} on && /^}/{exit}' "$TARGET"; }
{
  echo 'run_root() { "$@"; }'
  extract rsync_log_prepare
  extract rsync_log_finish
  extract rsync_log_open
} > "$T/lib.sh"
check "Funktionen vorhanden" bash -c 'grep -q "^rsync_log_prepare() {" "$1" && grep -q "^rsync_log_finish() {" "$1"' _ "$T/lib.sh"

# Standard-Ort ist nicht mehr /tmp; --log-file nutzt RSYNC_LOG
check "Standard-Ort unter /var/log, nicht /tmp" grep -q '^RSYNC_LOG_DIR="${RSYNC_LOG_DIR:-/var/log/offsite-backup}"' "$TARGET"
check "RSYNC_LOG liegt in RSYNC_LOG_DIR" grep -q '^RSYNC_LOG="${RSYNC_LOG:-$RSYNC_LOG_DIR/rsync_itemized_' "$TARGET"
check "rsync schreibt nach RSYNC_LOG" grep -q -- '--log-file="$RSYNC_LOG"' "$TARGET"
check "Abschluss per EXIT-Trap, vor dem ersten rsync" bash -c \
  '[ "$(grep -n "^trap rsync_log_finish EXIT" "$1" | cut -d: -f1)" -lt "$(grep -n "^RSYNC_OPTS=(" "$1" | cut -d: -f1)" ]' _ "$TARGET"

D="$T/log"; mkdir -p "$D"
echo alt > "$T/old_tmp.log"
printf 'a\nb\n' > "$D/rsync_itemized_20261201-200000.log"          # Rest einer abgebrochenen Etappe
echo x | gzip > "$D/rsync_itemized_20261101-200000.log.gz"; touch -d '40 days ago' "$D/rsync_itemized_20261101-200000.log.gz"
echo y | gzip > "$D/rsync_itemized_20261215-200000.log.gz"; touch -d '10 days ago' "$D/rsync_itemized_20261215-200000.log.gz"
echo fremd > "$D/anderes.log"; touch -d '90 days ago' "$D/anderes.log"
CUR="$D/rsync_itemized_20261225-200000.log"; : > "$CUR"
RSYNC_LOG_DIR="$D" RSYNC_LOG_OLD="$T/old_tmp.log" RSYNC_LOG_DAYS=35 RSYNC_LOG="$CUR" \
  bash -c 'set -euo pipefail; source "$1"; rsync_log_prepare' _ "$T/lib.sh"
check "alter RAM-Ort geraeumt" [ ! -e "$T/old_tmp.log" ]
check "Rest der abgebrochenen Etappe komprimiert" bash -c '[ ! -e "$1/rsync_itemized_20261201-200000.log" ] && [ "$(gzip -dc "$1/rsync_itemized_20261201-200000.log.gz")" = "$(printf "a\nb")" ]' _ "$D"
check "Liste aelter als 35 Tage geloescht" [ ! -e "$D/rsync_itemized_20261101-200000.log.gz" ]
check "juengere Liste bleibt" [ -f "$D/rsync_itemized_20261215-200000.log.gz" ]
check "fremde Datei bleibt" [ -f "$D/anderes.log" ]
check "laufende Liste bleibt unkomprimiert" [ -f "$CUR" ]

# Abschluss ueber den EXIT-Trap, auch bei Fehler
echo "datei1" > "$CUR"
RSYNC_LOG="$CUR" bash -c 'set -euo pipefail; source "$1"; trap rsync_log_finish EXIT; false' _ "$T/lib.sh"
check "nach Fehler-Ende komprimiert" bash -c '[ ! -e "$1" ] && [ "$(gzip -dc "$1.gz")" = datei1 ]' _ "$CUR"
E="$D/rsync_itemized_20261225-210000.log"; : > "$E"
RSYNC_LOG="$E" bash -c 'set -euo pipefail; source "$1"; trap rsync_log_finish EXIT; exit 0' _ "$T/lib.sh"
check "leere Liste wird entfernt" bash -c '[ ! -e "$1" ] && [ ! -e "$1.gz" ]' _ "$E"
# Vorbereitung darf den Lauf nie verhindern (Verzeichnis nicht anlegbar)
: > "$T/blocker"
rc=0; RSYNC_LOG_DIR="$T/blocker/x" RSYNC_LOG_OLD="$T/none" RSYNC_LOG="$T/blocker/x/r.log" \
  bash -c 'set -euo pipefail; source "$1"; rsync_log_prepare 2>/dev/null; echo weiter' _ "$T/lib.sh" > "$T/out" 2>&1 || rc=$?
check "Vorbereitung ohne Verzeichnis: Lauf geht weiter" bash -c '[ "$1" = 0 ] && grep -qx weiter "$2"' _ "$rc" "$T/out"
rc=0; RSYNC_LOG="$T/blocker/x/r.log" bash -c 'set -euo pipefail; source "$1"; rsync_log_open; trap rsync_log_finish EXIT; echo "log=$RSYNC_LOG"' _ "$T/lib.sh" > "$T/out" 2>&1 || rc=$?
check "Liste nicht anlegbar: Lauf ohne Liste (/dev/null), mit Hinweis" bash -c \
  '[ "$1" = 0 ] && grep -qx "log=/dev/null" "$2" && grep -q "nicht anlegbar" "$2" && [ -c /dev/null ]' _ "$rc" "$T/out"

echo
if (( FAILS > 0 )); then echo "$FAILS Fehler"; exit 1; fi
echo "Alle Pruefungen bestanden"
