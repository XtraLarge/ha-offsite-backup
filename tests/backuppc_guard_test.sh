#!/usr/bin/env bash
# backuppc_guard_test.sh — Regressionstest: kein Offsite-Lauf parallel zu
# BackupPC (Vorfall 2026-12-09/10).
#
# FEHLERBILD
# Ein manuell gestarteter Offsite-Lauf legte seinen ZFS-Snapshot mitten im
# BackupPC_nightly an und las danach stundenlang parallel zu den naechtlichen
# Sicherungen. Folge: crash-konsistenter Stand eines halb aktualisierten Pools
# auf der Storage Box, Nightly 7 h 50 min statt 1,5-3 h, refCount-Fehler.
#
# DIESER TEST PRUEFT (mit nachgebildetem pgrep, ohne echte Prozesse)
#   1. BackupPC ruhig                       -> Lauf startet sofort
#   2. erst aktiv, dann ruhig               -> Lauf startet nach Wartezeit
#   3. dauerhaft aktiv                      -> Rueckgabe 1 (Lauf startet nicht)
#   4. BACKUPPC_GUARD=0                     -> Sperre aus, Lauf startet
#   5. MUSTER: trifft BackupPC-Prozesse, aber nicht das eigene rsync des Add-ons
#   4b. LEBENSZEICHEN: jede Pruefung schreibt eine Zeile, Intervall < STALL_SECS/2
#   6. QUELLCODE-GUARD: Sperre steht vor dem ersten "zfs snapshot", Exit-Code 75
#      wird in api.py als eigener Grund gemeldet
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARGET="$REPO_ROOT/offsite-backup/scripts/backup_nas.sh"
API="$REPO_ROOT/offsite-backup/api.py"
fails=0
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

extract() {
  awk -v name="$1" '
    $0 ~ "^"name"\\(\\) \\{" { on=1 }
    on { print }
    on && /^}/ { exit }
  ' "$TARGET"
}

if [[ ! -f "$TARGET" ]] || ! grep -q '^wait_for_backuppc_idle() {' "$TARGET"; then
  echo "FAIL [setup] wait_for_backuppc_idle fehlt in $TARGET"
  exit 1
fi

RE_LINE="$(grep -m1 "^BACKUPPC_BUSY_RE=" "$TARGET")"
LIB="$WORK/lib.sh"
{
  echo 'BACKUPPC_GUARD="${BACKUPPC_GUARD:-1}"'
  echo 'BACKUPPC_GUARD_WAIT=3; BACKUPPC_GUARD_POLL=1'
  echo "$RE_LINE"
  echo 'sleep() { :; }'
  extract backuppc_busy_list
  extract wait_for_backuppc_idle
} > "$LIB"

# pgrep-Attrappe: Zeile n aus $STUB_DIR/seq ist die Antwort auf Aufruf n
# ("idle" = nichts gefunden, sonst wird die Zeile als Prozess ausgegeben).
cat > "$WORK/pgrep" <<'EOF'
#!/usr/bin/env bash
n=$(( $(cat "$STUB_DIR/calls" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$STUB_DIR/calls"
line="$(sed -n "${n}p" "$STUB_DIR/seq")"
[[ -n "$line" ]] || line="$(tail -n 1 "$STUB_DIR/seq")"
[[ "$line" == "idle" ]] && exit 1
echo "4711 $line"
EOF
chmod +x "$WORK/pgrep"

run_case() { # name seq-lines(|) env expect calls
  local name="$1" seq="$2" env="$3" want="$4" want_calls="$5" out calls
  tr '|' '\n' <<<"$seq" > "$WORK/seq"; rm -f "$WORK/calls"
  out="$(env $env STUB_DIR="$WORK" PATH="$WORK:$PATH" bash -c "set -euo pipefail; source '$LIB'; wait_for_backuppc_idle >/dev/null && echo RUN || echo SKIP" 2>/dev/null)"
  calls="$(cat "$WORK/calls" 2>/dev/null || echo 0)"
  if [[ "$out" == "$want" && "$calls" == "$want_calls" ]]; then
    echo "OK   [$name] $out ($calls Pruefungen)"
  else
    echo "FAIL [$name] erwartet $want/$want_calls, erhalten '$out'/$calls"
    fails=$(( fails + 1 ))
  fi
}

run_case "ruhig"              "idle" "" RUN 1
run_case "aktiv, dann ruhig"  "/usr/bin/perl /usr/local/BackupPC/bin/BackupPC_nightly -m -P 12 0 127|idle" "" RUN 2
run_case "dauerhaft aktiv"    "/usr/local/bin/rsync_bpc --bpc-top-dir /data/backuppc" "" SKIP 4
run_case "Sperre aus"         "/usr/bin/perl /usr/local/BackupPC/bin/BackupPC_dump host1" "BACKUPPC_GUARD=0" RUN 0

# 4b. LEBENSZEICHEN: bei dauerhaft aktivem BackupPC schreibt jede Pruefung eine
# Zeile (sonst haelt der Waechter in api.py den Lauf nach STALL_SECS fuer
# haengend und beendet ihn - Codex-Befund PR #15).
printf '%s\n' "/usr/bin/perl /usr/local/BackupPC/bin/BackupPC_dump host1" > "$WORK/seq"; rm -f "$WORK/calls"
hb="$(STUB_DIR="$WORK" PATH="$WORK:$PATH" bash -c "set -euo pipefail; source '$LIB'; wait_for_backuppc_idle || true" 2>/dev/null | grep -c 'weiter aktiv' || true)"
if [[ "$hb" == "2" ]]; then
  echo "OK   [lebenszeichen] eine Zeile je Pruefung waehrend des Wartens ($hb)"
else
  echo "FAIL [lebenszeichen] erwartet 2 Lebenszeichen-Zeilen, erhalten '$hb'"
  fails=$(( fails + 1 ))
fi
stall="$(grep -m1 -oE '^STALL_SECS = [0-9]+' "$API" | grep -oE '[0-9]+$' || true)"
maxpoll="$(grep -m1 -oE 'BACKUPPC_GUARD_POLL <= [0-9]+' "$TARGET" | grep -oE '[0-9]+$' || true)"
if [[ -n "$stall" && -n "$maxpoll" ]] && (( maxpoll * 2 <= stall )); then
  echo "OK   [lebenszeichen] Pruefintervall max ${maxpoll}s, Waechter-Schwelle ${stall}s"
else
  echo "FAIL [lebenszeichen] Pruefintervall (${maxpoll:-?}s) nicht deutlich unter STALL_SECS (${stall:-?}s) begrenzt"
  fails=$(( fails + 1 ))
fi

# 5. Muster gegen echte Kommandozeilen
eval "$RE_LINE"
match() { [[ "$1" =~ $BACKUPPC_BUSY_RE ]]; }
for cl in \
  "/usr/bin/perl /usr/local/BackupPC/bin/BackupPC_dump gvmhp" \
  "/usr/bin/perl /usr/local/BackupPC/bin/BackupPC_nightly -P 12 128 255" \
  "/usr/local/BackupPC/bin/BackupPC_refCountUpdate -m -s -c -P 12 -r 0-127" \
  "/usr/local/bin/rsync_bpc --bpc-top-dir /data/backuppc --bpc-host-name x"; do
  if match "$cl"; then echo "OK   [muster] trifft: ${cl:0:60}"; else echo "FAIL [muster] trifft nicht: $cl"; fails=$(( fails + 1 )); fi
done
for cl in \
  "rsync -aHAX --delete /ZPool/BackupPC/.zfs/snapshot/pre_rsync_x/ u1@box:/home/x/" \
  "/usr/bin/perl /usr/local/BackupPC/bin/BackupPC -d" \
  "/usr/bin/perl /usr/local/BackupPC/bin/BackupPC_trashClean"; do
  if match "$cl"; then echo "FAIL [muster] trifft faelschlich: $cl"; fails=$(( fails + 1 )); else echo "OK   [muster] ignoriert: ${cl:0:60}"; fi
done

# 6. Quellcode-Guard
guard_line="$(grep -n '^if ! wait_for_backuppc_idle; then' "$TARGET" | head -n 1 | cut -d: -f1)"
snap_line="$(grep -n 'run_root zfs snapshot' "$TARGET" | head -n 1 | cut -d: -f1)"
if [[ -n "$guard_line" && -n "$snap_line" ]] && (( guard_line < snap_line )); then
  echo "OK   [guard] Sperre (Z. $guard_line) vor dem ersten Snapshot (Z. $snap_line)"
else
  echo "FAIL [guard] Sperre fehlt oder steht nach dem ersten Snapshot ($guard_line/$snap_line)"
  fails=$(( fails + 1 ))
fi
if grep -q '^EXIT_BACKUPPC_BUSY=75$' "$TARGET" && grep -q '^BACKUPPC_BUSY_RC = "75"' "$API" && grep -q 'ec == BACKUPPC_BUSY_RC' "$API"; then
  echo "OK   [guard] Exit-Code 75 in backup_nas.sh und api.py abgestimmt"
else
  echo "FAIL [guard] Exit-Code 75 nicht in backup_nas.sh UND api.py verdrahtet"
  fails=$(( fails + 1 ))
fi

if (( fails > 0 )); then
  echo "$fails Fehler"; exit 1
fi
echo "Alle Faelle gruen"
